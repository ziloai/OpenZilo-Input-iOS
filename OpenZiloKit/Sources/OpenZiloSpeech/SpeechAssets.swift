import CryptoKit
import Foundation

public struct SpeechAsset: Equatable, Sendable {
    public let name: String
    public let size: Int64
    public let sha256: String
    public let url: URL?

    public init(name: String, size: Int64, sha256: String, url: URL? = nil) {
        self.name = name
        self.size = size
        self.sha256 = sha256
        self.url = url
    }
}

private let senseVoiceBase = "https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/resolve/2365baeacb507f821a0c8120fcee3d484dba7a07"
private let streamingBase = "https://huggingface.co/csukuangfj/sherpa-onnx-streaming-zipformer-bilingual-zh-en-2023-02-20/resolve/98590b7ed6443e77b714204da2757d75e1a642f4"

public let senseVoiceLicenseURL = URL(string: "https://huggingface.co/csukuangfj/sherpa-onnx-sense-voice-zh-en-ja-ko-yue-2024-07-17/blob/2365baeacb507f821a0c8120fcee3d484dba7a07/LICENSE")!

/// The same pinned models as OpenZilo Input for Android.
public let speechAssets: [SpeechAsset] = [
    SpeechAsset(name: "model.int8.onnx", size: 239_233_841,
                sha256: "c71f0ce00bec95b07744e116345e33d8cbbe08cef896382cf907bf4b51a2cd51",
                url: URL(string: "\(senseVoiceBase)/model.int8.onnx")),
    SpeechAsset(name: "tokens.txt", size: 315_894,
                sha256: "f449eb28dc567533d7fa59be34e2abca8784f771850c78a47fb731a31429a1dc",
                url: URL(string: "\(senseVoiceBase)/tokens.txt")),
    SpeechAsset(name: "encoder-epoch-99-avg-1.int8.onnx", size: 181_895_032,
                sha256: "8fa764187a261844f859d7143ebaa563af5d10adfece4c18a8f414c88cba2a9b",
                url: URL(string: "\(streamingBase)/encoder-epoch-99-avg-1.int8.onnx")),
    SpeechAsset(name: "decoder-epoch-99-avg-1.int8.onnx", size: 13_091_040,
                sha256: "1a70c593d71e53f023f5f55b0b4cfff5055abb786ee3992e5f63dc2e273cc4fa",
                url: URL(string: "\(streamingBase)/decoder-epoch-99-avg-1.int8.onnx")),
    SpeechAsset(name: "joiner-epoch-99-avg-1.int8.onnx", size: 3_228_404,
                sha256: "1ed689c5ed19dbaa725d9d191bb4822b5f4855a39e1ffd28cbc1f340d25b2ee0",
                url: URL(string: "\(streamingBase)/joiner-epoch-99-avg-1.int8.onnx")),
    SpeechAsset(name: "streaming-tokens.txt", size: 56_317,
                sha256: "a8e0e4ec53810e433789b54a5c0134a7eaa2ffca595a6334d54c00da858841d3",
                url: URL(string: "\(streamingBase)/tokens.txt")),
]

enum ModelFile {
    static let senseVoice = "model.int8.onnx"
    static let senseVoiceTokens = "tokens.txt"
    static let streamingEncoder = "encoder-epoch-99-avg-1.int8.onnx"
    static let streamingDecoder = "decoder-epoch-99-avg-1.int8.onnx"
    static let streamingJoiner = "joiner-epoch-99-avg-1.int8.onnx"
    static let streamingTokens = "streaming-tokens.txt"
}

public enum SpeechModelError: LocalizedError, Equatable {
    case tooLarge, incomplete, checksumMismatch, notInstalled, engine(String)

    public var errorDescription: String? {
        switch self {
        case .tooLarge: return "Model file exceeds expected size"
        case .incomplete: return "Model file is incomplete"
        case .checksumMismatch: return "Model checksum mismatch"
        case .notInstalled: return "Local speech model is not installed"
        case .engine(let detail): return detail
        }
    }
}

/// Streams `source` through SHA-256, optionally copying it to `destination`, and checks the
/// pinned size and digest. Port of Input's `verifySpeechArtifact`.
public func verifySpeechArtifact(at source: URL, asset: SpeechAsset, copyTo destination: URL? = nil) throws {
    let input = try FileHandle(forReadingFrom: source)
    defer { try? input.close() }
    var output: FileHandle?
    if let destination {
        _ = FileManager.default.createFile(atPath: destination.path, contents: nil)
        output = try FileHandle(forWritingTo: destination)
    }
    defer { try? output?.close() }
    var hasher = SHA256()
    var size: Int64 = 0
    while true {
        let chunk = try autoreleasepool { try input.read(upToCount: 1 << 20) } ?? Data()
        if chunk.isEmpty { break }
        size += Int64(chunk.count)
        guard size <= asset.size else { throw SpeechModelError.tooLarge }
        hasher.update(data: chunk)
        try output?.write(contentsOf: chunk)
    }
    guard size == asset.size else { throw SpeechModelError.incomplete }
    let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
    guard digest == asset.sha256 else { throw SpeechModelError.checksumMismatch }
}

/// Inference threads: at most 4, and 2 under memory pressure, thermal pressure or Low Power
/// Mode. Port of Input's `speechThreads`.
public func speechThreads(cores: Int, memoryBytes: UInt64, lowPower: Bool, thermalSevere: Bool) -> Int {
    min(max(cores, 1), (lowPower || memoryBytes < 4 * 1024 * 1024 * 1024 || thermalSevere) ? 2 : 4)
}

private func performanceCoreCount() -> Int? {
    var count: Int32 = 0
    var size = MemoryLayout<Int32>.size
    guard sysctlbyname("hw.perflevel0.physicalcpu", &count, &size, nil, 0) == 0, count > 0 else { return nil }
    return Int(count)
}

public func currentSpeechThreads() -> Int {
    let info = ProcessInfo.processInfo
    return speechThreads(
        cores: performanceCoreCount() ?? info.activeProcessorCount,
        memoryBytes: info.physicalMemory,
        lowPower: info.isLowPowerModeEnabled,
        thermalSevere: info.thermalState == .serious || info.thermalState == .critical
    )
}
