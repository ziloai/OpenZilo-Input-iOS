import Foundation
import OpenZiloCore
import OpenZiloSpeech
import os

private let captureLog = Logger(subsystem: "com.openzilo.connect", category: "LiveCapture")

public struct CapturedAudio: Sendable {
    /// Mono PCM16LE at `LiveCapture.sampleRate`.
    public let pcm: Data
    public let streamingText: String
}

/// Reads the little-endian 16-bit sample starting at byte `offset`.
private func sample(_ raw: UnsafeRawBufferPointer, at offset: Int) -> Int16 {
    let low = UInt16(raw[offset])
    let high = UInt16(raw[offset + 1])
    return Int16(bitPattern: low | (high << 8))
}

/// RMS level of PCM16LE audio scaled to 0...1 for the waveform. Port of Input's `pcmAudioLevel`.
public func pcmAudioLevel(_ pcm: Data) -> Float {
    let count = pcm.count / 2
    guard count > 0 else { return 0 }
    var energy = 0.0
    pcm.withUnsafeBytes { raw in
        for index in 0..<count {
            let value = Double(sample(raw, at: index * 2)) / 32768
            energy += value * value
        }
    }
    return Float(min(max((energy / Double(count)).squareRoot() * 5, 0), 1))
}

/// Averages interleaved stereo PCM16LE into mono.
public func downmixStereo(_ pcm: Data) -> Data {
    let frames = pcm.count / 4
    var output = [UInt8](repeating: 0, count: frames * 2)
    pcm.withUnsafeBytes { raw in
        for frame in 0..<frames {
            let left = Int32(sample(raw, at: frame * 4))
            let right = Int32(sample(raw, at: frame * 4 + 2))
            let value = UInt16(bitPattern: Int16((left + right) / 2))
            output[frame * 2] = UInt8(value & 0xFF)
            output[frame * 2 + 1] = UInt8(value >> 8)
        }
    }
    return Data(output)
}

/// One live ring recording: validates frame order, decodes Opus with libopenzilo, streams
/// audio to the live recognizer for preview and keeps the whole recording for the final pass.
/// Port of Input's `LiveSession`.
///
/// Unlike Android, short gaps are tolerated. iPhones share one 2.4 GHz radio between Wi-Fi and
/// Bluetooth, and the ring drops live frames it cannot send within a fraction of a second.
/// Missing frames (identified by sequence number and byte offset) are replaced with silence,
/// up to `maxMissingFrames` per recording; anything else that breaks the stream still fails it.
public final class LiveCapture: @unchecked Sendable {
    public static let sampleRate = 16_000
    /// The ring sends one 20 ms Opus frame per packet.
    public static let frameBytes = sampleRate / 50 * 2
    /// At most one second of audio may be missing from a recording.
    public static let maxMissingFrames = 50
    private static let maxPackets = 3_000
    private static let previewChunkBytes = sampleRate * 12 / 100 * 2

    public enum FrameOutcome: Equatable {
        case accepted
        /// The frame was accepted after `missing` frames that never arrived.
        case gap(missing: Int)
        /// A duplicate or late frame that was already accounted for.
        case ignored
    }

    private enum Input {
        case packet(Data)
        case silence(frames: Int)
    }

    public let sessionId: UInt32
    public let channels: Int
    public let token: String
    private let speech: any SpeechEngine
    private let frames: AsyncStream<Input>
    private let continuation: AsyncStream<Input>.Continuation
    private let result = Promise<CapturedAudio>()
    private var worker: Task<Void, Never>?
    // Touched only by the main actor (DictationService).
    /// The next expected sequence number, i.e. the frames received plus those missing.
    public private(set) var count = 0
    /// Frames that never arrived, including those reported by END.
    public private(set) var missingFrames = 0
    /// Byte offset the next frame must start at.
    private var position: UInt64 = 0
    /// Opus bytes actually received.
    private var receivedBytes: UInt64 = 0

    public init(sessionId: UInt32, channels: Int, token: String, speech: any SpeechEngine) {
        self.sessionId = sessionId
        self.channels = channels
        self.token = token
        self.speech = speech
        let stream = AsyncStream<Input>.makeStream(bufferingPolicy: .unbounded)
        frames = stream.stream
        continuation = stream.continuation
    }

    public func start(onPreview: @escaping @MainActor (String) -> Void, onLevel: @escaping @MainActor (Float) -> Void) {
        worker = Task.detached(priority: .userInitiated) { [self] in
            do {
                result.succeed(try await capture(onPreview: onPreview, onLevel: onLevel))
            } catch {
                result.fail(error)
            }
        }
    }

    @discardableResult
    public func add(_ frame: LiveData) throws -> FrameOutcome {
        guard frame.sessionId == sessionId, (1...100).contains(frame.data.count) else {
            throw RingError.message("Unexpected live audio frame: session \(frame.sessionId)/\(sessionId), \(frame.data.count) bytes")
        }
        let sequence = Int(frame.sequence)
        if sequence < count { return .ignored }
        let offset = UInt64(frame.byteOffset)
        let missing = sequence - count
        guard sequence < Self.maxPackets else {
            throw RingError.message("Live audio exceeds \(Self.maxPackets) frames")
        }
        guard missing > 0 ? offset >= position : offset == position else {
            throw RingError.message("Live audio offset \(offset) does not follow \(position) at sequence \(sequence)")
        }
        if missing > 0 {
            guard missingFrames + missing <= Self.maxMissingFrames else {
                throw RingError.message("Live audio is missing too much: \(missingFrames + missing) frames, " +
                                        "sequence \(sequence) (expected \(count))")
            }
            missingFrames += missing
            continuation.yield(.silence(frames: missing))
        }
        continuation.yield(.packet(frame.data))
        count = sequence + 1
        position = offset + UInt64(frame.data.count)
        receivedBytes += UInt64(frame.data.count)
        return missing > 0 ? .gap(missing: missing) : .accepted
    }

    /// Validates END. Frames the ring produced after the last one received, or dropped before
    /// sending, count towards `maxMissingFrames`. Returns the frames missing at the end.
    @discardableResult
    public func checkEnd(_ end: LiveEnd) throws -> Int {
        guard end.sessionId == sessionId else {
            throw RingError.message("Live audio END belongs to session \(end.sessionId), not \(sessionId)")
        }
        guard end.errorCode == 0 else {
            throw RingError.message("The ring ended live audio with error \(end.errorCode)")
        }
        let produced = UInt64(end.producedBytes)
        guard produced >= position else {
            throw RingError.message("Live audio END reports \(produced) bytes, but \(position) were received")
        }
        let received = count - missingFrames
        let averageFrame = max(receivedBytes / UInt64(max(received, 1)), 1)
        let trailing = Int((produced - position + averageFrame - 1) / averageFrame)
        let total = missingFrames + trailing + Int(end.droppedFrames)
        guard total <= Self.maxMissingFrames else {
            throw RingError.message("Live audio is missing too much: \(total) frames " +
                                    "(\(trailing) at the end, \(end.droppedFrames) dropped by the ring)")
        }
        missingFrames = total
        return trailing + Int(end.droppedFrames)
    }

    public func finish() async throws -> CapturedAudio {
        continuation.finish()
        return try await result.value()
    }

    public func abort() {
        continuation.finish()
        worker?.cancel()
        result.fail(CancellationError())
    }

    private func capture(onPreview: @escaping @MainActor (String) -> Void,
                         onLevel: @escaping @MainActor (Float) -> Void) async throws -> CapturedAudio {
        let decoder = try RingOpusDecoder(channels: UInt16(channels))
        var streamingReady = false
        do {
            try await speech.beginStreaming()
            streamingReady = true
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            captureLog.warning("Live transcription is unavailable: \(error.localizedDescription, privacy: .public)")
        }
        var pcm = Data()
        var pending = Data()
        var lastPreview = ""
        var lastLevelAt: UInt64 = 0
        do {
            for await input in frames {
                try Task.checkCancellation()
                var chunk: Data
                switch input {
                case .packet(let packet):
                    chunk = try decoder.decodePacket(packet: packet)
                    if channels == 2 { chunk = downmixStereo(chunk) }
                case .silence(let count):
                    chunk = Data(count: count * Self.frameBytes)
                }
                if chunk.isEmpty { continue }
                pcm.append(chunk)
                guard pcm.count <= Self.sampleRate * 2 * 60 else { throw RingError.message("Decoded audio exceeds the recording limit") }
                let now = monotonicMilliseconds()
                if now &- lastLevelAt >= 50 {
                    await onLevel(pcmAudioLevel(chunk))
                    lastLevelAt = now
                }
                guard streamingReady else { continue }
                pending.append(chunk)
                guard pending.count >= Self.previewChunkBytes else { continue }
                let audio = pending
                pending = Data()
                do {
                    let text = try await speech.acceptStreaming(audio, sampleRate: Self.sampleRate)
                    if text != lastPreview {
                        lastPreview = text
                        await onPreview(text)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    captureLog.warning("Live transcription failed: \(error.localizedDescription, privacy: .public)")
                    streamingReady = false
                }
            }
            try Task.checkCancellation()
            var streamingText = ""
            if streamingReady {
                do {
                    if !pending.isEmpty { _ = try await speech.acceptStreaming(pending, sampleRate: Self.sampleRate) }
                    streamingText = try await speech.finishStreaming()
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    captureLog.warning("Final live transcription failed: \(error.localizedDescription, privacy: .public)")
                }
            }
            guard !pcm.isEmpty else { throw RingError.message("Opus recording contains no decoded audio") }
            await speech.cancelStreaming()
            return CapturedAudio(pcm: pcm, streamingText: streamingText)
        } catch {
            await speech.cancelStreaming()
            throw error
        }
    }
}
