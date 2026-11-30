import Foundation
import Observation
import OpenZiloCore
import OpenZiloGesture
import OpenZiloShared
import os

private let gestureLog = Logger(subsystem: "com.openzilo.connect", category: "Gesture")

/// A user-defined motion gesture and what it does in the keyboard.
struct RingGesture: Codable, Identifiable, Equatable {
    var id = UUID()
    var name: String
    var action: KeyboardAction = .none
    var snippet = ""
}

/// What a ring button press does.
struct ButtonBinding: Codable, Equatable {
    var action: KeyboardAction
    var snippet = ""
}

struct GestureSettings: Codable, Equatable {
    var singlePress = ButtonBinding(action: .enter)
    /// Used while no gesture is trained; afterwards a double press starts a gesture.
    var doublePress = ButtonBinding(action: .undoDictation)
    var gestures: [RingGesture] = []
    var templates: [GestureTemplate] = []
}

/// Ring button presses and motion gestures for the OpenZilo keyboard.
///
/// The ring already reports single (0x704) and double (0x703) presses of its button; a long
/// press is dictation. A single press performs its bound action. A double press performs its
/// bound action too until the user trains a gesture; from then on it opens a short window in
/// which the ring streams IMU data (0x601…0x605…0x603) and the movement is matched against the
/// user's recorded examples. Actions run only while the OpenZilo keyboard is up in a permitted
/// field; the keyboard performs them (see `RingControlUpdate`).
@MainActor
@Observable
final class GestureService {
    enum CaptureState: Equatable {
        case idle
        case starting
        /// Move now.
        case recording
        case processing
    }

    private(set) var settings: GestureSettings
    private(set) var captureState: CaptureState = .idle
    private(set) var quality: GestureRecognizer.Quality?

    @ObservationIgnored private let controller: RingController
    @ObservationIgnored private var recognizer = GestureRecognizer(templates: [])
    @ObservationIgnored private var sink: ((ImuBatch) -> Void)?
    @ObservationIgnored private var started = false
    @ObservationIgnored private let storeURL: URL

    /// Longest IMU window after a double press; capture usually ends earlier, about 0.3–0.6 s
    /// after the movement (see `GestureEndpointDetector`).
    static let window: TimeInterval = GestureEndpointDetector.maximumDuration
    static let samplesPerGesture = 5

    init(controller: RingController) {
        self.controller = controller
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        storeURL = support.appendingPathComponent("gestures.json")
        if let data = try? Data(contentsOf: storeURL), let saved = try? JSONDecoder().decode(GestureSettings.self, from: data) {
            settings = saved
        } else {
            settings = GestureSettings()
        }
        rebuildRecognizer()
    }

    func start() {
        guard !started else { return }
        started = true
        Task { [weak self] in
            guard let events = self?.controller.events() else { return }
            for await event in events { self?.handle(event) }
        }
    }

    // MARK: Settings

    var hasTrainedGestures: Bool { !recognizer.gestureIds.isEmpty }

    func samples(for gesture: RingGesture) -> Int {
        settings.templates.filter { $0.gestureId == gesture.id }.count
    }

    func setSinglePress(_ binding: ButtonBinding) { update { $0.singlePress = binding } }
    func setDoublePress(_ binding: ButtonBinding) { update { $0.doublePress = binding } }

    @discardableResult
    func addGesture(named name: String) -> RingGesture {
        let gesture = RingGesture(name: name)
        update { $0.gestures.append(gesture) }
        return gesture
    }

    func updateGesture(_ gesture: RingGesture) {
        update { settings in
            if let index = settings.gestures.firstIndex(where: { $0.id == gesture.id }) { settings.gestures[index] = gesture }
        }
    }

    func deleteGesture(_ gesture: RingGesture) {
        update { settings in
            settings.gestures.removeAll { $0.id == gesture.id }
            settings.templates.removeAll { $0.gestureId == gesture.id }
        }
    }

    func clearSamples(of gesture: RingGesture) {
        update { $0.templates.removeAll { $0.gestureId == gesture.id } }
    }

    func gestureName(_ id: UUID?) -> String? {
        settings.gestures.first { $0.id == id }?.name
    }

    private func update(_ change: (inout GestureSettings) -> Void) {
        var next = settings
        change(&next)
        // Templates of deleted gestures go too.
        let ids = Set(next.gestures.map(\.id))
        next.templates.removeAll { !ids.contains($0.gestureId) }
        settings = next
        rebuildRecognizer()
        do {
            try JSONEncoder().encode(next).write(to: storeURL, options: .atomic)
        } catch {
            gestureLog.error("Saving gestures failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func rebuildRecognizer() {
        recognizer = GestureRecognizer(templates: settings.templates)
        quality = settings.templates.count > 1 ? recognizer.quality() : nil
    }

    // MARK: Training and testing (in the app)

    enum CaptureError: LocalizedError {
        case busy
        case noMovement
        case tooShort

        var errorDescription: String? {
            switch self {
            case .busy: return L("gesture_error_busy")
            case .noMovement: return L("gesture_error_no_movement")
            case .tooShort: return L("gesture_error_too_short")
            }
        }
    }

    /// Records one example of `gesture`.
    func recordSample(for gesture: RingGesture) async throws {
        let frames = try await captureFrames()
        update { $0.templates.append(GestureTemplate(gestureId: gesture.id, frames: frames)) }
    }

    /// Captures a movement and recognizes it without performing any action.
    func test() async throws -> GestureRecognizer.Result {
        recognizer.recognize(try await captureFrames())
    }

    // MARK: Ring events

    private func handle(_ event: RingEvent) {
        guard event.epoch == controller.connectionEpoch else { return }
        switch event.packet.command {
        case 0x704:
            perform(settings.singlePress, button: .single)
        case 0x703:
            if hasTrainedGestures {
                Task { await recognizeFromRing() }
            } else {
                perform(settings.doublePress, button: .double)
            }
        case 0x605:
            guard let sink else { return }
            do {
                sink(try parseImu(body: event.packet.body))
            } catch {
                gestureLog.warning("IMU batch rejected: \(error.localizedDescription, privacy: .public)")
            }
        default:
            return
        }
    }

    /// The keyboard presence, if the keyboard is up in a permitted field.
    private func keyboardToken() -> String? {
        guard let presence = DictationBridge.presence.read(), presence.isActive() else { return nil }
        return presence.token
    }

    private func perform(_ binding: ButtonBinding, button: RingControlUpdate.Button) {
        guard binding.action != .none, let token = keyboardToken() else { return }
        gestureLog.info("Ring button \(button.rawValue, privacy: .public) → \(binding.action.rawValue, privacy: .public)")
        send(RingControlUpdate(token: token, phase: .recognized, button: button, action: binding.action, text: binding.snippet))
    }

    private func recognizeFromRing() async {
        guard captureState == .idle, let token = keyboardToken() else { return }
        do {
            let frames = try await captureFrames(armed: { [weak self] in
                self?.send(RingControlUpdate(token: token, phase: .armed))
            })
            let result = recognizer.recognize(frames)
            gestureLog.info("Gesture: best=\(self.gestureName(result.bestId) ?? "-", privacy: .public) distance=\(result.distance) threshold=\(result.threshold) ambiguity=\(result.ambiguity) accepted=\(result.gestureId != nil)")
            if let id = result.gestureId, let gesture = settings.gestures.first(where: { $0.id == id }) {
                send(RingControlUpdate(token: token, phase: .recognized, label: gesture.name,
                                       action: gesture.action, text: gesture.snippet))
            } else {
                send(RingControlUpdate(token: token, phase: .rejected))
            }
        } catch CaptureError.noMovement {
            send(RingControlUpdate(token: token, phase: .noMovement))
        } catch CaptureError.busy {
            return
        } catch {
            gestureLog.error("Gesture capture failed: \(error.localizedDescription, privacy: .public)")
            send(RingControlUpdate(token: token, phase: .unavailable))
        }
    }

    private func captureFrames(armed: (() -> Void)? = nil) async throws -> [[Double]] {
        let samples = try await capture(armed: armed)
        do {
            return try GestureFeatures.frames(from: samples)
        } catch GestureFeatures.Failure.noMovement {
            throw CaptureError.noMovement
        } catch {
            throw CaptureError.tooShort
        }
    }

    private func send(_ update: RingControlUpdate) {
        DictationBridge.ringControl.write(update)
        DarwinNotification.post(DarwinNotification.ringControlChanged)
    }

    // MARK: IMU capture

    /// Streams IMU data for `window` seconds and returns it in physical units.
    private func capture(armed: (() -> Void)? = nil) async throws -> [MotionSample] {
        guard captureState == .idle else { throw CaptureError.busy }
        captureState = .starting
        defer {
            sink = nil
            captureState = .idle
        }
        let response = try await controller.request(.startImu)
        let config = try parseImuConfig(body: response.body)
        let accelRange = Double(config.accelRangeG)
        let gyroRange = Double(config.gyroRangeDps)
        var samples: [MotionSample] = []
        var detector = GestureEndpointDetector()
        sink = { batch in
            let converted = batch.samples.map { sample in
                MotionSample(
                    timeMs: sample.timestampMs,
                    rawAccel: [sample.accelX, sample.accelY, sample.accelZ],
                    rawGyro: [sample.gyroX, sample.gyroY, sample.gyroZ],
                    accelRangeG: accelRange, gyroRangeDps: gyroRange
                )
            }
            samples.append(contentsOf: converted)
            detector.add(converted)
        }
        captureState = .recording
        armed?()
        // Stop as soon as the hand is still again after the movement (or nothing happened),
        // rather than always waiting for the whole window. The ring sends 32 samples (0.32 s)
        // per batch, so the wall-clock limit leaves room for the last one.
        let deadline = Date().addingTimeInterval(Self.window + 0.4)
        do {
            while Date() < deadline {
                if detector.state == .finished || detector.state == .noMovement { break }
                try await Task.sleep(nanoseconds: 40_000_000)
            }
        } catch {
            sink = nil
            _ = try? await controller.request(.stopImu)
            throw error
        }
        captureState = .processing
        sink = nil
        do {
            _ = try await controller.request(.stopImu)
        } catch {
            gestureLog.warning("Stopping IMU failed: \(error.localizedDescription, privacy: .public)")
        }
        gestureLog.info("IMU capture: \(samples.count) samples, end \(String(describing: detector.state), privacy: .public), ranges \(accelRange) g / \(gyroRange) dps")
        if detector.state == .noMovement { throw CaptureError.noMovement }
        return samples
    }
}
