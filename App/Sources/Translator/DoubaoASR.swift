import Foundation
import os

private let asrLog = Logger(subsystem: "com.openzilo.connect", category: "DoubaoASR")

/// Credentials and endpoint for Doubao (Volcengine) big-model streaming speech recognition.
struct DoubaoASRConfig: Equatable, Sendable {
    var apiKey: String
    /// `volc.seedasr.sauc.duration` (model 2.0, billed by duration) by default.
    var resourceId: String

    static let defaultResourceId = "volc.seedasr.sauc.duration"
}

/// One streaming recognition request over Doubao's binary WebSocket protocol
/// (https://www.volcengine.com/docs/6561/1354869).
///
/// Chinese and English use `bigmodel_async`, which streams partial results as you speak. Other
/// languages need `bigmodel_nostream` with an explicit `language`, which only answers once the
/// last packet is sent.
///
/// Frames: 4-byte header (version/size, type/flags, serialization/compression, reserved),
/// big-endian payload size, payload. Frames are sent uncompressed; responses are gunzipped if
/// the server compresses them.
final class DoubaoStreamingASR: @unchecked Sendable {
    enum Event: Sendable {
        case partial(String)
        case final(String)
        case failed(String)
    }

    let events: AsyncStream<Event>
    private let eventContinuation: AsyncStream<Event>.Continuation
    private let outgoing: AsyncStream<Data>
    private let outgoingContinuation: AsyncStream<Data>.Continuation
    private let task: URLSessionWebSocketTask
    private let lock = NSLock()
    private var buffer = Data()
    private var finished = false
    private var lastText = ""
    private var ended = false

    /// 200 ms of 16 kHz mono PCM16, the packet size Doubao recommends.
    private static let chunkBytes = 6_400

    init(config: DoubaoASRConfig, language: TalkLanguage) {
        let path = language.streamsPartials ? "bigmodel_async" : "bigmodel_nostream"
        var request = URLRequest(url: URL(string: "wss://openspeech.bytedance.com/api/v3/sauc/\(path)")!)
        request.setValue(config.apiKey, forHTTPHeaderField: "X-Api-Key")
        request.setValue(config.resourceId, forHTTPHeaderField: "X-Api-Resource-Id")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "X-Api-Connect-Id")
        request.timeoutInterval = 15
        task = URLSession.shared.webSocketTask(with: request)
        let eventPair = AsyncStream<Event>.makeStream(bufferingPolicy: .unbounded)
        events = eventPair.stream
        eventContinuation = eventPair.continuation
        let outgoingPair = AsyncStream<Data>.makeStream(bufferingPolicy: .unbounded)
        outgoing = outgoingPair.stream
        outgoingContinuation = outgoingPair.continuation

        var audio: [String: Any] = ["format": "pcm", "codec": "raw", "rate": 16_000, "bits": 16, "channel": 1]
        if !language.streamsPartials { audio["language"] = language.asrCode }
        let body: [String: Any] = [
            "user": ["uid": "openzilo-ios"],
            "audio": audio,
            "request": ["model_name": "bigmodel", "enable_itn": true, "enable_punc": true, "result_type": "full"],
        ]
        let json = (try? JSONSerialization.data(withJSONObject: body)) ?? Data()
        outgoingContinuation.yield(Self.frame(type: 0x1, flags: 0x0, serialization: 0x1, payload: json))
    }

    func start() {
        task.resume()
        Task.detached { [self] in
            // A single sender keeps packets in order.
            for await frame in outgoing {
                do {
                    try await task.send(.data(frame))
                } catch {
                    fail("Send failed: \(error.localizedDescription)")
                    return
                }
            }
        }
        Task.detached { [self] in await receiveLoop() }
    }

    /// Appends mono PCM16LE at 16 kHz.
    func append(_ pcm: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard !finished else { return }
        buffer.append(pcm)
        while buffer.count >= Self.chunkBytes {
            let chunk = buffer.prefix(Self.chunkBytes)
            buffer.removeFirst(Self.chunkBytes)
            outgoingContinuation.yield(Self.frame(type: 0x2, flags: 0x0, serialization: 0x0, payload: Data(chunk)))
        }
    }

    /// Sends the remaining audio as the last packet. The final result follows as `.final`.
    func finish() {
        lock.lock()
        guard !finished else { lock.unlock(); return }
        finished = true
        let rest = buffer
        buffer = Data()
        lock.unlock()
        outgoingContinuation.yield(Self.frame(type: 0x2, flags: 0x2, serialization: 0x0, payload: rest))
        outgoingContinuation.finish()
        // Fall back to the last partial result if the server never sends the final one.
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self else { return }
            self.complete(with: .final(self.lock.withLock { self.lastText }))
        }
    }

    func cancel() {
        outgoingContinuation.finish()
        task.cancel(with: .goingAway, reason: nil)
        lock.withLock { ended = true }
        eventContinuation.finish()
    }

    private func receiveLoop() async {
        while true {
            let message: URLSessionWebSocketTask.Message
            do {
                message = try await task.receive()
            } catch {
                let status = (task.response as? HTTPURLResponse)?.statusCode
                if let status, status != 101 {
                    fail(status == 401 || status == 403 ? "API Key 无效或没有开通该资源 (HTTP \(status))" : "HTTP \(status)")
                } else {
                    fail(error.localizedDescription)
                }
                return
            }
            guard case .data(let data) = message else { continue }
            switch Self.parse(data) {
            case .result(let text, let last):
                if last {
                    complete(with: .final(text))
                    return
                }
                let changed = lock.withLock { () -> Bool in
                    guard !text.isEmpty, text != lastText else { return false }
                    lastText = text
                    return true
                }
                if changed { eventContinuation.yield(.partial(text)) }
            case .error(let code, let text):
                asrLog.error("Doubao error \(code): \(text, privacy: .public)")
                fail("豆包 ASR 错误 \(code)：\(text)")
                return
            case .ignored:
                continue
            }
        }
    }

    private func fail(_ message: String) {
        complete(with: .failed(message))
    }

    private func complete(with event: Event) {
        let first = lock.withLock { () -> Bool in
            guard !ended else { return false }
            ended = true
            return true
        }
        guard first else { return }
        eventContinuation.yield(event)
        eventContinuation.finish()
        outgoingContinuation.finish()
        task.cancel(with: .normalClosure, reason: nil)
    }

    // MARK: Binary protocol

    private static func frame(type: UInt8, flags: UInt8, serialization: UInt8, payload: Data) -> Data {
        var data = Data([0x11, (type << 4) | flags, serialization << 4, 0x00])
        var size = UInt32(payload.count).bigEndian
        withUnsafeBytes(of: &size) { data.append(contentsOf: $0) }
        data.append(payload)
        return data
    }

    private enum Parsed {
        case result(text: String, last: Bool)
        case error(code: UInt32, message: String)
        case ignored
    }

    private static func parse(_ raw: Data) -> Parsed {
        let data = Data(raw) // rebase indices to 0
        guard data.count >= 4 else { return .ignored }
        let headerSize = Int(data[0] & 0x0F) * 4
        let type = data[1] >> 4
        let flags = data[1] & 0x0F
        let compressed = (data[2] & 0x0F) == 0x1
        var offset = headerSize
        func uint32() -> UInt32? {
            guard data.count >= offset + 4 else { return nil }
            let value = data[offset..<offset + 4].reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            offset += 4
            return value
        }
        if type == 0xF {
            guard let code = uint32(), let size = uint32(), data.count >= offset + Int(size) else {
                return .error(code: 0, message: "Malformed error frame")
            }
            var body = Data(data[offset..<offset + Int(size)])
            if compressed, let plain = gunzip(body) { body = plain }
            return .error(code: code, message: String(decoding: body, as: UTF8.self))
        }
        guard type == 0x9 else { return .ignored }
        if flags & 0x1 != 0 { _ = uint32() } // sequence
        guard let size = uint32(), data.count >= offset + Int(size) else { return .ignored }
        var payload = Data(data[offset..<offset + Int(size)])
        if compressed { payload = gunzip(payload) ?? Data() }
        let last = flags == 0x2 || flags == 0x3
        guard let json = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let result = json["result"] as? [String: Any] else {
            return last ? .result(text: "", last: true) : .ignored
        }
        return .result(text: result["text"] as? String ?? "", last: last)
    }

    /// Minimal gzip decoder: skips the 10-byte header (no optional fields) and inflates the
    /// raw DEFLATE body.
    private static func gunzip(_ data: Data) -> Data? {
        guard data.count > 18, data[data.startIndex] == 0x1F, data[data.startIndex + 1] == 0x8B else { return nil }
        let body = data.subdata(in: (data.startIndex + 10)..<(data.endIndex - 8))
        return try? (body as NSData).decompressed(using: .zlib) as Data
    }
}
