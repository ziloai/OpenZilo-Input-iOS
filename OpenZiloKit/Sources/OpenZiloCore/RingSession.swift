import CoreBluetooth
import Foundation
import LibOpenZilo
import os

private let sessionLog = Logger(subsystem: "com.openzilo.connect", category: "Ring")

private enum SessionInput {
    case bytes(Data)
    case closed(Error)
}

/// One connection's protocol session: feeds GATT notifications into libopenzilo's
/// `DeviceEngine`, matches responses to requests and publishes ring events.
/// Port of Connect's `RingSession`.
final class RingSession: @unchecked Sendable {
    let epoch: Int64
    let otaPackets = AsyncQueue<Packet>(capacity: 32)

    private let engine: DeviceEngine
    private let generation: UInt64
    private let emit: @Sendable (RingEvent) -> Void
    private let onFailure: @Sendable (RingSession, Error) -> Void
    private let lock = NSLock()
    private let dispatchLock = NSLock()
    private var ended = false
    private var pending: [UInt64: Promise<Packet>] = [:]
    private var otaOwner: String?
    private let input: AsyncStream<SessionInput>
    private let inputContinuation: AsyncStream<SessionInput>.Continuation
    private var transport: RingTransport!
    private var tasks: [Task<Void, Never>] = []

    convenience init(central: BluetoothCentral, peripheral: CBPeripheral, epoch: Int64,
                     emit: @escaping @Sendable (RingEvent) -> Void,
                     onFailure: @escaping @Sendable (RingSession, Error) -> Void) throws {
        try self.init(epoch: epoch, emit: emit, onFailure: onFailure) { onBytes, onClosed in
            GattTransport(central: central, peripheral: peripheral, onBytes: onBytes, onClosed: onClosed)
        }
    }

    /// - Parameter makeTransport: creates the link, given the callbacks for received bytes and
    ///   for the link closing. Tests inject a simulated ring here.
    init(epoch: Int64, emit: @escaping @Sendable (RingEvent) -> Void,
         onFailure: @escaping @Sendable (RingSession, Error) -> Void,
         makeTransport: (_ onBytes: @escaping (Data) -> Void, _ onClosed: @escaping (Error) -> Void) -> RingTransport) throws {
        self.epoch = epoch
        self.emit = emit
        self.onFailure = onFailure
        engine = try DeviceEngine(eventCapacity: 256)
        generation = try engine.open()
        let stream = AsyncStream<SessionInput>.makeStream(bufferingPolicy: .bufferingOldest(256))
        input = stream.stream
        inputContinuation = stream.continuation
        transport = makeTransport(
            { [weak self] bytes in
                guard let self, !self.isEnded else { return }
                if case .dropped = self.inputContinuation.yield(.bytes(bytes)) {
                    self.fail(RingError.message("Ring notification queue overflow"))
                }
            },
            { [weak self] error in
                guard let self, !self.isEnded else { return }
                if case .dropped = self.inputContinuation.yield(.closed(error)) { self.fail(error) }
            }
        )
        startLoops()
    }

    var isEnded: Bool { lock.withLock { ended } }

    private func startLoops() {
        let input = self.input
        let receiver = Task.detached { [weak self] in
            for await message in input {
                guard let self else { return }
                switch message {
                case .closed(let error):
                    self.fail(error)
                    return
                case .bytes(let bytes):
                    if self.isEnded { return }
                    do {
                        let deliveries = try self.engine.receive(data: bytes, generation: self.generation, nowMs: monotonicMilliseconds())
                        self.dispatch(deliveries)
                        let discarded = self.engine.takeDroppedCrcPackets()
                        if discarded > 0 { sessionLog.error("Discarded \(discarded) ring frames with invalid CRC") }
                    } catch {
                        self.fail(error)
                    }
                }
            }
        }
        let ticker = Task.detached { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.isEnded else { return }
                let now = monotonicMilliseconds()
                let wait: UInt64 = self.engine.nextDeadline().map { deadline in
                    deadline > now ? min(max(deadline - now, 1), 100) : 1
                } ?? 100
                try? await Task.sleep(nanoseconds: wait * 1_000_000)
                if self.isEnded { return }
                self.dispatch(self.engine.tick(nowMs: monotonicMilliseconds()))
            }
        }
        lock.withLock { tasks = [receiver, ticker] }
    }

    func connect(connectTimeoutMs: UInt64?) async throws {
        do {
            try await transport.connect(connectTimeoutMs: connectTimeoutMs)
        } catch {
            fail(error)
            throw error
        }
    }

    func request(_ request: DeviceRequest, timeoutMs: UInt64 = 10_000, owner: String? = nil) async throws -> Packet {
        guard !isEnded else { throw RingError.disconnected }
        guard (1...120_000).contains(timeoutMs) else { throw RingError.message("Invalid request timeout") }
        let spec = try prepareRequest(request: request)
        try engine.checkAccess(command: spec.command, allowUnverified: false)
        guard let response = spec.response else {
            do {
                try await transport.send(try engine.prepareSend(command: spec.command, body: spec.body, owner: owner))
                return Packet(command: spec.command, body: Data(), version: 4, bodyCrc: 0)
            } catch {
                interruptAndFail(error)
                throw error
            }
        }
        let ticket = try engine.begin(command: spec.command, response: response, body: spec.body,
                                      nowMs: monotonicMilliseconds(), timeoutMs: timeoutMs, owner: owner)
        let result = Promise<Packet>()
        lock.withLock { pending[ticket.id] = result }
        do {
            let packet = try await withTimeout(milliseconds: timeoutMs) {
                do {
                    try await self.transport.send(ticket.frame)
                } catch {
                    self.interruptAndFail(error)
                    throw error
                }
                return try await result.value()
            }
            lock.withLock { _ = pending.removeValue(forKey: ticket.id) }
            return packet
        } catch {
            if !result.isCompleted {
                if !isEnded { _ = engine.cancel(requestId: ticket.id) }
                result.fail(CancellationError())
            }
            lock.withLock { _ = pending.removeValue(forKey: ticket.id) }
            throw error
        }
    }

    func readSignalStrength() async throws -> Int {
        try await transport.readSignalStrength()
    }

    func info() async throws -> DeviceInfo {
        try parseSystemInfo(body: try await request(.systemInfo).body)
    }

    func negotiate() async throws -> Capabilities? {
        do {
            let reply = try await request(.capabilities, timeoutMs: 3_000)
            try parseSuccess(body: Data(reply.body.prefix(2)))
        } catch let error as RingRequestError {
            if isEnded { throw error }
            let deviceCode = error.deviceCode.map { UInt16(truncatingIfNeeded: $0) }
            guard let profile = engine.finishDiscovery(generation: generation, failure: error.code, deviceCode: deviceCode) else { throw error }
            return profile.capabilities
        } catch let error as CoreError {
            guard case .Device(let code) = error, !isEnded else { throw error }
            guard let profile = engine.finishDiscovery(generation: generation, failure: .deviceRejected, deviceCode: code) else { throw error }
            return profile.capabilities
        } catch let error as TimeoutError {
            if isEnded { throw error }
            guard let profile = engine.finishDiscovery(generation: generation, failure: .timeout, deviceCode: nil) else { throw error }
            return profile.capabilities
        }
        guard !isEnded else { throw RingError.message("Ring disconnected during capability discovery") }
        guard let profile = engine.finishDiscovery(generation: generation, failure: nil, deviceCode: nil) else {
            throw RingError.message("Capability discovery did not finish")
        }
        return profile.capabilities
    }

    func acquireFirmware(owner: String) throws {
        guard !isEnded else { throw RingError.disconnected }
        try engine.checkAccess(command: 1005, allowUnverified: false)
        try engine.acquireOperation(operation: .firmwareUpdate, owner: owner)
        lock.withLock { otaOwner = owner }
        transport.prioritizeFirmware()
    }

    func sendFirmware(_ frame: Data, owner: String) async throws {
        let owns = lock.withLock { otaOwner == owner && !ended }
        guard owns else { throw RingError.message("Firmware operation does not own this connection") }
        do {
            try await transport.send(frame)
        } catch {
            interruptAndFail(error)
            throw error
        }
    }

    private func interruptAndFail(_ error: Error) {
        if !isEnded { engine.interruptWrite(generation: generation) }
        fail(error)
    }

    private func takePending(_ id: UInt64) -> Promise<Packet>? {
        lock.withLock { pending.removeValue(forKey: id) }
    }

    private func dispatch(_ deliveries: [Delivery]) {
        dispatchLock.lock()
        defer { dispatchLock.unlock() }
        for delivery in deliveries {
            switch delivery {
            case .response(let requestId, let packet):
                takePending(requestId)?.succeed(packet)
            case .failure(let requestId, _, let code, let recovery, let message, let deviceCode):
                takePending(requestId)?.fail(RingRequestError(message, code: code, recovery: recovery, deviceCode: deviceCode.map { Int($0) }))
            case .fault(let code, let message, let recovery):
                fail(RingRequestError(message, code: code, recovery: recovery))
                return
            case .event(let packet):
                let owner = lock.withLock { otaOwner }
                if owner != nil, [1105, 2001, 2201].contains(Int(packet.command)) {
                    if !otaPackets.send(packet) {
                        fail(RingError.message("Firmware response queue overflow"))
                        return
                    }
                }
                do {
                    if let timeRequest = try engine.captureTimeSync(packet: packet, generation: generation, receivedAt: Self.wallTime()) {
                        replyToTimeSync(timeRequest)
                    }
                } catch {
                    fail(error)
                    return
                }
                let live = engine.acceptLiveEvent(packet: packet, generation: generation)
                if case .interrupted? = live {
                    if packet.command == 0x511, let end = try? parseLiveEnd(body: packet.body) {
                        sessionLog.error("Live END rejected by protocol: errorCode=\(end.errorCode) producedBytes=\(end.producedBytes) sentBytes=\(end.sentBytes) droppedFrames=\(end.droppedFrames)")
                    } else {
                        sessionLog.error("Live packet rejected by protocol: command=\(packet.command) bodyBytes=\(packet.body.count)")
                    }
                }
                emit(RingEvent(epoch: epoch, packet: packet, live: live))
            }
        }
    }

    private func replyToTimeSync(_ request: TimeSyncRequest) {
        let task = Task.detached { [weak self] in
            guard let self else { return }
            do {
                try await self.transport.sendPrepared {
                    guard !self.isEnded else { throw RingError.message("Ring disconnected before time reply") }
                    return try self.engine.prepareTimeSyncReply(request: request, sendTime: Self.wallTime())
                }
            } catch {
                self.fail(error)
            }
        }
        _ = task
    }

    private func fail(_ error: Error) {
        guard terminate(error) else { return }
        onFailure(self, error)
    }

    func close() {
        _ = terminate(RingError.disconnected)
    }

    private func terminate(_ error: Error) -> Bool {
        let state: (pending: [Promise<Packet>], tasks: [Task<Void, Never>])? = lock.withLock {
            guard !ended else { return nil }
            ended = true
            let current = (pending: Array(pending.values), tasks: tasks)
            pending.removeAll()
            tasks.removeAll()
            return current
        }
        guard let state else { return false }
        transport.close()
        inputContinuation.finish()
        otaPackets.close(error)
        for promise in state.pending { promise.fail(error) }
        for task in state.tasks { task.cancel() }
        let engine = self.engine
        let generation = self.generation
        DispatchQueue.global(qos: .utility).async { _ = engine.disconnect(generation: generation) }
        return true
    }

    private static func wallTime() -> UInt32 {
        UInt32(clamping: Int64(Date().timeIntervalSince1970))
    }
}
