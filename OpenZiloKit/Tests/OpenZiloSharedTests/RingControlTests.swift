import Foundation
import XCTest
@testable import OpenZiloShared

final class RingControlTests: XCTestCase {
    func testDeletesBackToBoundary() {
        XCTAssertEqual(charactersToBoundary(before: "Hello world"), 5)
        XCTAssertEqual(charactersToBoundary(before: "Hello "), 1)
        XCTAssertEqual(charactersToBoundary(before: "今天天气不错，我们出去走走"), 6)
        XCTAssertEqual(charactersToBoundary(before: "今天天气不错，"), 1)
        XCTAssertEqual(charactersToBoundary(before: "单词"), 2)
        XCTAssertEqual(charactersToBoundary(before: ""), 0)
    }

    func testUpdatesExpire() {
        let now = Date()
        let update = RingControlUpdate(token: "t", phase: .recognized, action: .enter, createdAt: now)
        XCTAssertTrue(update.isFresh(at: now.addingTimeInterval(1)))
        XCTAssertFalse(update.isFresh(at: now.addingTimeInterval(10)))
        XCTAssertFalse(update.isFresh(at: now.addingTimeInterval(-5)))
    }

    func testRoundTripsThroughJSON() throws {
        let update = RingControlUpdate(token: "t", phase: .recognized, label: "左挥", action: .snippet, text: "好的")
        let decoded = try JSONDecoder().decode(RingControlUpdate.self, from: JSONEncoder().encode(update))
        XCTAssertEqual(decoded, update)
    }
}
