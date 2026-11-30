import XCTest
@testable import OpenZiloCore

private func wireString(_ value: String) -> [UInt8] {
    let bytes = Array(value.utf8)
    return [UInt8(bytes.count >> 8), UInt8(bytes.count & 0xFF)] + bytes
}

private func u32s(_ values: [UInt32]) -> [UInt8] {
    values.flatMap { [UInt8($0 >> 24), UInt8(($0 >> 16) & 0xFF), UInt8(($0 >> 8) & 0xFF), UInt8($0 & 0xFF)] }
}

/// A system-information response in the ring's wire format (synthetic fixture).
private let systemInfoBody: Data = {
    var bytes: [UInt8] = [0, 0]
    bytes += wireString("V2.001.0002.0000-prod-bccb2ffc")
    bytes += u32s([0, 0, 0])
    bytes += [0, 100, 0]
    bytes += wireString("")
    bytes += wireString("cpu-fixture")
    bytes += wireString("Open Zilo")
    return Data(bytes)
}()

/// Answers protocol requests like a ring would, without Bluetooth.
private final class SimulatedRing: RingTransport, @unchecked Sendable {
    private let onBytes: (Data) -> Void
    private let onClosed: (Error) -> Void
    private let lock = NSLock()
    private var responder: (Packet) -> [Data]
    private var sentPackets: [Packet] = []
    private var wasClosed = false

    init(onBytes: @escaping (Data) -> Void, onClosed: @escaping (Error) -> Void, responder: @escaping (Packet) -> [Data]) {
        self.onBytes = onBytes
        self.onClosed = onClosed
        self.responder = responder
    }

    var sent: [Packet] { lock.withLock { sentPackets } }
    var closed: Bool { lock.withLock { wasClosed } }

    func respond(with responder: @escaping (Packet) -> [Data]) {
        lock.withLock { self.responder = responder }
    }

    func connect(connectTimeoutMs: UInt64?) async throws {}

    func send(_ frame: Data) async throws {
        try await sendPrepared { frame }
    }

    func sendPrepared(_ makeFrame: @escaping () throws -> Data) async throws {
        let packet = try decodePacket(data: try makeFrame())
        let replies: [Data] = lock.withLock {
            sentPackets.append(packet)
            return responder(packet)
        }
        let deliver = onBytes
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.005) { replies.forEach(deliver) }
    }

    func prioritizeFirmware() {}

    func close() {
        lock.withLock { wasClosed = true }
    }

    func drop(_ error: Error) {
        onClosed(error)
    }
}

private func answerSystemInfo(_ packet: Packet) -> [Data] {
    packet.command == 0x101 ? [try! encodePacket(command: 0x102, body: systemInfoBody)] : []
}

final class RingSessionTests: XCTestCase {
    private var ring: SimulatedRing!
    private let failures = Counter()

    private func makeSession(responder: @escaping (Packet) -> [Data]) throws -> RingSession {
        let failures = self.failures
        var created: SimulatedRing?
        let session = try RingSession(epoch: 1, emit: { _ in }, onFailure: { _, _ in failures.increment() }) { onBytes, onClosed in
            let simulated = SimulatedRing(onBytes: onBytes, onClosed: onClosed, responder: responder)
            created = simulated
            return simulated
        }
        ring = created
        _ = try XCTUnwrap(ring)
        return session
    }

    func testRequestIsMatchedWithItsResponse() async throws {
        let session = try makeSession(responder: answerSystemInfo)
        try await session.connect(connectTimeoutMs: nil)
        let info = try await session.info()
        XCTAssertEqual("Open Zilo", info.model)
        XCTAssertEqual("V2.001.0002.0000-prod-bccb2ffc", info.firmwareVersion)
        XCTAssertEqual(100, info.batteryPercent)
        XCTAssertEqual("cpu:cpu-fixture", ringIdentity(info, address: "unused"))
        XCTAssertEqual([0x101], ring.sent.map(\.command))
        XCTAssertEqual(0, failures.value)
        session.close()
        XCTAssertTrue(ring.closed)
    }

    /// libopenzilo cannot know whether a cancelled request reached the ring, so after a
    /// timeout it refuses further requests until the app reconnects (same as on Android).
    func testUnansweredRequestTimesOutAndRequiresReconnect() async throws {
        let session = try makeSession { _ in [] }
        do {
            _ = try await session.request(.systemInfo, timeoutMs: 50)
            XCTFail("Expected a timeout")
        } catch {
            XCTAssertTrue(error is TimeoutError, "\(error)")
        }
        XCTAssertFalse(session.isEnded)
        XCTAssertEqual(0, failures.value)
        ring.respond(with: answerSystemInfo)
        do {
            _ = try await session.info()
            XCTFail("Expected the engine to require a reconnect")
        } catch {
            XCTAssertEqual(error as? CoreError, .OutcomeUnknown)
        }
    }

    func testLinkLossFailsPendingRequestsAndReportsOnce() async throws {
        let session = try makeSession { _ in [] }
        let pending = Task { try await session.request(.systemInfo, timeoutMs: 5_000) }
        try await Task.sleep(nanoseconds: 50_000_000)
        ring.drop(RingError.message("Bluetooth connection ended"))
        ring.drop(RingError.message("Bluetooth connection ended"))
        do {
            _ = try await pending.value
            XCTFail("Expected the request to fail")
        } catch {
            XCTAssertFalse(error is TimeoutError)
        }
        try await Task.sleep(nanoseconds: 20_000_000)
        XCTAssertTrue(session.isEnded)
        XCTAssertTrue(ring.closed)
        XCTAssertEqual(1, failures.value)
        do {
            _ = try await session.info()
            XCTFail("Expected a closed session to reject requests")
        } catch {
            XCTAssertEqual(error as? RingError, .disconnected)
        }
    }

    func testInvalidTimeoutIsRejected() async throws {
        let session = try makeSession(responder: answerSystemInfo)
        do {
            _ = try await session.request(.systemInfo, timeoutMs: 0)
            XCTFail("Expected an invalid timeout error")
        } catch {
            XCTAssertEqual(error as? RingError, .message("Invalid request timeout"))
        }
    }
}
