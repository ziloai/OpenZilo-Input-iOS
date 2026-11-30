import AVFoundation
import Foundation
import os

private let voiceLog = Logger(subsystem: "com.openzilo.connect", category: "DoubaoVoice")

/// The user's cloned Doubao voice.
///
/// Postpaid accounts create the voice through the API with a self-chosen `customId`
/// (`speaker_id = "custom_speaker_id"`); prepaid accounts use an `S_…` ID bought in the console.
struct ClonedVoice: Codable, Equatable, Sendable {
    /// `S_…` for prepaid voices, otherwise the custom ID.
    var speakerId: String
    var isCustom: Bool
    /// Doubao status: 0 NotFound, 1 Training, 2 Success, 3 Failed, 4 Active.
    var status: Int = 0
    var demoAudioURL: String?

    var isReady: Bool { status == 2 || status == 4 }

    static func newCustom() -> ClonedVoice {
        let suffix = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()
        return ClonedVoice(speakerId: "openzilo\(suffix)", isCustom: true)
    }

    /// Request fields that identify the voice for voice_clone / get_voice.
    var idFields: [String: Any] {
        isCustom ? ["speaker_id": "custom_speaker_id", "custom_speaker_id": speakerId] : ["speaker_id": speakerId]
    }
}

struct DoubaoError: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    static func from(status: Int, body: Data) -> DoubaoError {
        let json = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        let header = json?["header"] as? [String: Any]
        let code = json?["code"] ?? header?["code"] ?? status
        let message = json?["message"] as? String ?? header?["message"] as? String ?? String(decoding: body.prefix(200), as: UTF8.self)
        if message.contains("not granted") {
            return DoubaoError(message: "该 API Key 没有开通声音复刻 / 语音合成（\(code)）：请在火山引擎控制台开通「声音复刻 2.0」")
        }
        return DoubaoError(message: "豆包错误 \(code)：\(message)")
    }
}

/// Doubao voice cloning V3 (`/api/v3/tts/voice_clone`, `/api/v3/tts/get_voice`).
enum DoubaoVoiceClone {
    /// Uploads a voice sample (16 kHz mono PCM16, wrapped as WAV) and starts training.
    /// `language`: Doubao code, 0 = Chinese, 1 = English, 2 = Japanese, …
    static func train(_ voice: ClonedVoice, pcm16k: Data, language: Int, apiKey: String) async throws -> ClonedVoice {
        var body = voice.idFields
        body["audio"] = ["data": wav(pcm16k, sampleRate: 16_000).base64EncodedString(), "format": "wav"]
        body["language"] = language
        body["extra_params"] = ["enable_audio_denoise": true]
        return try await post("voice_clone", body: body, voice: voice, apiKey: apiKey)
    }

    static func status(_ voice: ClonedVoice, apiKey: String) async throws -> ClonedVoice {
        try await post("get_voice", body: voice.idFields, voice: voice, apiKey: apiKey)
    }

    private static func post(_ path: String, body: [String: Any], voice: ClonedVoice, apiKey: String) async throws -> ClonedVoice {
        var request = URLRequest(url: URL(string: "https://openspeech.bytedance.com/api/v3/tts/\(path)")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 60
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(apiKey, forHTTPHeaderField: "X-Api-Key")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Api-Request-Id")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw DoubaoError.from(status: status, body: data)
        }
        var result = voice
        result.status = json["status"] as? Int ?? result.status
        if let speakers = json["speaker_status"] as? [[String: Any]],
           let demo = speakers.compactMap({ $0["demo_audio"] as? String }).first(where: { !$0.isEmpty }) {
            result.demoAudioURL = demo
        }
        voiceLog.info("\(path, privacy: .public): status \(result.status)")
        return result
    }

    static func wav(_ pcm: Data, sampleRate: Int) -> Data {
        var data = Data()
        func append<T: FixedWidthInteger>(_ value: T) { withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) } }
        data.append(contentsOf: Array("RIFF".utf8)); append(UInt32(36 + pcm.count))
        data.append(contentsOf: Array("WAVEfmt ".utf8)); append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
        append(UInt32(sampleRate)); append(UInt32(sampleRate * 2)); append(UInt16(2)); append(UInt16(16))
        data.append(contentsOf: Array("data".utf8)); append(UInt32(pcm.count))
        data.append(pcm)
        return data
    }
}

/// Streaming synthesis with Doubao HTTP unidirectional TTS V3 (`/api/v3/tts/unidirectional`).
/// Yields 24 kHz mono PCM16LE chunks as they arrive.
enum DoubaoTTS {
    static let sampleRate = 24_000

    static func synthesize(_ text: String, speaker: String, resourceId: String, apiKey: String) -> AsyncThrowingStream<Data, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var request = URLRequest(url: URL(string: "https://openspeech.bytedance.com/api/v3/tts/unidirectional")!)
                    request.httpMethod = "POST"
                    request.timeoutInterval = 30
                    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    request.setValue(apiKey, forHTTPHeaderField: "X-Api-Key")
                    request.setValue(resourceId, forHTTPHeaderField: "X-Api-Resource-Id")
                    request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Api-Request-Id")
                    let body: [String: Any] = [
                        "user": ["uid": "openzilo-ios"],
                        "req_params": [
                            "text": text,
                            "speaker": speaker,
                            "audio_params": ["format": "pcm", "sample_rate": sampleRate],
                        ],
                    ]
                    request.httpBody = try JSONSerialization.data(withJSONObject: body)
                    let (bytes, response) = try await URLSession.shared.bytes(for: request)
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    var splitter = JSONObjectSplitter()
                    var errorBody = Data()
                    for try await byte in bytes {
                        if status != 200 { errorBody.append(byte); continue }
                        guard let object = splitter.feed(byte) else { continue }
                        guard let json = try? JSONSerialization.jsonObject(with: object) as? [String: Any] else { continue }
                        let code = json["code"] as? Int ?? (json["header"] as? [String: Any])?["code"] as? Int ?? 0
                        if let audio = json["data"] as? String, let pcm = Data(base64Encoded: audio), !pcm.isEmpty {
                            continuation.yield(pcm)
                        } else if code != 0 && code != 20_000_000 {
                            throw DoubaoError.from(status: status, body: object)
                        }
                    }
                    if status != 200 { throw DoubaoError.from(status: status, body: errorBody) }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}

/// Splits a byte stream of concatenated JSON objects (with or without newlines between them).
struct JSONObjectSplitter {
    private var buffer = Data()
    private var depth = 0
    private var inString = false
    private var escaped = false

    mutating func feed(_ byte: UInt8) -> Data? {
        if depth == 0 && byte != UInt8(ascii: "{") { return nil }
        buffer.append(byte)
        if inString {
            if escaped { escaped = false } else if byte == UInt8(ascii: "\\") { escaped = true } else if byte == UInt8(ascii: "\"") { inString = false }
            return nil
        }
        switch byte {
        case UInt8(ascii: "\""): inString = true
        case UInt8(ascii: "{"): depth += 1
        case UInt8(ascii: "}"):
            depth -= 1
            if depth == 0 {
                defer { buffer = Data() }
                return buffer
            }
        default: break
        }
        return nil
    }
}

/// Plays streamed PCM16 chunks with low latency.
@MainActor
final class PCMStreamPlayer {
    private let engine = AVAudioEngine()
    private let node = AVAudioPlayerNode()
    private let format: AVAudioFormat
    private var generation = 0

    init(sampleRate: Int) {
        format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(sampleRate), channels: 1, interleaved: false)!
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: format)
    }

    /// Plays the stream; returns when it has been scheduled completely. Throws if the stream
    /// fails before any audio arrived (so the caller can fall back).
    func play(_ stream: AsyncThrowingStream<Data, Error>) async throws {
        stop()
        generation += 1
        let current = generation
        if !engine.isRunning { try engine.start() }
        var started = false
        var carry = Data()
        do {
            for try await chunk in stream {
                guard current == generation else { return }
                carry.append(chunk)
                let usable = carry.count / 2 * 2
                guard usable > 0, let buffer = makeBuffer(carry.prefix(usable)) else { continue }
                carry.removeFirst(usable)
                node.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
                if !started {
                    node.play()
                    started = true
                }
            }
        } catch {
            if !started { throw error }
            voiceLog.error("TTS stream ended early: \(error.localizedDescription, privacy: .public)")
        }
    }

    func stop() {
        generation += 1
        node.stop()
    }

    private func makeBuffer(_ pcm: Data) -> AVAudioPCMBuffer? {
        let frames = pcm.count / 2
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)) else { return nil }
        buffer.frameLength = AVAudioFrameCount(frames)
        let output = buffer.floatChannelData![0]
        pcm.withUnsafeBytes { raw in
            for index in 0..<frames {
                let value = Int16(bitPattern: UInt16(raw[index * 2]) | (UInt16(raw[index * 2 + 1]) << 8))
                output[index] = Float(value) / 32_768
            }
        }
        return buffer
    }
}
