import XCTest
@testable import OpenZiloShared

final class TranscriptPolishTests: XCTestCase {
    func testRemovesStandaloneFillersAndClosesTheSentence() {
        XCTAssertEqual("我觉得这个方案可以。", polishTranscript("嗯，我觉得这个方案可以"))
        XCTAssertEqual("我们明天再聊。", polishTranscript("呃，我们明天再聊。"))
        XCTAssertEqual("Hello world. This is fine.", polishTranscript("Um, hello world. this is fine"))
    }

    func testKeepsMeaningfulWordsThatOnlyLookLikeFillers() {
        XCTAssertEqual("嗯这个字在这里有意义。", polishTranscript("嗯这个字在这里有意义"))
        XCTAssertEqual("Email me the file.", polishTranscript("email me the file"))
    }

    func testNormalizesSpacesAndRepeatedPunctuation() {
        XCTAssertEqual("你好，世界！", polishTranscript("你好 ， 世界 ！"))
        XCTAssertEqual("好的，我马上处理。", polishTranscript("好的，，我马上处理。。。"))
        XCTAssertEqual("", polishTranscript("   "))
        XCTAssertEqual("", polishTranscript("嗯……"))
    }

    func testPreservesExistingTerminalPunctuation() {
        XCTAssertEqual("这样可以吗？", polishTranscript("这样可以吗？"))
        XCTAssertEqual("完成。", polishTranscript("完成。"))
    }
}
