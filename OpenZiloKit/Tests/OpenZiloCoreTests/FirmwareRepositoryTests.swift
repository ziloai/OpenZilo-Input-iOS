import XCTest
@testable import OpenZiloCore

final class FirmwareRepositoryTests: XCTestCase {
    private let tag = "firmware-V1.2.3.4-prod-aBcD1234"
    private let base = "https://github.com/ziloai/OpenZilo-Hardware/releases/download"

    private func asset(tag: String? = nil, size: Any = 123) -> [String: Any] {
        ["name": "openzilo.ota.zip", "size": size, "browser_download_url": "\(base)/\(tag ?? self.tag)/openzilo.ota.zip"]
    }

    private func release(_ tag: String? = nil, id: Any = 42, publishedAt: String = "2026-11-16T12:00:00Z") -> [String: Any] {
        let tag = tag ?? self.tag
        return [
            "id": id, "tag_name": tag, "draft": false, "prerelease": false,
            "published_at": publishedAt, "body": "# Changes\n- Fixed audio",
            "assets": [asset(tag: tag)],
        ]
    }

    private func with(_ item: [String: Any], _ key: String, _ value: Any?) -> [String: Any] {
        var copy = item
        copy[key] = value
        return copy
    }

    private func parse(_ releases: [String: Any]...) throws -> [FirmwareRelease] {
        let data = try JSONSerialization.data(withJSONObject: releases)
        return try FirmwareRepository.parseReleases(String(decoding: data, as: UTF8.self))
    }

    func testAcceptsOnlyOfficialProductionOtaAndPreservesMetadata() throws {
        let result = try XCTUnwrap(try parse(release()).first)
        XCTAssertEqual(42, result.id)
        XCTAssertEqual("V1.2.3.4-prod-aBcD1234", result.version)
        XCTAssertEqual("2026-11-16T12:00:00Z", result.publishedAt)
        XCTAssertEqual("# Changes\n- Fixed audio", result.notes)
        XCTAssertEqual("\(base)/\(tag)/openzilo.ota.zip", result.downloadUrl)
        XCTAssertEqual(123, result.size)
    }

    func testRejectsDraftPrereleaseAndNonBooleanFlags() throws {
        XCTAssertTrue(try parse(
            with(release(), "draft", true), with(release(), "prerelease", true),
            with(release(), "draft", "false"), with(release(), "prerelease", nil),
            with(release(), "draft", 0)
        ).isEmpty)
    }

    func testRejectsSdkSourceAndTestTags() throws {
        for invalid in [
            "v1.2.3", "sdk-V1.2.3.4-prod-abcd1234", "firmware-V1.2.3.4-test-abcd1234",
            "firmware-V1.2.3-prod-abcd1234", "firmware-V1.2.3.4-prod-abcd123",
            "firmware-V1.2.3.4-prod-abcd123g", "firmware-V1.2.3.4-prod-abcd1234-beta",
            "firmware-V1.2.3.4-prod-abcd1234\n",
        ] {
            XCTAssertTrue(try parse(release(invalid)).isEmpty, invalid)
        }
        for name in ["sdk.zip", "source.zip", "firmware.bin", "firmware.OTA.ZIP"] {
            XCTAssertTrue(try parse(with(release(), "assets", [with(asset(), "name", name)])).isEmpty)
        }
    }

    func testRequiresExactlyOneOtaEvenWhenAnotherCandidateIsInvalid() throws {
        XCTAssertTrue(try parse(with(release(), "assets", [])).isEmpty)
        XCTAssertTrue(try parse(with(release(), "assets", [asset(), asset()])).isEmpty)
        XCTAssertTrue(try parse(with(release(), "assets", [asset(), asset(size: 0)])).isEmpty)
        let unrelated: [String: Any] = ["name": "sdk.zip", "size": 10]
        XCTAssertEqual(1, try parse(with(release(), "assets", [unrelated, asset()])).count)
    }

    func testEnforcesAssetSizeBoundariesAndIntegerTypes() throws {
        for size in [-1, 0, 614_401, Int(Int32.max)] {
            XCTAssertTrue(try parse(with(release(), "assets", [asset(size: size)])).isEmpty)
        }
        for size in [1, 614_400] {
            XCTAssertEqual(size, try parse(with(release(), "assets", [asset(size: size)])).first?.size)
        }
        for size: Any in ["123", 1.5, 4_294_967_297 as Int64, NSNull(), true] {
            XCTAssertTrue(try parse(with(release(), "assets", [asset(size: size)])).isEmpty, "\(size)")
        }
    }

    func testValidatesStrictOfficialAssetUrls() throws {
        let good = "\(base)/\(tag)/openzilo.ota.zip"
        XCTAssertTrue(FirmwareRepository.validateDownloadUrl(good, tag: tag))
        let bad = [
            good.replacingOccurrences(of: "https:", with: "http:"),
            good.replacingOccurrences(of: "github.com", with: "github.com.evil.example"),
            good.replacingOccurrences(of: "github.com", with: "evil.example@github.com"),
            good.replacingOccurrences(of: "github.com", with: "user:password@github.com"),
            good.replacingOccurrences(of: "github.com", with: "github.com:443"),
            good.replacingOccurrences(of: "github.com", with: "github.com:"),
            good.replacingOccurrences(of: "github.com", with: "github.com."),
            good.replacingOccurrences(of: "github.com", with: "release-assets.githubusercontent.com"),
            good.replacingOccurrences(of: "OpenZilo-Hardware", with: "OpenZilo-SDK"),
            good.replacingOccurrences(of: "/ziloai/", with: "/someone/"),
            good.replacingOccurrences(of: tag, with: "firmware-V1.2.3.5-prod-abcd1234"),
            "\(good)?download=1", "\(good)#fragment", "\(good)?", "\(good)#",
            "\(base)/\(tag)/../openzilo.ota.zip", "\(base)/\(tag)/%2e%2e/openzilo.ota.zip",
            "\(base)/\(tag)/subdir/openzilo.ota.zip", "\(base)/\(tag)/openzilo%2f.ota.zip",
            "\(base)/\(tag)/openzilo\\evil.ota.zip", "\(base)/\(tag)/source.zip",
            " https://github.com/ziloai/OpenZilo-Hardware/releases/download/\(tag)/file.ota.zip",
        ]
        for url in bad {
            XCTAssertFalse(FirmwareRepository.validateDownloadUrl(url, tag: tag), url)
            XCTAssertTrue(try parse(with(release(), "assets", [with(asset(), "browser_download_url", url)])).isEmpty, url)
        }
        XCTAssertFalse(FirmwareRepository.validateDownloadUrl(good, tag: "../invalid"))
    }

    func testRedirectsStayOnOfficialHosts() throws {
        let good = try XCTUnwrap(URL(string: "\(base)/\(tag)/openzilo.ota.zip"))
        XCTAssertTrue(FirmwareRepository.validRedirect(good, tag: tag))
        XCTAssertTrue(FirmwareRepository.validRedirect(try XCTUnwrap(URL(string: "https://release-assets.githubusercontent.com/x?sig=1")), tag: tag))
        XCTAssertTrue(FirmwareRepository.validRedirect(try XCTUnwrap(URL(string: "https://objects.githubusercontent.com/x?sig=1")), tag: tag))
        for url in [
            "http://release-assets.githubusercontent.com/x", "https://evil.example/x",
            "https://release-assets.githubusercontent.com:8443/x", "https://user@objects.githubusercontent.com/x",
            "https://objects.githubusercontent.com/x#fragment",
        ] {
            XCTAssertFalse(FirmwareRepository.validRedirect(try XCTUnwrap(URL(string: url)), tag: tag), url)
        }
    }

    func testSortsFourNumericComponentsThenPublicationDateDescending() throws {
        let versions = ["1.2.3.9", "1.2.10.0", "1.10.0.0", "2.0.0.0", "1.2.3.10"]
        var releases = versions.enumerated().map { index, version in
            release("firmware-V\(version)-prod-abcd1234", id: index + 1)
        }
        releases.append(release("firmware-V1.2.3.10-prod-eeeeeeee", id: 99, publishedAt: "2026-11-17T00:00:00Z"))
        let data = try JSONSerialization.data(withJSONObject: releases)
        let parsed = try FirmwareRepository.parseReleases(String(decoding: data, as: UTF8.self))
        XCTAssertEqual([4, 3, 2, 99, 5, 1], parsed.map(\.id))
    }

    func testNumericVersionComparisonCannotOverflow() throws {
        XCTAssertEqual(2, try parse(
            release("firmware-V9.0.0.0-prod-abcd1234", id: 1),
            release("firmware-V9223372036854775807.0.0.0-prod-abcd1234", id: 2)
        ).first?.id)
        for invalid in [
            "firmware-V9223372036854775808.0.0.0-prod-abcd1234",
            "firmware-V\(String(repeating: "0", count: 64)).0.0.0-prod-abcd1234",
        ] {
            XCTAssertTrue(try parse(release(invalid)).isEmpty)
            XCTAssertFalse(FirmwareRepository.validateDownloadUrl("\(base)/\(invalid)/a.ota.zip", tag: invalid))
        }
    }

    func testAcceptsOfficialZeroPaddedVersionWithoutNormalizingIt() throws {
        let official = "firmware-V2.001.0002.0002-prod-f333a6db"
        XCTAssertEqual("V2.001.0002.0002-prod-f333a6db", try parse(release(official)).first?.version)
        XCTAssertEqual([2, 1], try parse(
            release(official, id: 1, publishedAt: "2026-11-15T00:00:00Z"),
            release("firmware-V2.1.2.2-prod-abcd1234", id: 2)
        ).map(\.id))
    }

    func testExtractsBothLanguagesWithoutDroppingUpdateItems() throws {
        let body = """
        # Changes
        - Fix audio
        * Improve battery
        1. Keep connection
        ---
        ## 更新
        - 修复音频
        + 改善续航
        1) 保持连接
        """
        let firmware = try XCTUnwrap(try parse(with(release(), "body", body)).first)
        XCTAssertEqual("Changes\nFix audio\nImprove battery\nKeep connection", firmware.releaseNotes(chinese: false))
        XCTAssertEqual("更新\n修复音频\n改善续航\n保持连接", firmware.releaseNotes(chinese: true))
    }

    func testMissingTranslationFallsBackToOriginalNotes() throws {
        for body in ["# Changes\n- Fix audio", "# Changes\n- Fix audio\n---\n"] {
            let firmware = try XCTUnwrap(try parse(with(release(), "body", body)).first)
            XCTAssertEqual("Changes\nFix audio", firmware.releaseNotes(chinese: true))
            XCTAssertEqual("Changes\nFix audio", firmware.releaseNotes(chinese: false))
        }
        let chineseOnly = try XCTUnwrap(try parse(with(release(), "body", "\n---\n## 更新\n- 修复音频")).first)
        XCTAssertEqual("更新\n修复音频", chineseOnly.releaseNotes(chinese: false))
        XCTAssertEqual("更新\n修复音频", chineseOnly.releaseNotes(chinese: true))
        XCTAssertEqual("", try parse(with(release(), "body", NSNull())).first?.releaseNotes(chinese: true))
    }

    func testHandlesCrLfAndKeepsContinuationLines() throws {
        let body = "# English\r\n- First\r\n  continued\r\n---\r\n# 中文\r\n- 第一项"
        let firmware = try XCTUnwrap(try parse(with(release(), "body", body)).first)
        XCTAssertEqual("English\nFirst\ncontinued", firmware.releaseNotes(chinese: false))
        XCTAssertEqual("中文\n第一项", firmware.releaseNotes(chinese: true))
    }

    func testIgnoresIncompleteRecordsAndRejectsOversizedJson() throws {
        XCTAssertEqual([], try FirmwareRepository.parseReleases("[null,17,{}]"))
        XCTAssertTrue(try parse(with(release(), "id", nil), with(release(), "id", "42"), with(release(), "published_at", nil)).isEmpty)
        XCTAssertThrowsError(try FirmwareRepository.parseReleases(String(repeating: " ", count: 2 * 1024 * 1024 + 1)))
    }
}

final class FirmwareVersionTests: XCTestCase {
    func testDetectsNewerVersionsNumerically() {
        XCTAssertTrue(firmwareVersionIsNewer("V2.001.0002.0010-prod-f333a6db", than: "V2.001.0002.0009"))
        XCTAssertTrue(firmwareVersionIsNewer("V2.001.0002.0002-prod-f333a6db", than: "V2.001.0002.0001-prod-0e37d864"))
        XCTAssertFalse(firmwareVersionIsNewer("V2.001.0002.0001-prod-0e37d864", than: "V2.001.0002.0002-prod-f333a6db"))
        XCTAssertFalse(firmwareVersionIsNewer("V2.001.0002.0002-prod-f333a6db", than: "V2.001.0002.0002-prod-f333a6db"))
    }

    func testDoesNotGuessVersionOrderForUnknownVersionsOrRevisionHashes() {
        XCTAssertFalse(firmwareVersionIsNewer("V2.001.0002.0002-prod-f333a6db", than: "unknown"))
        XCTAssertFalse(firmwareVersionIsNewer("V2.001.0002.0002-prod-f333a6db", than: "V2.001.0002.0002-prod-eeeeeeee"))
        XCTAssertFalse(firmwareVersionIsNewer("V9223372036854775808.0.0.0", than: "V1.0.0.0"))
        XCTAssertFalse(firmwareVersionIsNewer("latest", than: "V1.0.0.0"))
    }
}
