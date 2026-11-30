import CryptoKit
import XCTest
@testable import OpenZiloSpeech

final class SpeechArtifactTests: XCTestCase {
    private let bytes = Data("model fixture".utf8)
    private var folder: URL!

    override func setUpWithError() throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: folder)
    }

    private func asset(size: Int64? = nil) -> SpeechAsset {
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        return SpeechAsset(name: "fixture.onnx", size: size ?? Int64(bytes.count), sha256: hash)
    }

    private func file(_ data: Data) throws -> URL {
        let url = folder.appendingPathComponent(UUID().uuidString)
        try data.write(to: url)
        return url
    }

    func testDownloadedModelMustMatchBothPinnedSizeAndDigest() throws {
        let output = folder.appendingPathComponent("model.pending")
        try verifySpeechArtifact(at: file(bytes), asset: asset(), copyTo: output)
        XCTAssertEqual(bytes, try Data(contentsOf: output))
        XCTAssertThrowsError(try verifySpeechArtifact(at: file(bytes.dropLast()), asset: asset())) {
            XCTAssertEqual($0 as? SpeechModelError, .incomplete)
        }
        XCTAssertThrowsError(try verifySpeechArtifact(at: file(bytes + [0]), asset: asset())) {
            XCTAssertEqual($0 as? SpeechModelError, .tooLarge)
        }
        var changed = bytes
        changed[changed.startIndex] ^= 1
        XCTAssertThrowsError(try verifySpeechArtifact(at: file(changed), asset: asset())) {
            XCTAssertEqual($0 as? SpeechModelError, .checksumMismatch)
        }
    }

    func testInferenceBoundsThreadsAndReducesLoadForHeatAndMemory() {
        let gb: UInt64 = 1024 * 1024 * 1024
        XCTAssertEqual(4, speechThreads(cores: 8, memoryBytes: 16 * gb, lowPower: false, thermalSevere: false))
        XCTAssertEqual(2, speechThreads(cores: 8, memoryBytes: 16 * gb, lowPower: false, thermalSevere: true))
        XCTAssertEqual(2, speechThreads(cores: 8, memoryBytes: 3 * gb, lowPower: false, thermalSevere: false))
        XCTAssertEqual(2, speechThreads(cores: 8, memoryBytes: 16 * gb, lowPower: true, thermalSevere: false))
        XCTAssertEqual(1, speechThreads(cores: 1, memoryBytes: 16 * gb, lowPower: false, thermalSevere: false))
    }

    func testPinnedAssetsMatchAndroidInput() {
        XCTAssertEqual(6, speechAssets.count)
        XCTAssertEqual(437_820_528, speechAssets.reduce(0) { $0 + $1.size })
        XCTAssertTrue(speechAssets.allSatisfy { $0.url?.scheme == "https" && $0.sha256.count == 64 })
    }
}
