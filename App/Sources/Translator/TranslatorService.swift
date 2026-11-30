import AVFoundation
import Foundation
import Observation
import OpenZiloCore
import OpenZiloDictation
import os

private let translatorLog = Logger(subsystem: "com.openzilo.connect", category: "Translator")

/// A conversation language: Apple Translation identifier, Doubao ASR code and speech voice.
struct TalkLanguage: Identifiable, Hashable, Sendable {
    let id: String          // Locale.Language identifier for Apple Translation
    let name: String
    let asrCode: String     // Doubao `audio.language`
    let voice: String       // AVSpeechSynthesisVoice language
    /// Doubao's streaming (`bigmodel_async`) model recognizes Chinese and English without a
    /// language hint; other languages go through `bigmodel_nostream` with `language`.
    let streamsPartials: Bool

    /// Doubao voice-clone `language` code (0 Chinese, 1 English, 2 Japanese, 3 Spanish,
    /// 6 German, 7 French, 8 Korean).
    var cloneLanguage: Int {
        ["zh-Hans": 0, "en": 1, "ja": 2, "es": 3, "de": 6, "fr": 7, "ko": 8][id] ?? 0
    }

    static let all: [TalkLanguage] = [
        TalkLanguage(id: "zh-Hans", name: "中文", asrCode: "zh-CN", voice: "zh-CN", streamsPartials: true),
        TalkLanguage(id: "en", name: "English", asrCode: "en-US", voice: "en-US", streamsPartials: true),
        TalkLanguage(id: "ja", name: "日本語", asrCode: "ja-JP", voice: "ja-JP", streamsPartials: false),
        TalkLanguage(id: "ko", name: "한국어", asrCode: "ko-KR", voice: "ko-KR", streamsPartials: false),
        TalkLanguage(id: "fr", name: "Français", asrCode: "fr-FR", voice: "fr-FR", streamsPartials: false),
        TalkLanguage(id: "de", name: "Deutsch", asrCode: "de-DE", voice: "de-DE", streamsPartials: false),
        TalkLanguage(id: "es", name: "Español", asrCode: "es-MX", voice: "es-ES", streamsPartials: false),
        TalkLanguage(id: "ru", name: "Русский", asrCode: "ru-RU", voice: "ru-RU", streamsPartials: false),
    ]

    static func find(_ id: String) -> TalkLanguage { all.first { $0.id == id } ?? all[0] }
}

enum Speaker: Sendable { case me, them }

struct TalkEntry: Identifiable {
    enum State: Equatable { case listening, recognizing, done, failed(String) }

    let id = UUID()
    let speaker: Speaker
    var source = ""
    var translation = ""
    var state = State.listening
    /// Increments with every new source text; translations of older text are discarded.
    var revision = 0
}

struct TranslationRequest: Sendable {
    let entry: UUID
    let revision: Int
    let text: String
    let isFinal: Bool
}

/// Ring "同传": hold the ring and speak, Doubao transcribes it live, Apple Translation
/// translates it on device and the phone reads the translation aloud. The other person holds
/// the on-screen button and speaks into the phone for the reverse direction.
@MainActor
@Observable
final class TranslatorService {
    private(set) var entries: [TalkEntry] = []
    private(set) var level: Float = 0
    private(set) var activeSpeaker: Speaker?
    private(set) var lastError: String?

    var myLanguage: TalkLanguage { didSet { save() } }
    var theirLanguage: TalkLanguage { didSet { save() } }
    var speakTranslations: Bool { didSet { save() } }
    var config: DoubaoASRConfig { didSet { save() } }

    // MARK: My voice (Doubao voice cloning)

    enum VoiceEnrollment: Equatable {
        case idle
        case recording(seconds: Int)
        case uploading
        case training
        case failed(String)
    }

    /// Speak my translated sentences in my own cloned voice instead of the system voice.
    var useMyVoice: Bool { didSet { save() } }
    /// TTS resource for cloned voices: `seed-icl-2.0` (voice cloning 2.0).
    var voiceResourceId: String { didSet { save() } }
    private(set) var myVoice: ClonedVoice? { didSet { save() } }
    private(set) var enrollment = VoiceEnrollment.idle
    private(set) var enrollmentLevel: Float = 0
    var canUseMyVoice: Bool { useMyVoice && myVoice?.isReady == true }

    /// While true (the translator tab is on screen) ring audio goes here instead of the keyboard.
    private(set) var active = false

    @ObservationIgnored private let controller: RingController
    @ObservationIgnored private let dictation: DictationService
    @ObservationIgnored private var asr: DoubaoStreamingASR?
    @ObservationIgnored private var currentEntry: UUID?
    @ObservationIgnored private var ringSession: UInt32?
    @ObservationIgnored private var ringChannels = 1
    @ObservationIgnored private var ringNextSequence = 0
    @ObservationIgnored private var decoder: RingOpusDecoder?
    @ObservationIgnored private let microphone = PhoneMicrophone()
    @ObservationIgnored private let synthesizer = AVSpeechSynthesizer()
    @ObservationIgnored private let player: PCMStreamPlayer
    @ObservationIgnored private var speakTask: Task<Void, Never>?
    @ObservationIgnored private var samplePCM = Data()
    @ObservationIgnored private var sampleTimer: Task<Void, Never>?
    @ObservationIgnored private var translators: [Speaker: AsyncStream<TranslationRequest>.Continuation] = [:]
    @ObservationIgnored private var started = false
    @ObservationIgnored private let defaults = UserDefaults.standard

    init(controller: RingController, dictation: DictationService) {
        self.controller = controller
        self.dictation = dictation
        player = PCMStreamPlayer(sampleRate: DoubaoTTS.sampleRate)
        myLanguage = TalkLanguage.find(defaults.string(forKey: "translator-mine") ?? "zh-Hans")
        theirLanguage = TalkLanguage.find(defaults.string(forKey: "translator-theirs") ?? "en")
        speakTranslations = defaults.object(forKey: "translator-speak") as? Bool ?? true
        let bundledKey = Bundle.main.object(forInfoDictionaryKey: "DoubaoAPIKey") as? String ?? ""
        config = DoubaoASRConfig(
            apiKey: defaults.string(forKey: "translator-api-key") ?? bundledKey,
            resourceId: defaults.string(forKey: "translator-resource") ?? DoubaoASRConfig.defaultResourceId)
        useMyVoice = defaults.object(forKey: "translator-use-my-voice") as? Bool ?? true
        voiceResourceId = defaults.string(forKey: "translator-voice-resource") ?? "seed-icl-2.0"
        if let data = defaults.data(forKey: "translator-my-voice") {
            myVoice = try? JSONDecoder().decode(ClonedVoice.self, from: data)
        }
    }

    var isConfigured: Bool { !config.apiKey.trimmingCharacters(in: .whitespaces).isEmpty }
    var ringConnected: Bool { controller.state.phase == .connected }

    private func save() {
        defaults.set(myLanguage.id, forKey: "translator-mine")
        defaults.set(theirLanguage.id, forKey: "translator-theirs")
        defaults.set(speakTranslations, forKey: "translator-speak")
        defaults.set(config.apiKey, forKey: "translator-api-key")
        defaults.set(config.resourceId, forKey: "translator-resource")
        defaults.set(useMyVoice, forKey: "translator-use-my-voice")
        defaults.set(voiceResourceId, forKey: "translator-voice-resource")
        if let myVoice, let data = try? JSONEncoder().encode(myVoice) {
            defaults.set(data, forKey: "translator-my-voice")
        } else {
            defaults.removeObject(forKey: "translator-my-voice")
        }
    }

    func start() {
        guard !started else { return }
        started = true
        Task { [weak self] in
            guard let events = self?.controller.events() else { return }
            for await event in events { self?.handle(event) }
        }
    }

    func setActive(_ value: Bool) {
        guard active != value else { return }
        active = value
        dictation.setRingAudioClaimed(value)
        if value {
            configureAudioSession()
        } else {
            cancelTurn()
        }
    }

    func swapLanguages() {
        (myLanguage, theirLanguage) = (theirLanguage, myLanguage)
    }

    func clear() {
        cancelTurn()
        stopSpeaking()
        entries.removeAll()
    }

    // MARK: Turns

    private func beginTurn(_ speaker: Speaker) -> Bool {
        cancelTurn()
        lastError = nil
        guard isConfigured else {
            lastError = "请先在右上角设置里填写豆包 API Key"
            return false
        }
        stopSpeaking()
        let language = speaker == .me ? myLanguage : theirLanguage
        let session = DoubaoStreamingASR(config: config, language: language)
        let entry = TalkEntry(speaker: speaker)
        entries.append(entry)
        currentEntry = entry.id
        asr = session
        activeSpeaker = speaker
        session.start()
        let id = entry.id
        Task { [weak self] in
            for await event in session.events { self?.receive(event, for: id) }
        }
        return true
    }

    private func endTurn() {
        guard let id = currentEntry else { return }
        asr?.finish()
        activeSpeaker = nil
        level = 0
        update(id) { if $0.state == .listening { $0.state = .recognizing } }
    }

    private func cancelTurn() {
        stopMicrophone()
        ringSession = nil
        decoder = nil
        guard let id = currentEntry else { return }
        asr?.cancel()
        asr = nil
        currentEntry = nil
        activeSpeaker = nil
        level = 0
        if let index = entries.firstIndex(where: { $0.id == id }) {
            if entries[index].source.isEmpty { entries.remove(at: index) } else { entries[index].state = .done }
        }
    }

    private func receive(_ event: DoubaoStreamingASR.Event, for id: UUID) {
        guard let index = entries.firstIndex(where: { $0.id == id }) else { return }
        let speaker = entries[index].speaker
        switch event {
        case .partial(let text):
            entries[index].source = text
            entries[index].revision += 1
            requestTranslation(TranslationRequest(entry: id, revision: entries[index].revision, text: text, isFinal: false), from: speaker)
        case .final(let text):
            if currentEntry == id { currentEntry = nil; asr = nil }
            let finalText = text.isEmpty ? entries[index].source : text
            if finalText.isEmpty {
                entries.remove(at: index)
                return
            }
            entries[index].source = finalText
            entries[index].revision += 1
            entries[index].state = .done
            requestTranslation(TranslationRequest(entry: id, revision: entries[index].revision, text: finalText, isFinal: true), from: speaker)
        case .failed(let message):
            if currentEntry == id { currentEntry = nil; asr = nil; activeSpeaker = nil; stopMicrophone() }
            entries[index].state = .failed(message)
            lastError = message
        }
    }

    private func update(_ id: UUID, _ change: (inout TalkEntry) -> Void) {
        if let index = entries.firstIndex(where: { $0.id == id }) { change(&entries[index]) }
    }

    // MARK: Translation (driven by the view's `.translationTask`, iOS 18+)

    /// Called by a `.translationTask` closure: a fresh stream of texts to translate for one
    /// direction. A restarted task (languages changed) replaces the previous stream.
    func translationRequests(for speaker: Speaker) -> AsyncStream<TranslationRequest> {
        translators[speaker]?.finish()
        let (stream, continuation) = AsyncStream<TranslationRequest>.makeStream(bufferingPolicy: .unbounded)
        translators[speaker] = continuation
        return stream
    }

    /// Partial texts that were superseded while waiting are skipped.
    func isStale(_ request: TranslationRequest) -> Bool {
        guard let entry = entries.first(where: { $0.id == request.entry }) else { return true }
        return entry.revision != request.revision
    }

    func applyTranslation(_ request: TranslationRequest, text: String?) {
        guard let index = entries.firstIndex(where: { $0.id == request.entry }) else { return }
        guard let text, !text.isEmpty else {
            if request.isFinal, entries[index].translation.isEmpty { entries[index].translation = "（翻译失败）" }
            return
        }
        guard entries[index].revision == request.revision else { return }
        entries[index].translation = text
        if request.isFinal, speakTranslations {
            let mine = entries[index].speaker == .me
            speak(text, language: mine ? theirLanguage : myLanguage, inMyVoice: mine && canUseMyVoice)
        }
    }

    private func requestTranslation(_ request: TranslationRequest, from speaker: Speaker) {
        guard let continuation = translators[speaker] else { return }
        continuation.yield(request)
    }

    private func speak(_ text: String, language: TalkLanguage, inMyVoice: Bool) {
        guard inMyVoice, let voice = myVoice else {
            speakWithSystemVoice(text, language: language)
            return
        }
        let stream = DoubaoTTS.synthesize(text, speaker: voice.speakerId, resourceId: voiceResourceId, apiKey: config.apiKey)
        speakTask?.cancel()
        speakTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await self.player.play(stream)
            } catch is CancellationError {
            } catch {
                translatorLog.error("Cloned voice failed: \(error.localizedDescription, privacy: .public)")
                self.lastError = "我的声音合成失败，已改用系统语音：\(error.localizedDescription)"
                self.speakWithSystemVoice(text, language: language)
            }
        }
    }

    private func stopSpeaking() {
        speakTask?.cancel()
        speakTask = nil
        player.stop()
        synthesizer.stopSpeaking(at: .immediate)
    }

    private func speakWithSystemVoice(_ text: String, language: TalkLanguage) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: language.voice)
        utterance.rate = AVSpeechUtteranceDefaultSpeechRate
        synthesizer.speak(utterance)
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
        try? session.setActive(true)
    }

    // MARK: Phone microphone (the other person)

    func startTheirTurn() async {
        guard activeSpeaker == nil else { return }
        theirButtonHeld = true
        guard await PhoneMicrophone.requestPermission() else {
            lastError = "需要麦克风权限才能听对方说话"
            return
        }
        // The button may have been released while the permission prompt was up.
        guard theirButtonHeld, activeSpeaker == nil, beginTurn(.them) else { return }
        configureAudioSession()
        do {
            try microphone.start { [weak self] pcm, level in
                Task { @MainActor in
                    guard let self, self.activeSpeaker == .them else { return }
                    self.asr?.append(pcm)
                    self.level = level
                }
            }
            microphoneRunning = true
        } catch {
            lastError = error.localizedDescription
            cancelTurn()
        }
    }

    func endTheirTurn() {
        theirButtonHeld = false
        guard activeSpeaker == .them else { return }
        stopMicrophone()
        endTurn()
    }

    @ObservationIgnored private var microphoneRunning = false
    @ObservationIgnored private var theirButtonHeld = false
    private func stopMicrophone() {
        guard microphoneRunning else { return }
        microphoneRunning = false
        microphone.stop()
    }

    // MARK: Voice enrollment

    /// Records a voice sample from the phone microphone (15–30 s works best).
    func startVoiceRecording() async {
        guard activeSpeaker == nil, enrollment != .uploading else { return }
        guard isConfigured else {
            enrollment = .failed("请先填写豆包 API Key")
            return
        }
        guard await PhoneMicrophone.requestPermission() else {
            enrollment = .failed("需要麦克风权限")
            return
        }
        stopSpeaking()
        configureAudioSession()
        samplePCM = Data()
        enrollment = .recording(seconds: 0)
        do {
            try microphone.start { [weak self] pcm, level in
                Task { @MainActor in
                    guard let self, case .recording = self.enrollment else { return }
                    self.samplePCM.append(pcm)
                    self.enrollmentLevel = level
                }
            }
            microphoneRunning = true
        } catch {
            enrollment = .failed(error.localizedDescription)
            return
        }
        sampleTimer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, case .recording = self.enrollment else { return }
                let seconds = self.samplePCM.count / (16_000 * 2)
                self.enrollment = .recording(seconds: seconds)
                if seconds >= 30 { await self.finishVoiceRecording() }
            }
        }
    }

    /// Stops recording and uploads the sample for training.
    func finishVoiceRecording() async {
        guard case .recording = enrollment else { return }
        sampleTimer?.cancel()
        stopMicrophone()
        enrollmentLevel = 0
        let seconds = samplePCM.count / (16_000 * 2)
        guard seconds >= 8 else {
            enrollment = .failed("录音太短（\(seconds) 秒），至少 10 秒，15–30 秒效果最好")
            return
        }
        enrollment = .uploading
        let voice = myVoice ?? ClonedVoice.newCustom()
        do {
            var trained = try await DoubaoVoiceClone.train(voice, pcm16k: samplePCM, language: myLanguage.cloneLanguage, apiKey: config.apiKey)
            myVoice = trained
            enrollment = .training
            for _ in 0..<60 where !trained.isReady {
                if trained.status == 3 { throw DoubaoError(message: "训练失败，请换个安静的环境重新录") }
                try await Task.sleep(nanoseconds: 2_000_000_000)
                trained = try await DoubaoVoiceClone.status(trained, apiKey: config.apiKey)
                myVoice = trained
            }
            enrollment = trained.isReady ? .idle : .failed("训练超时，稍后点「刷新状态」")
        } catch {
            enrollment = .failed(error.localizedDescription)
        }
        samplePCM = Data()
    }

    func cancelVoiceRecording() {
        sampleTimer?.cancel()
        stopMicrophone()
        samplePCM = Data()
        enrollmentLevel = 0
        enrollment = .idle
    }

    /// Uses a prepaid `S_…` voice bought in the Volcengine console instead of a postpaid one.
    func setPrepaidSpeakerId(_ id: String) {
        let trimmed = id.trimmingCharacters(in: .whitespaces)
        myVoice = trimmed.isEmpty ? nil : ClonedVoice(speakerId: trimmed, isCustom: false)
    }

    func refreshVoiceStatus() async {
        guard let voice = myVoice else { return }
        do {
            myVoice = try await DoubaoVoiceClone.status(voice, apiKey: config.apiKey)
            enrollment = .idle
        } catch {
            enrollment = .failed(error.localizedDescription)
        }
    }

    /// Forgets the voice locally (the voice stays in the Volcengine account).
    func forgetVoice() {
        myVoice = nil
        enrollment = .idle
    }

    func previewMyVoice() {
        let samples = [
            "zh-Hans": "你好，这是我自己的声音，通过戒指在说话。",
            "en": "Hi! This is my own voice, speaking through my ring.",
            "ja": "こんにちは。これは私自身の声です。",
            "ko": "안녕하세요. 이건 제 목소리예요.",
            "fr": "Bonjour ! C'est ma propre voix.",
            "de": "Hallo! Das ist meine eigene Stimme.",
            "es": "¡Hola! Esta es mi propia voz.",
            "ru": "Привет! Это мой собственный голос.",
        ]
        speak(samples[theirLanguage.id] ?? samples["en"]!, language: theirLanguage, inMyVoice: true)
    }

    // MARK: Ring audio (me)

    private func handle(_ event: RingEvent) {
        guard active, event.epoch == controller.connectionEpoch else { return }
        let packet = event.packet
        switch packet.command {
        case 0x50f:
            guard let start = try? parseLiveStart(body: packet.body) else { return }
            if case .recording = enrollment { return }
            guard beginTurn(.me) else { return }
            do {
                decoder = try RingOpusDecoder(channels: UInt16(start.channels))
            } catch {
                lastError = "Opus 解码器初始化失败"
                cancelTurn()
                return
            }
            ringSession = start.sessionId
            ringChannels = Int(start.channels)
            ringNextSequence = 0
        case 0x510:
            guard let session = ringSession, let decoder,
                  let frame = try? parseLiveData(body: packet.body, channels: UInt8(ringChannels)),
                  frame.sessionId == session else { return }
            let sequence = Int(frame.sequence)
            guard sequence >= ringNextSequence else { return }
            if sequence > ringNextSequence {
                // Frames lost over Bluetooth: keep the timing with silence.
                asr?.append(Data(count: (sequence - ringNextSequence) * LiveCapture.frameBytes))
            }
            ringNextSequence = sequence + 1
            guard var pcm = try? decoder.decodePacket(packet: frame.data), !pcm.isEmpty else { return }
            if ringChannels == 2 { pcm = downmixStereo(pcm) }
            asr?.append(pcm)
            level = pcmAudioLevel(pcm)
        case 0x511:
            guard ringSession != nil else { return }
            ringSession = nil
            decoder = nil
            endTurn()
        default:
            return
        }
    }
}
