import Foundation
import SherpaOnnxC
import os

private let speechLog = Logger(subsystem: "com.openzilo.connect", category: "Speech")

/// Owns `strdup` copies of strings passed to sherpa-onnx configs for the duration of a call.
private final class CStrings {
    private var pointers: [UnsafeMutablePointer<CChar>] = []

    func callAsFunction(_ value: String) -> UnsafePointer<CChar> {
        let pointer = strdup(value)!
        pointers.append(pointer)
        return UnsafePointer(pointer)
    }

    deinit { pointers.forEach { free($0) } }
}

private func floatSamples(_ pcm: Data) -> [Float] {
    var samples = [Float](repeating: 0, count: pcm.count / 2)
    pcm.withUnsafeBytes { raw in
        for index in samples.indices {
            let low = UInt16(raw[index * 2])
            let high = UInt16(raw[index * 2 + 1])
            samples[index] = Float(Int16(bitPattern: low | high << 8)) / 32768
        }
    }
    return samples
}

private func milliseconds(since start: Date) -> Int {
    Int(Date().timeIntervalSince(start) * 1000)
}

private let supportedRates: Set<Int> = [16_000, 24_000, 32_000, 44_100, 48_000]

private func requireInstalled(_ directory: URL, _ names: [String]) throws {
    for name in names where !FileManager.default.fileExists(atPath: directory.appendingPathComponent(name).path) {
        throw SpeechModelError.notInstalled
    }
}

/// Local recognition with sherpa-onnx: a streaming bilingual Zipformer for live preview and
/// SenseVoice for the final text. Port of Input's `LocalSpeech`.
///
/// Unlike Android, the two models live on separate serial queues. That lets SenseVoice load
/// while the user is still speaking (`prepareFinal`) instead of after the button is released,
/// which on iOS is the largest part of the wait because the app recognizes in the background.
public final class LocalSpeech: Sendable {
    private let streaming: StreamingEngine
    private let offline: OfflineEngine

    public init(modelDirectory: URL) {
        streaming = StreamingEngine(modelDirectory: modelDirectory)
        offline = OfflineEngine(modelDirectory: modelDirectory)
    }

    /// Loads both models ahead of use, in parallel, and runs one silent inference through each so
    /// ONNX Runtime allocates its buffers before the first real recording. Errors are ignored;
    /// real use reports them.
    public func prepare() async {
        async let live: Void = prepareStreaming()
        async let final: Void = prepareFinal()
        _ = await (live, final)
    }

    /// Loads and warms SenseVoice ahead of `recognize`. Errors are ignored; `recognize` reports them.
    public func prepareFinal() async {
        _ = try? await offline.warmUp()
    }

    private func prepareStreaming() async {
        _ = try? await streaming.warmUp()
    }

    public func beginStreaming() async throws { try await streaming.begin() }

    public func acceptStreaming(_ pcm: Data, sampleRate: Int) async throws -> String {
        try await streaming.accept(pcm, sampleRate: sampleRate)
    }

    public func finishStreaming() async throws -> String { try await streaming.finish() }

    public func cancelStreaming() async { await streaming.cancel() }

    /// Recognizes a whole utterance (mono PCM16LE) with SenseVoice.
    public func recognize(_ pcm: Data, sampleRate: Int) async throws -> String {
        try await offline.recognize(pcm, sampleRate: sampleRate)
    }

    /// Frees both models; they are reloaded on the next use.
    public func release() async {
        await streaming.release()
        await offline.release()
    }
}

/// Streaming Zipformer. Live preview is light, so it uses at most two threads and leaves the
/// performance cores to SenseVoice when both run at once.
private actor StreamingEngine {
    private let queue = DispatchSerialQueue(label: "com.openzilo.connect.speech.streaming", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let modelDirectory: URL
    private var engine: OpaquePointer?
    private var stream: OpaquePointer?
    private var threads = 0
    private var warmed = false

    init(modelDirectory: URL) {
        self.modelDirectory = modelDirectory
    }

    /// Loads the model and decodes half a second of silence on a throwaway stream. Skipped while
    /// a live session is open, because reloading for a new thread count would end it.
    func warmUp() throws {
        guard stream == nil else { return }
        let engine = try load()
        guard !warmed else { return }
        let startedAt = Date()
        guard let probe = SherpaOnnxCreateOnlineStream(engine) else { return }
        defer { SherpaOnnxDestroyOnlineStream(probe) }
        let silence = [Float](repeating: 0, count: 16_000 / 2)
        silence.withUnsafeBufferPointer { buffer in
            SherpaOnnxOnlineStreamAcceptWaveform(probe, 16_000, buffer.baseAddress, Int32(buffer.count))
        }
        SherpaOnnxOnlineStreamInputFinished(probe)
        while SherpaOnnxIsOnlineStreamReady(engine, probe) != 0 { SherpaOnnxDecodeOnlineStream(engine, probe) }
        if let result = SherpaOnnxGetOnlineStreamResult(engine, probe) { SherpaOnnxDestroyOnlineRecognizerResult(result) }
        warmed = true
        speechLog.info("Streaming model warmed: warmMs=\(milliseconds(since: startedAt))")
    }

    deinit {
        if let stream { SherpaOnnxDestroyOnlineStream(stream) }
        if let engine { SherpaOnnxDestroyOnlineRecognizer(engine) }
    }

    private func path(_ name: String) -> String { modelDirectory.appendingPathComponent(name).path }

    @discardableResult
    func load() throws -> OpaquePointer {
        try Task.checkCancellation()
        try requireInstalled(modelDirectory, [ModelFile.streamingEncoder, ModelFile.streamingDecoder,
                                              ModelFile.streamingJoiner, ModelFile.streamingTokens])
        let count = min(currentSpeechThreads(), 2)
        if let engine, threads == count { return engine }
        destroyStream()
        if let engine { SherpaOnnxDestroyOnlineRecognizer(engine) }
        engine = nil
        let startedAt = Date()
        let strings = CStrings()
        var config = SherpaOnnxOnlineRecognizerConfig()
        config.feat_config.sample_rate = 16_000
        config.feat_config.feature_dim = 80
        config.model_config.transducer.encoder = strings(path(ModelFile.streamingEncoder))
        config.model_config.transducer.decoder = strings(path(ModelFile.streamingDecoder))
        config.model_config.transducer.joiner = strings(path(ModelFile.streamingJoiner))
        config.model_config.tokens = strings(path(ModelFile.streamingTokens))
        config.model_config.num_threads = Int32(count)
        config.model_config.provider = strings("cpu")
        config.model_config.model_type = strings("zipformer")
        config.decoding_method = strings("greedy_search")
        config.enable_endpoint = 0
        guard let created = SherpaOnnxCreateOnlineRecognizer(&config) else {
            throw SpeechModelError.engine("Could not load the streaming speech model")
        }
        engine = created
        threads = count
        warmed = false
        speechLog.info("Streaming model loaded: threads=\(count), loadMs=\(milliseconds(since: startedAt))")
        return created
    }

    func begin() throws {
        let engine = try load()
        destroyStream()
        stream = SherpaOnnxCreateOnlineStream(engine)
        guard stream != nil else { throw SpeechModelError.engine("Could not start live transcription") }
    }

    func accept(_ pcm: Data, sampleRate: Int) throws -> String {
        try Task.checkCancellation()
        guard supportedRates.contains(sampleRate),
              !pcm.isEmpty, pcm.count % 2 == 0, pcm.count <= sampleRate * 2 * 60 else {
            throw SpeechModelError.engine("Invalid audio chunk")
        }
        guard let engine else { throw SpeechModelError.engine("Streaming model is not loaded") }
        guard let stream else { throw SpeechModelError.engine("Streaming session has not started") }
        let samples = floatSamples(pcm)
        samples.withUnsafeBufferPointer { buffer in
            SherpaOnnxOnlineStreamAcceptWaveform(stream, Int32(sampleRate), buffer.baseAddress, Int32(buffer.count))
        }
        while SherpaOnnxIsOnlineStreamReady(engine, stream) != 0 { SherpaOnnxDecodeOnlineStream(engine, stream) }
        return text(engine, stream)
    }

    func finish() throws -> String {
        guard let engine else { throw SpeechModelError.engine("Streaming model is not loaded") }
        guard let stream else { throw SpeechModelError.engine("Streaming session has not started") }
        SherpaOnnxOnlineStreamInputFinished(stream)
        while SherpaOnnxIsOnlineStreamReady(engine, stream) != 0 { SherpaOnnxDecodeOnlineStream(engine, stream) }
        let result = text(engine, stream)
        destroyStream()
        return result
    }

    func cancel() { destroyStream() }

    func release() {
        destroyStream()
        if let engine { SherpaOnnxDestroyOnlineRecognizer(engine) }
        engine = nil
        threads = 0
        warmed = false
    }

    private func text(_ engine: OpaquePointer, _ stream: OpaquePointer) -> String {
        guard let result = SherpaOnnxGetOnlineStreamResult(engine, stream) else { return "" }
        defer { SherpaOnnxDestroyOnlineRecognizerResult(result) }
        return (result.pointee.text.map { String(cString: $0) } ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func destroyStream() {
        if let stream { SherpaOnnxDestroyOnlineStream(stream) }
        stream = nil
    }
}

/// SenseVoice for the final text.
private actor OfflineEngine {
    private let queue = DispatchSerialQueue(label: "com.openzilo.connect.speech.offline", qos: .userInitiated)
    nonisolated var unownedExecutor: UnownedSerialExecutor { queue.asUnownedSerialExecutor() }

    private let modelDirectory: URL
    private var engine: OpaquePointer?
    private var threads = 0
    private var warmed = false

    init(modelDirectory: URL) {
        self.modelDirectory = modelDirectory
    }

    deinit {
        if let engine { SherpaOnnxDestroyOfflineRecognizer(engine) }
    }

    /// Loads the model and recognizes half a second of silence once per load.
    func warmUp() throws {
        let engine = try load()
        guard !warmed else { return }
        let startedAt = Date()
        guard let stream = SherpaOnnxCreateOfflineStream(engine) else { return }
        defer { SherpaOnnxDestroyOfflineStream(stream) }
        let silence = [Float](repeating: 0, count: 16_000 / 2)
        silence.withUnsafeBufferPointer { buffer in
            SherpaOnnxAcceptWaveformOffline(stream, 16_000, buffer.baseAddress, Int32(buffer.count))
        }
        SherpaOnnxDecodeOfflineStream(engine, stream)
        if let result = SherpaOnnxGetOfflineStreamResult(stream) { SherpaOnnxDestroyOfflineRecognizerResult(result) }
        warmed = true
        speechLog.info("SenseVoice warmed: warmMs=\(milliseconds(since: startedAt))")
    }

    private func path(_ name: String) -> String { modelDirectory.appendingPathComponent(name).path }

    @discardableResult
    func load() throws -> OpaquePointer {
        try Task.checkCancellation()
        try requireInstalled(modelDirectory, [ModelFile.senseVoice, ModelFile.senseVoiceTokens])
        let count = currentSpeechThreads()
        if let engine, threads == count { return engine }
        if let engine { SherpaOnnxDestroyOfflineRecognizer(engine) }
        engine = nil
        let startedAt = Date()
        let strings = CStrings()
        var config = SherpaOnnxOfflineRecognizerConfig()
        config.feat_config.sample_rate = 16_000
        config.feat_config.feature_dim = 80
        config.model_config.sense_voice.model = strings(path(ModelFile.senseVoice))
        config.model_config.sense_voice.language = strings("auto")
        config.model_config.sense_voice.use_itn = 1
        config.model_config.tokens = strings(path(ModelFile.senseVoiceTokens))
        config.model_config.num_threads = Int32(count)
        config.model_config.provider = strings("cpu")
        config.decoding_method = strings("greedy_search")
        guard let created = SherpaOnnxCreateOfflineRecognizer(&config) else {
            throw SpeechModelError.engine("Could not load the speech model")
        }
        engine = created
        threads = count
        warmed = false
        speechLog.info("SenseVoice loaded: threads=\(count), loadMs=\(milliseconds(since: startedAt))")
        return created
    }

    func recognize(_ pcm: Data, sampleRate: Int) throws -> String {
        guard supportedRates.contains(sampleRate),
              !pcm.isEmpty, pcm.count % 2 == 0, pcm.count <= sampleRate * 2 * 60 else {
            throw SpeechModelError.engine("Invalid recording")
        }
        let startedAt = Date()
        let engine = try load()
        let loadMs = milliseconds(since: startedAt)
        try Task.checkCancellation()
        guard let stream = SherpaOnnxCreateOfflineStream(engine) else {
            throw SpeechModelError.engine("Could not start recognition")
        }
        defer { SherpaOnnxDestroyOfflineStream(stream) }
        let samples = floatSamples(pcm)
        samples.withUnsafeBufferPointer { buffer in
            SherpaOnnxAcceptWaveformOffline(stream, Int32(sampleRate), buffer.baseAddress, Int32(buffer.count))
        }
        SherpaOnnxDecodeOfflineStream(engine, stream)
        try Task.checkCancellation()
        guard let result = SherpaOnnxGetOfflineStreamResult(stream) else { return "" }
        defer { SherpaOnnxDestroyOfflineRecognizerResult(result) }
        let text = (result.pointee.text.map { String(cString: $0) } ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let audioMs = samples.count * 1000 / sampleRate
        speechLog.info("Local inference complete: threads=\(self.threads), audioMs=\(audioMs), loadMs=\(loadMs), elapsedMs=\(milliseconds(since: startedAt)), empty=\(text.isEmpty)")
        return text
    }

    func release() {
        if let engine { SherpaOnnxDestroyOfflineRecognizer(engine) }
        engine = nil
        threads = 0
        warmed = false
    }
}
