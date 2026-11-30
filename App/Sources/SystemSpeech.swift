#if compiler(>=6.2)
import AVFoundation
import Foundation
import OpenZiloSpeech
import Speech
import os

private let systemSpeechLog = Logger(subsystem: "com.openzilo.connect", category: "SystemSpeech")

/// Which Apple module recognizes a locale. `SpeechTranscriber` is the newer long-form model;
/// `DictationTranscriber` (the keyboard dictation model) covers locales it does not.
@available(iOS 26.0, *)
enum SystemTranscriber: Sendable {
    case speech(Locale)
    case dictation(Locale)

    var locale: Locale {
        switch self {
        case .speech(let locale), .dictation(let locale): return locale
        }
    }

    var name: String {
        switch self {
        case .speech: return "SpeechTranscriber"
        case .dictation: return "DictationTranscriber"
        }
    }

    /// Picks the module for `locale`, or nil when neither supports it on this device.
    static func resolve(_ locale: Locale) async -> SystemTranscriber? {
        if SpeechTranscriber.isAvailable, let match = await SpeechTranscriber.supportedLocale(equivalentTo: locale) {
            return .speech(match)
        }
        if let match = await DictationTranscriber.supportedLocale(equivalentTo: locale) {
            return .dictation(match)
        }
        return nil
    }

    func makeModule() -> any SpeechModule {
        switch self {
        case .speech(let locale):
            return SpeechTranscriber(locale: locale, transcriptionOptions: [], reportingOptions: [.volatileResults], attributeOptions: [])
        case .dictation(let locale):
            return DictationTranscriber(locale: locale, preset: .progressiveShortDictation)
        }
    }

    func isInstalled() async -> Bool {
        let wanted = locale.identifier(.bcp47)
        let installed: [Locale]
        switch self {
        case .speech: installed = await SpeechTranscriber.installedLocales
        case .dictation: installed = await DictationTranscriber.installedLocales
        }
        return installed.contains { $0.identifier(.bcp47) == wanted }
    }
}

/// On-device recognition with Apple's `SpeechAnalyzer` (iOS 26). The model runs in a system
/// process, so it costs this app neither the 418 MB download nor resident memory, and stays
/// loaded between recordings. Final text comes from the streaming session itself.
@available(iOS 26.0, *)
actor SystemSpeech: SpeechEngine {
    nonisolated var needsFinalPass: Bool { false }

    private struct Session {
        let id: UUID
        let analyzer: SpeechAnalyzer
        let input: AsyncStream<AnalyzerInput>.Continuation
        let converter: AVAudioConverter?
        let format: AVAudioFormat
        let results: Task<Void, Error>
    }

    private struct Prepared {
        let analyzer: SpeechAnalyzer
        let module: any SpeechModule
        let format: AVAudioFormat
    }

    private let transcriber: SystemTranscriber
    private var prepared: Prepared?
    private var session: Session?
    /// The session whose results are being collected; set before the analyzer starts.
    private var activeId: UUID?
    private var finalized = ""
    private var volatile = ""

    init(transcriber: SystemTranscriber) {
        self.transcriber = transcriber
    }

    private var transcript: String {
        (finalized + volatile).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: SpeechEngine

    func prepare() async {
        do {
            _ = try await preparedAnalyzer()
        } catch {
            systemSpeechLog.warning("SpeechAnalyzer prepare failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    func prepareFinal() async { await prepare() }

    func beginStreaming() async throws {
        await cancelStreaming()
        let startedAt = Date()
        let ready = try await preparedAnalyzer()
        prepared = nil
        finalized = ""
        volatile = ""
        let id = UUID()
        activeId = id
        let results = consume(ready.module, session: id)
        let (stream, input) = AsyncStream<AnalyzerInput>.makeStream()
        do {
            try await ready.analyzer.start(inputSequence: stream)
        } catch {
            activeId = nil
            results.cancel()
            throw error
        }
        let source = Self.ringFormat
        let converter = source == ready.format ? nil : AVAudioConverter(from: source, to: ready.format)
        session = Session(id: id, analyzer: ready.analyzer, input: input, converter: converter, format: ready.format, results: results)
        systemSpeechLog.info("SpeechAnalyzer session started: \(self.transcriber.name, privacy: .public) \(self.transcriber.locale.identifier, privacy: .public), startMs=\(Int(Date().timeIntervalSince(startedAt) * 1000))")
    }

    func acceptStreaming(_ pcm: Data, sampleRate: Int) async throws -> String {
        guard let session else { throw SpeechModelError.engine("Streaming session has not started") }
        guard sampleRate == LiveRate.value, !pcm.isEmpty, pcm.count % 2 == 0 else {
            throw SpeechModelError.engine("Invalid audio chunk")
        }
        let buffer = try Self.convert(Self.makeBuffer(pcm), with: session.converter, to: session.format)
        session.input.yield(AnalyzerInput(buffer: buffer))
        return transcript
    }

    func finishStreaming() async throws -> String {
        guard let session else { throw SpeechModelError.engine("Streaming session has not started") }
        let startedAt = Date()
        session.input.finish()
        do {
            try await session.analyzer.finalizeAndFinishThroughEndOfInput()
            try await session.results.value
        } catch {
            self.session = nil
            activeId = nil
            await session.analyzer.cancelAndFinishNow()
            session.results.cancel()
            throw error
        }
        self.session = nil
        activeId = nil
        // Everything should be final after finalizing; keep any leftover volatile text anyway.
        let text = transcript
        volatile = ""
        systemSpeechLog.info("SpeechAnalyzer finished: finalizeMs=\(Int(Date().timeIntervalSince(startedAt) * 1000)), empty=\(text.isEmpty)")
        // Have the next recording's analyzer ready.
        Task { await self.prepare() }
        return text
    }

    func cancelStreaming() async {
        guard let session else { return }
        self.session = nil
        activeId = nil
        session.input.finish()
        session.results.cancel()
        await session.analyzer.cancelAndFinishNow()
    }

    func recognize(_ pcm: Data, sampleRate: Int) async throws -> String {
        try await beginStreaming()
        do {
            _ = try await acceptStreaming(pcm, sampleRate: sampleRate)
            return try await finishStreaming()
        } catch {
            await cancelStreaming()
            throw error
        }
    }

    func release() async {
        await cancelStreaming()
        prepared = nil
    }

    // MARK: Internals

    /// An analyzer with the model loaded, created ahead of the next recording when possible.
    private func preparedAnalyzer() async throws -> Prepared {
        if let prepared { return prepared }
        let startedAt = Date()
        guard await transcriber.isInstalled() else { throw SpeechModelError.notInstalled }
        let module = transcriber.makeModule()
        guard let format = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw SpeechModelError.engine("No audio format is available for on-device recognition")
        }
        // Keep the system model loaded for the life of the app so later recordings start warm.
        let analyzer = SpeechAnalyzer(modules: [module], options: .init(priority: .userInitiated, modelRetention: .processLifetime))
        try await analyzer.prepareToAnalyze(in: format)
        let ready = Prepared(analyzer: analyzer, module: module, format: format)
        if let current = prepared { return current }
        prepared = ready
        systemSpeechLog.info("SpeechAnalyzer prepared: format=\(format.description, privacy: .public), prepareMs=\(Int(Date().timeIntervalSince(startedAt) * 1000))")
        return ready
    }

    private func consume(_ module: any SpeechModule, session id: UUID) -> Task<Void, Error> {
        if let module = module as? SpeechTranscriber {
            return Task { [weak self] in
                for try await result in module.results {
                    await self?.apply(String(result.text.characters), final: result.isFinal, session: id)
                }
            }
        }
        if let module = module as? DictationTranscriber {
            return Task { [weak self] in
                for try await result in module.results {
                    await self?.apply(String(result.text.characters), final: result.isFinal, session: id)
                }
            }
        }
        return Task {}
    }

    private func apply(_ text: String, final: Bool, session id: UUID) {
        // Results of a cancelled session may still arrive after the next one begins.
        guard id == activeId else { return }
        if final {
            finalized += text
            volatile = ""
        } else {
            volatile = text
        }
    }

    private static let ringFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: Double(LiveRate.value),
                                                  channels: 1, interleaved: true)!

    private static func makeBuffer(_ pcm: Data) throws -> AVAudioPCMBuffer {
        let frames = AVAudioFrameCount(pcm.count / 2)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: ringFormat, frameCapacity: frames),
              let channel = buffer.int16ChannelData?[0] else {
            throw SpeechModelError.engine("Could not allocate an audio buffer")
        }
        buffer.frameLength = frames
        pcm.withUnsafeBytes { raw in
            if let base = raw.baseAddress { memcpy(channel, base, pcm.count) }
        }
        return buffer
    }

    private static func convert(_ buffer: AVAudioPCMBuffer, with converter: AVAudioConverter?,
                                to format: AVAudioFormat) throws -> AVAudioPCMBuffer {
        guard let converter else { return buffer }
        let ratio = format.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 64
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            throw SpeechModelError.engine("Could not allocate an audio buffer")
        }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return buffer
        }
        if status == .error {
            throw SpeechModelError.engine("Audio conversion failed: \(error?.localizedDescription ?? "unknown")")
        }
        return output
    }
}

/// The ring's decoded audio rate (`LiveCapture.sampleRate`), repeated here so this file does not
/// depend on OpenZiloDictation.
private enum LiveRate {
    static let value = 16_000
}
#endif
