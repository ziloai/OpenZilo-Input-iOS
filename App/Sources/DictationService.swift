import Foundation
import Observation
import OpenZiloCore
import OpenZiloDictation
import OpenZiloShared
import OpenZiloSpeech
import UIKit
import os

private let dictationLog = Logger(subsystem: "com.openzilo.connect", category: "Dictation")

/// Ring-button dictation for the OpenZilo keyboard. Port of Input's `RingDictation`.
///
/// iOS cannot wake the app when the keyboard appears, so while dictation is enabled the app
/// keeps the ring's live audio subscribed whenever the ring is connected and the model is
/// installed. Audio is only decoded while the keyboard reports a fresh presence for a
/// permitted field; otherwise each recording is dropped without being processed.
@MainActor
@Observable
final class DictationService {
    private(set) var enabled: Bool
    private(set) var readiness: RingStatus.Readiness = .ringDisconnected

    @ObservationIgnored private let controller: RingController
    @ObservationIgnored private let models: SpeechModels
    @ObservationIgnored private let engines: SpeechEngineSettings
    @ObservationIgnored private let local: LocalSpeech
    /// The engine in use at the last refresh, released when the user switches.
    @ObservationIgnored private var activeEngine: (any SpeechEngine)?
    @ObservationIgnored private var subscribedEpoch: Int64?
    @ObservationIgnored private var failedEpoch: Int64?
    @ObservationIgnored private var subscribing = false
    @ObservationIgnored private var capture: LiveCapture?
    @ObservationIgnored private var liveState = DictationState(.listening, recording: true)
    @ObservationIgnored private var recognition: Task<Void, Never>?
    @ObservationIgnored private var releaseTask: Task<Void, Never>?
    @ObservationIgnored private var sequence = 0
    @ObservationIgnored private var lastStatus: RingStatus?
    @ObservationIgnored private var keyboardObserver: DarwinNotification.Observer?
    @ObservationIgnored private var started = false
    @ObservationIgnored private var warmedToken: String?
    @ObservationIgnored private var warmedEpoch: Int64?
    @ObservationIgnored private var memoryObserver: NSObjectProtocol?
    @ObservationIgnored private var recordingTask: BackgroundTask?
    /// The translator tab takes ring audio while it is on screen.
    @ObservationIgnored private var ringAudioClaimed = false
    private static let enabledKey = "dictation-enabled"
    /// How long the models stay loaded without dictation. Keeping them makes the next recording
    /// start warm; a memory warning frees them sooner.
    private static let idleReleaseSeconds: UInt64 = 600

    init(controller: RingController, models: SpeechModels, engines: SpeechEngineSettings) {
        self.controller = controller
        self.models = models
        self.engines = engines
        local = LocalSpeech(modelDirectory: models.modelDirectory)
        enabled = UserDefaults.standard.object(forKey: Self.enabledKey) as? Bool ?? true
    }

    func start() {
        guard !started else { return }
        started = true
        Task { [weak self] in
            guard let events = self?.controller.events() else { return }
            for await event in events { self?.handle(event) }
        }
        Task { [weak self] in
            guard let updates = self?.controller.stateUpdates() else { return }
            for await _ in updates { self?.refresh() }
        }
        keyboardObserver = DarwinNotification.Observer(DarwinNotification.keyboardChanged) { [weak self] in
            self?.refresh()
            self?.warmUpForKeyboard()
        }
        memoryObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didReceiveMemoryWarningNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.releaseOnMemoryWarning() }
        }
        observeModels()
        refresh()
    }

    func setEnabled(_ value: Bool) {
        enabled = value
        UserDefaults.standard.set(value, forKey: Self.enabledKey)
        failedEpoch = nil
        refresh()
    }

    /// Hands ring recordings to another feature (the translator) instead of the keyboard and
    /// keeps live audio subscribed for it even without the local speech model.
    func setRingAudioClaimed(_ value: Bool) {
        guard ringAudioClaimed != value else { return }
        ringAudioClaimed = value
        if value, let session = capture { abort(session, message: .incompleteAudio) }
        failedEpoch = nil
        refresh()
    }

    /// The recognizer chosen in settings. Falls back to the local one only so that this is never
    /// nil; `engineReady` decides whether dictation runs at all.
    private var speech: any SpeechEngine {
        engines.engine == .system ? (engines.systemEngine ?? local) : local
    }

    /// Whether the chosen recognizer can run: the local models are downloaded, or Apple's
    /// on-device model for the chosen language is installed.
    private var engineReady: Bool {
        engines.engine == .system ? engines.systemEngine != nil : models.isReady
    }

    private func observeModels() {
        withObservationTracking {
            _ = models.state.stage
            _ = engines.engine
            _ = engines.systemEngine
        } onChange: { [weak self] in
            Task { @MainActor in
                self?.refresh()
                self?.observeModels()
            }
        }
    }

    func applicationWillTerminate() {
        publish(RingStatus(readiness: .ringDisconnected))
    }

    // MARK: Live audio subscription

    /// Brings the ring's live-audio subscription in line with the current state.
    func refresh() {
        let snapshot = controller.state
        let epoch = controller.connectionEpoch
        let connected = snapshot.phase == .connected
        if !connected {
            subscribedEpoch = nil
            if let session = capture {
                dictationLog.error("Ring disconnected during a recording")
                abort(session, message: .incompleteAudio)
            }
        }
        let liveCapable = snapshot.capabilities == nil || snapshot.supports("live_audio", major: 1)
        switchEngineIfNeeded()
        let wanted = connected && liveCapable && (ringAudioClaimed || (enabled && engineReady))
        if wanted, subscribedEpoch != epoch, failedEpoch != epoch, !subscribing {
            setSubscription(true, epoch: epoch)
        } else if !wanted, connected, subscribedEpoch == epoch, !subscribing {
            setSubscription(false, epoch: epoch)
        }

        let status: RingStatus.Readiness
        if !connected {
            status = .ringDisconnected
        } else if !enabled {
            status = .dictationOff
        } else if !engineReady {
            status = .modelMissing
        } else if !liveCapable || failedEpoch == epoch {
            status = .liveUnavailable
        } else if subscribedEpoch == epoch {
            status = .ready
        } else {
            status = .preparing
        }
        readiness = status
        publish(RingStatus(readiness: status, deviceName: snapshot.deviceName))
        if status == .ready, warmedEpoch != epoch {
            // Load the models as soon as the ring is usable rather than at the first recording.
            warmedEpoch = epoch
            warmUp()
        }
    }

    /// Frees the previous engine after the user switches, and warms the new one.
    private func switchEngineIfNeeded() {
        let current = speech
        guard activeEngine !== current else { return }
        let previous = activeEngine
        activeEngine = current
        guard let previous else { return }
        dictationLog.info("Speech engine switched")
        if let session = capture { abort(session, message: .incompleteAudio) }
        Task.detached { await previous.release() }
        warmedToken = nil
        if readiness == .ready { warmUp() }
    }

    private func setSubscription(_ value: Bool, epoch: Int64) {
        subscribing = true
        Task { [weak self] in
            guard let self else { return }
            do {
                let packet = try await self.controller.request(.liveSubscribe(enabled: value), expectedEpoch: epoch)
                if packet.body.count >= 2, packet.body[packet.body.startIndex] != 0 || packet.body[packet.body.startIndex + 1] != 0 {
                    throw RingError.message("The ring rejected the live audio subscription")
                }
                self.subscribedEpoch = value ? epoch : nil
            } catch {
                dictationLog.error("Live audio subscription failed: \(error.localizedDescription, privacy: .public)")
                if value, epoch == self.controller.connectionEpoch { self.failedEpoch = epoch }
                if !value { self.subscribedEpoch = nil }
            }
            self.subscribing = false
            self.refresh()
        }
    }

    private func publish(_ status: RingStatus) {
        if let lastStatus, lastStatus.readiness == status.readiness, lastStatus.deviceName == status.deviceName { return }
        lastStatus = status
        DictationBridge.ringStatus.write(status)
        DarwinNotification.post(DarwinNotification.ringChanged)
    }

    /// Loads the models when the keyboard appears, if the app happens to be running then (iOS
    /// does not wake a suspended app for this, so recording start also prepares SenseVoice).
    private func warmUpForKeyboard() {
        guard enabled, engineReady, controller.state.phase == .connected,
              let presence = DictationBridge.presence.read(), presence.isActive(),
              presence.token != warmedToken else { return }
        warmedToken = presence.token
        warmUp()
    }

    /// Loads and warms both models in the background, then frees them after the idle period.
    private func warmUp() {
        guard enabled, engineReady, !ringAudioClaimed else { return }
        let speech = self.speech
        Task.detached(priority: .utility) { await speech.prepare() }
        if capture == nil, recognition == nil { scheduleRelease(after: Self.idleReleaseSeconds) }
    }

    private func releaseOnMemoryWarning() {
        guard capture == nil, recognition == nil else { return }
        dictationLog.info("Memory warning: releasing the speech models")
        releaseTask?.cancel()
        releaseTask = nil
        warmedToken = nil
        let speech = self.speech
        Task { await speech.release() }
    }

    // MARK: Ring audio

    /// Live audio is validated here from the raw packets rather than from libopenzilo's
    /// `LiveStreamEvent`s: libopenzilo ends the stream at the first missing frame, while
    /// `LiveCapture` fills short gaps with silence (see its documentation).
    private func handle(_ event: RingEvent) {
        guard event.epoch == controller.connectionEpoch else { return }
        let packet = event.packet
        switch packet.command {
        case 0x50f:
            do {
                handleStart(try parseLiveStart(body: packet.body))
            } catch {
                dictationLog.error("Ring audio START rejected: \(error.localizedDescription, privacy: .public)")
                if let session = capture { abort(session, message: .incompleteAudio) }
            }
        case 0x510:
            guard let session = capture else { return }
            let frame: LiveData
            do {
                frame = try parseLiveData(body: packet.body, channels: UInt8(session.channels))
            } catch {
                // Skip it: the next frame's sequence and offset account for it as missing.
                dictationLog.warning("Ring audio frame skipped: \(error.localizedDescription, privacy: .public)")
                return
            }
            do {
                if case .gap(let missing) = try session.add(frame) {
                    dictationLog.warning("Ring audio gap: \(missing) frames (\(missing * 20) ms) filled with silence before sequence \(frame.sequence)")
                }
            } catch {
                dictationLog.error("Ring audio frame rejected: \(error.localizedDescription, privacy: .public), byteOffset=\(frame.byteOffset)")
                abort(session, message: .incompleteAudio)
            }
        case 0x511:
            guard let session = capture else { return }
            capture = nil
            do {
                let trailing = try session.checkEnd(try parseLiveEnd(body: packet.body))
                if trailing > 0 {
                    dictationLog.warning("Ring audio END: \(trailing) frames missing at the end")
                }
            } catch {
                dictationLog.error("Ring audio END rejected: \(error.localizedDescription, privacy: .public), frames=\(session.count)")
                abort(session, message: .incompleteAudio)
                return
            }
            if session.count == 0 {
                session.abort()
                endRecordingTask()
                send(session.token, DictationState(.holdRing))
                return
            }
            dictationLog.info("Ring audio END: packets=\(session.count), missing=\(session.missingFrames)")
            recognition = Task { [weak self] in
                await self?.finalize(session)
                self?.recognition = nil
            }
        default:
            return
        }
    }

    private func handleStart(_ start: LiveStart) {
        capture?.abort()
        capture = nil
        endRecordingTask()
        if recognition != nil || ringAudioClaimed { return }
        guard let presence = DictationBridge.presence.read(), presence.isActive() else {
            dictationLog.info("Ring audio ignored: the keyboard is not active in a permitted field")
            return
        }
        guard engineReady else {
            send(presence.token, DictationState(.modelMissing, failed: true))
            return
        }
        guard start.sampleRate == 16_000, (1...2).contains(start.channels) else {
            dictationLog.error("Invalid live recording format: rate=\(start.sampleRate) channels=\(start.channels)")
            send(presence.token, DictationState(.incompleteAudio, failed: true))
            return
        }
        releaseTask?.cancel()
        let speech = self.speech
        if speech.needsFinalPass {
            // Load SenseVoice while the user speaks; otherwise it loads after release.
            Task.detached(priority: .userInitiated) { await speech.prepareFinal() }
        }
        recordingTask = BackgroundTask(name: "OpenZilo recording")
        let session = LiveCapture(sessionId: start.sessionId, channels: Int(start.channels), token: presence.token, speech: speech)
        capture = session
        liveState = DictationState(.listening, recording: true)
        send(session.token, liveState)
        session.start(
            onPreview: { [weak self, weak session] text in
                guard let self, let session, self.capture === session else { return }
                self.liveState.preview = text
                self.send(session.token, self.liveState)
            },
            onLevel: { [weak self, weak session] level in
                guard let self, let session, self.capture === session else { return }
                self.liveState.audioLevel = level
                self.liveState.seconds = session.count / 50
                self.send(session.token, self.liveState)
            }
        )
    }

    private func abort(_ session: LiveCapture, message: DictationState.Message) {
        session.abort()
        endRecordingTask()
        if capture === session { capture = nil }
        send(session.token, DictationState(message, failed: true))
        scheduleRelease(after: Self.idleReleaseSeconds)
    }

    private func finalize(_ session: LiveCapture) async {
        send(session.token, DictationState(.recognizing, processing: true))
        let background = BackgroundTask(name: "OpenZilo dictation")
        endRecordingTask()
        defer {
            background.end()
            scheduleRelease(after: Self.idleReleaseSeconds)
        }
        do {
            let speech = self.speech
            let audio = try await withTimeout(milliseconds: 30_000) { try await session.finish() }
            var whole = ""
            // The system engine's streaming transcript is already final; only the local engine
            // runs SenseVoice over the whole recording.
            if speech.needsFinalPass {
                do {
                    whole = try await withTimeout(milliseconds: 75_000) {
                        try await speech.recognize(audio.pcm, sampleRate: LiveCapture.sampleRate)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    dictationLog.warning("Full recognition failed, keeping the live transcript: \(error.localizedDescription, privacy: .public)")
                }
            }
            let text = polishTranscript(whole.isEmpty ? audio.streamingText : whole)
            if text.isEmpty {
                send(session.token, DictationState(.noMatch, failed: true))
            } else {
                send(session.token, DictationState(.inserted), result: DictationUpdate.Result(text: text))
            }
        } catch {
            dictationLog.error("Audio decoding or recognition failed: \(error.localizedDescription, privacy: .public)")
            session.abort()
            send(session.token, DictationState(.recognitionFailed, failed: true))
        }
    }

    private func endRecordingTask() {
        recordingTask?.end()
        recordingTask = nil
    }

    private func send(_ token: String, _ state: DictationState, result: DictationUpdate.Result? = nil) {
        sequence = max(sequence + 1, Int(Date().timeIntervalSince1970 * 1000))
        DictationBridge.update.write(DictationUpdate(token: token, sequence: sequence, state: state, result: result))
        DarwinNotification.post(DarwinNotification.dictationChanged)
    }

    /// Frees the speech models after a period without dictation (they use several hundred MB).
    private func scheduleRelease(after seconds: UInt64) {
        releaseTask?.cancel()
        let speech = self.speech
        releaseTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: seconds * 1_000_000_000)
            guard !Task.isCancelled else { return }
            await speech.release()
            // Let the next keyboard appearance load them again.
            self?.warmedToken = nil
        }
    }
}

/// Keeps the app running briefly after the ring recording ends so recognition can finish
/// even if the user switched apps.
@MainActor
private final class BackgroundTask {
    private var identifier = UIBackgroundTaskIdentifier.invalid

    init(name: String) {
        identifier = UIApplication.shared.beginBackgroundTask(withName: name) { [weak self] in
            Task { @MainActor in self?.end() }
        }
    }

    func end() {
        guard identifier != .invalid else { return }
        UIApplication.shared.endBackgroundTask(identifier)
        identifier = .invalid
    }
}
