import XCTest
@testable import OpenZiloCore

final class GattWriteTests: XCTestCase {
    func testUsesNegotiatedAttPayloadWithinRingLimit() {
        XCTAssertEqual(20, gattPayloadSize(mtu: 23))
        XCTAssertEqual(244, gattPayloadSize(mtu: 247))
        XCTAssertEqual(495, gattPayloadSize(mtu: 498))
        XCTAssertEqual(495, gattPayloadSize(mtu: 517))
        XCTAssertEqual(495, gattPayloadSize(mtu: Int.max))
        XCTAssertEqual(20, gattPayloadSize(mtu: 0))
        XCTAssertEqual(20, gattPayloadSize(mtu: Int.min))
    }

    func testChunksWithoutLosingOrReorderingFrameBytes() {
        for mtu in [23, 247, 498, 517] {
            let payload = gattPayloadSize(mtu: mtu)
            for size in [0, 1, 19, 20, 21, 244, 245, 495, 496, 4112, 494_880] {
                let frame = Data((0..<size).map { UInt8($0 % 251) })
                let chunks = gattChunks(frame, payloadSize: payload)
                XCTAssertTrue(chunks.allSatisfy { (1...payload).contains($0.count) })
                XCTAssertEqual((size + payload - 1) / payload, chunks.count)
                XCTAssertEqual(frame, chunks.reduce(Data(), +))
            }
        }
    }

    func testChunksSlicedData() {
        let backing = Data((0..<100).map { UInt8($0) })
        let slice = backing[10..<51]
        XCTAssertEqual([20, 20, 1], gattChunks(slice, payloadSize: 20).map(\.count))
        XCTAssertEqual(Data(slice), gattChunks(slice, payloadSize: 20).reduce(Data(), +))
    }

    func testKeepsTwentyByteFallbackUntilMtuIsNegotiated() {
        let frame = Data((0..<41).map { UInt8($0) })
        XCTAssertEqual([20, 20, 1], gattChunks(frame, payloadSize: gattPayloadSize(mtu: 23)).map(\.count))
        XCTAssertEqual([41], gattChunks(frame, payloadSize: gattPayloadSize(mtu: 498)).map(\.count))
    }

    func testReducesWritesForAFirmwareWindowWithoutChangingPayload() {
        let frame = Data((0..<4112).map { UInt8($0 % 256) })
        XCTAssertEqual(206, gattChunks(frame, payloadSize: gattPayloadSize(mtu: 23)).count)
        XCTAssertEqual(9, gattChunks(frame, payloadSize: gattPayloadSize(mtu: 498)).count)
    }
}

final class FirmwareProgressTests: XCTestCase {
    func testProgressIsBoundedAndDoesNotOverflow() throws {
        XCTAssertEqual(0, try transferPercent(sent: 0, total: 100))
        XCTAssertEqual(33, try transferPercent(sent: 1, total: 3))
        XCTAssertEqual(100, try transferPercent(sent: .max, total: .max))
        XCTAssertEqual(99, try transferPercent(sent: .max - 1, total: .max))
    }

    func testInvalidProgressNeverPretendsToComplete() {
        XCTAssertThrowsError(try transferPercent(sent: 1, total: 0))
        XCTAssertThrowsError(try transferPercent(sent: 2, total: 1))
    }
}

final class ConcurrencyTests: XCTestCase {
    func testPromiseDeliversToEveryWaiterOnce() async throws {
        let promise = Promise<Int>()
        async let first = promise.value()
        async let second = promise.value()
        try await Task.sleep(nanoseconds: 10_000_000)
        XCTAssertTrue(promise.succeed(7))
        XCTAssertFalse(promise.succeed(8))
        let values = try await [first, second]
        XCTAssertEqual([7, 7], values)
    }

    func testTimeoutCancelsTheOperation() async {
        let promise = Promise<Void>()
        do {
            try await withTimeout(milliseconds: 20) { try await promise.value() }
            XCTFail("Expected a timeout")
        } catch {
            XCTAssertTrue(error is TimeoutError)
        }
    }

    func testTimeoutReturnsTheResult() async throws {
        let value = try await withTimeout(milliseconds: 1_000) { 42 }
        XCTAssertEqual(42, value)
    }

    func testQueueIsBoundedAndClosable() async throws {
        let queue = AsyncQueue<Int>(capacity: 2)
        XCTAssertTrue(queue.send(1))
        XCTAssertTrue(queue.send(2))
        XCTAssertFalse(queue.send(3))
        let first = try await queue.receive()
        let second = try await queue.receive()
        XCTAssertEqual([1, 2], [first, second])
        queue.close(RingError.disconnected)
        XCTAssertFalse(queue.send(4))
        do {
            _ = try await queue.receive()
            XCTFail("Expected the queue to be closed")
        } catch {
            XCTAssertEqual(error as? RingError, .disconnected)
        }
    }

    func testLockSerializesCriticalSections() async {
        let lock = AsyncLock()
        let counter = Counter()
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<50 {
                group.addTask {
                    await lock.lock()
                    let before = counter.value
                    await Task.yield()
                    XCTAssertEqual(before, counter.value)
                    counter.increment()
                    lock.unlock()
                }
            }
        }
        XCTAssertEqual(50, counter.value)
    }
}
