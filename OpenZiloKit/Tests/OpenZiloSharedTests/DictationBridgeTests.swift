import UIKit
import XCTest
@testable import OpenZiloShared

final class DictationBridgeTests: XCTestCase {
    func testPrivateFieldsNeverPermitDictation() {
        XCTAssertFalse(permitsDictation(hasFocusedField: true, isSecureTextEntry: true, isPrivateContentType: false))
        XCTAssertFalse(permitsDictation(hasFocusedField: true, isSecureTextEntry: false, isPrivateContentType: true))
        XCTAssertFalse(permitsDictation(hasFocusedField: false, isSecureTextEntry: false, isPrivateContentType: false))
        XCTAssertTrue(permitsDictation(hasFocusedField: true, isSecureTextEntry: false, isPrivateContentType: false))
    }

    func testPasswordAndOneTimeCodeContentTypesArePrivate() {
        for type in [UITextContentType.password, .newPassword, .oneTimeCode, .creditCardNumber] {
            XCTAssertTrue(isPrivateTextContentType(type), type.rawValue)
        }
        for type in [UITextContentType.emailAddress, .name, .fullStreetAddress] {
            XCTAssertFalse(isPrivateTextContentType(type), type.rawValue)
        }
        XCTAssertFalse(isPrivateTextContentType(nil))
    }

    func testPresenceExpiresAndRequiresPermittedField() {
        let now = Date()
        XCTAssertTrue(KeyboardPresence(token: "a", permitted: true, heartbeat: now).isActive(at: now))
        XCTAssertFalse(KeyboardPresence(token: "a", permitted: false, heartbeat: now).isActive(at: now))
        XCTAssertFalse(KeyboardPresence(token: "a", permitted: true, heartbeat: now.addingTimeInterval(-5)).isActive(at: now))
        // A heartbeat from the future (clock change) is not trusted.
        XCTAssertFalse(KeyboardPresence(token: "a", permitted: true, heartbeat: now.addingTimeInterval(30)).isActive(at: now))
    }

    func testUpdatesRoundTripThroughJSON() throws {
        let update = DictationUpdate(
            token: "token", sequence: 3,
            state: DictationState(.listening, audioLevel: 0.5, preview: "你好", recording: true, seconds: 2),
            result: .init(id: "result", text: "你好。")
        )
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        let decoded = try JSONDecoder().decode(DictationUpdate.self, from: encoder.encode(update))
        XCTAssertEqual(update, decoded)
    }
}
