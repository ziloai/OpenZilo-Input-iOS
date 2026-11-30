import CryptoKit
import XCTest
@testable import OpenZiloCore

@MainActor
final class FirmwareCatalogTests: XCTestCase {
    private let releases = [
        FirmwareRelease(id: 1, version: "V2.001.0002.0002-prod-f333a6db", publishedAt: "2026-11-11", notes: "", downloadUrl: "", size: 100),
        FirmwareRelease(id: 2, version: "V2.001.0002.0001-prod-0e37d864", publishedAt: "2026-10-22", notes: "", downloadUrl: "", size: 100),
    ]

    private func settle(_ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<200 {
            if condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Condition not reached", file: file, line: line)
    }

    func testLoadingRefreshingAndSelectingNeverDownloadFirmware() async {
        var requested: [Int64] = []
        let releases = self.releases
        let catalog = FirmwareCatalog(
            fetchReleases: { releases },
            fetchFirmware: { release in
                requested.append(release.id)
                try await Task.sleep(nanoseconds: 60_000_000_000)
                return Data()
            }
        )
        catalog.load()
        await settle { catalog.state.selected == releases.first && !catalog.state.checking }
        catalog.select(releases[1])
        catalog.refresh()
        await settle { !catalog.state.checking }
        XCTAssertEqual(releases[1], catalog.state.selected)
        XCTAssertTrue(requested.isEmpty)

        catalog.download()
        catalog.download()
        await settle { requested.count == 1 }
        XCTAssertEqual([2], requested)
        XCTAssertTrue(catalog.state.downloading)

        catalog.select(releases[0])
        XCTAssertFalse(catalog.state.downloading)
        XCTAssertEqual([2], requested)
        catalog.download()
        await settle { requested.count == 2 }
        XCTAssertEqual([2, 1], requested)
    }

    func testDownloadFailureWaitsForExplicitRetry() async {
        var attempts = 0
        let release = releases[0]
        let catalog = FirmwareCatalog(
            fetchReleases: { return [release] },
            fetchFirmware: { _ in
                attempts += 1
                throw URLError(.notConnectedToInternet)
            }
        )
        catalog.load()
        await settle { catalog.state.selected != nil }
        XCTAssertEqual(0, attempts)
        catalog.download()
        await settle { catalog.state.failure == .download }
        XCTAssertFalse(catalog.state.downloading)
        catalog.load()
        XCTAssertEqual(1, attempts)
        catalog.retry()
        await settle { attempts == 2 }
    }

    func testVerifiedDownloadIsPrepared() async {
        let release = releases[0]
        let catalog = FirmwareCatalog(
            fetchReleases: { return [release] },
            fetchFirmware: { _ in Data([1, 2, 3]) },
            verify: { _, release in FirmwareMetadata(version: release.version, model: "Open Zilo", sourceVersions: []) }
        )
        catalog.load()
        await settle { catalog.state.selected != nil }
        catalog.download()
        await settle { catalog.state.prepared != nil }
        XCTAssertEqual(Data([1, 2, 3]), catalog.state.prepared?.bytes)
        XCTAssertFalse(catalog.state.downloading)
        XCTAssertFalse(catalog.state.verifying)
    }

    func testPinsTheOfficialProductionSigningKey() throws {
        let key = try P256.Signing.PublicKey(pemRepresentation: firmwarePublicKey)
        let fingerprint = SHA256.hash(data: key.derRepresentation).map { String(format: "%02x", $0) }.joined()
        XCTAssertEqual("40be2e249e62dd3b2d97bd09c037038a63327da1f84ae8a17369b82684936ec4", fingerprint)
    }
}
