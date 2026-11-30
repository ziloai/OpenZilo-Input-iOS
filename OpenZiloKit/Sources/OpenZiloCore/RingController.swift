import Foundation
import LibOpenZilo
import Observation
import os

private let controllerLog = Logger(subsystem: "com.openzilo.connect", category: "Controller")

public struct RingEvent {
    public let epoch: Int64
    public let packet: Packet
    public let live: LiveStreamEvent?
}

public enum RingPhase: String, Sendable {
    case disconnected, scanning, connecting, connected, upgrading, reconnecting
}

public struct RingSnapshot: Equatable {
    public var phase: RingPhase
    public var deviceName: String
    public var address: String
    public var info: DeviceInfo?
    public var capabilities: Capabilities?
    public var message: String?
    public var firmwareProgress: Int?

    public init(phase: RingPhase = .disconnected, deviceName: String = "", address: String = "",
                info: DeviceInfo? = nil, capabilities: Capabilities? = nil, message: String? = nil,
                firmwareProgress: Int? = nil) {
        self.phase = phase
        self.deviceName = deviceName
        self.address = address
        self.info = info
        self.capabilities = capabilities
        self.message = message
        self.firmwareProgress = firmwareProgress
    }

    public func supports(_ feature: String, major: UInt8) -> Bool {
        capabilities?.features.contains { $0.name == feature && $0.major == major } == true
    }
}

public func legacyFirmwareErasesRecordings(_ info: DeviceInfo?) -> Bool {
    info?.model == "Open Zilo" && info?.firmwareVersion == "V2.001.0002.0000-prod-bccb2ffc"
}

public func ringIdentity(_ info: DeviceInfo, address: String) -> String {
    if !info.cpuid.trimmingCharacters(in: .whitespaces).isEmpty { return "cpu:\(info.cpuid)" }
    if !info.sn.trimmingCharacters(in: .whitespaces).isEmpty { return "serial:\(info.sn)" }
    return "address:\(address)"
}

func verifyBoundRing(_ info: DeviceInfo, address: String, expectedIdentity: String?) throws {
    if let expectedIdentity, ringIdentity(info, address: address) != expectedIdentity { throw RingIdentityMismatch() }
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var raised = false
    var value: Bool { lock.withLock { raised } }
    func set() { lock.withLock { raised = true } }
}

/// Owns the ring connection. Port of Connect's `RingController`.
@MainActor
@Observable
public final class RingController {
    public private(set) var state = RingSnapshot()
    public private(set) var scanResults: [RingCandidate] = []

    private let central = BluetoothCentral()
    private let operations = AsyncLock()
    private let epochCounter = Counter()
    private let broadcaster = Broadcaster<RingEvent>(onDrop: {
        controllerLog.error("A ring event subscriber fell behind; an event was dropped")
    })
    private let stateBroadcaster = Broadcaster<RingSnapshot>()
    @ObservationIgnored private var connection: RingSession?
    @ObservationIgnored private var scanTimeout: Task<Void, Never>?
    @ObservationIgnored private var closed = false

    public init() {}

    /// Increments whenever a connection starts or ends; events from older links are stale.
    public nonisolated var connectionEpoch: Int64 { epochCounter.value }

    /// Ring notifications for all connections. Compare `RingEvent.epoch` with `connectionEpoch`.
    /// Live audio arrives at 50 frames per second for up to 60 seconds, so the buffer holds a
    /// whole recording; a gap would otherwise invalidate it.
    public nonisolated func events() -> AsyncStream<RingEvent> { broadcaster.stream(bufferSize: 4_096) }

    public func stateUpdates() -> AsyncStream<RingSnapshot> { stateBroadcaster.stream(bufferSize: 64) }

    /// Creates the Bluetooth central so iOS can restore background connections.
    public func activateBluetooth() { central.activate() }

    /// Waits until `predicate` holds for the ring state (Kotlin's `state.first { ... }`).
    public func waitUntil(_ predicate: (RingSnapshot) -> Bool) async throws {
        if predicate(state) { return }
        for await snapshot in stateUpdates() where predicate(snapshot) { return }
        throw CancellationError()
    }

    private func setState(_ snapshot: RingSnapshot) {
        state = snapshot
        stateBroadcaster.yield(snapshot)
    }

    private func update(_ change: (inout RingSnapshot) -> Void) {
        var next = state
        change(&next)
        setState(next)
    }

    // MARK: Scanning

    public func scan() async throws {
        guard !closed else { throw RingError.message("Ring controller is closed") }
        if connection != nil { return }
        stopScan()
        scanResults = []
        do {
            try await central.poweredOn()
        } catch {
            update { $0.phase = .disconnected; $0.message = error.localizedDescription }
            throw error
        }
        central.startScan { [weak self] candidate in
            Task { @MainActor in self?.addCandidate(candidate) }
        }
        update { $0.phase = .scanning; $0.message = nil }
        scanTimeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 15_000_000_000)
            guard !Task.isCancelled else { return }
            self?.stopScan()
        }
    }

    private func addCandidate(_ candidate: RingCandidate) {
        guard state.phase == .scanning else { return }
        var results = scanResults.filter { $0.address != candidate.address }
        results.append(candidate)
        scanResults = Array(results.sorted { $0.rssi > $1.rssi }.prefix(64))
    }

    public func stopScan() {
        scanTimeout?.cancel()
        scanTimeout = nil
        central.stopScan()
        if state.phase == .scanning { update { $0.phase = .disconnected } }
    }

    // MARK: Connection

    /// - Parameter waitForRing: keep the Bluetooth connection request pending until the ring
    ///   appears instead of failing after 30 seconds (automatic reconnection).
    public func connect(address: String, expectedIdentity: String? = nil, rememberedName: String? = nil,
                        waitForRing: Bool = false) async throws {
        await operations.lock()
        defer { operations.unlock() }
        guard !closed else { throw RingError.message("Ring controller is closed") }
        guard UUID(uuidString: address) != nil else { throw RingError.message("Invalid Bluetooth identifier") }
        stopScan()
        disconnectInternal()
        let name = rememberedName ?? scanResults.first { $0.address == address }?.name ?? "OpenZilo Ring"
        setState(RingSnapshot(phase: .connecting, deviceName: name, address: address))
        do {
            let active = try await newSession(address, connectTimeoutMs: waitForRing ? nil : 30_000)
            let info = try await active.info()
            try verifyBoundRing(info, address: address, expectedIdentity: expectedIdentity)
            let capabilities = try await active.negotiate()
            guard connection === active else { throw RingError.message("Ring disconnected during initialization") }
            setState(RingSnapshot(phase: .connected, deviceName: name, address: address, info: info, capabilities: capabilities))
        } catch {
            disconnectInternal()
            setState(RingSnapshot(message: error is CancellationError ? nil : error.localizedDescription))
            throw error
        }
    }

    public func disconnect(expectedEpoch: Int64? = nil) async throws {
        await operations.lock()
        defer { operations.unlock() }
        if let expectedEpoch, expectedEpoch != connectionEpoch { throw RingError.message("The ring connection has changed") }
        stopScan()
        disconnectInternal()
        setState(RingSnapshot())
    }

    public func refresh() async throws {
        await operations.lock()
        defer { operations.unlock() }
        let info = try await requireConnection().info()
        update { $0.info = info; $0.message = nil }
    }

    public func request(_ request: DeviceRequest, expectedEpoch: Int64? = nil) async throws -> Packet {
        await operations.lock()
        defer { operations.unlock() }
        if let expectedEpoch, expectedEpoch != connectionEpoch { throw RingError.message("The ring connection has changed") }
        return try await requireConnection().request(request)
    }

    // MARK: Firmware

    public func upgrade(bundle: Data, trustedPublicKey: String) async throws {
        await operations.lock()
        defer { operations.unlock() }
        let started = Flag()
        do {
            let (profile, version) = try await Task.detached(priority: .userInitiated) { () throws -> (String, String) in
                let verified = try inspectFirmwareBundle(bundle: bundle, trustedPublicKey: trustedPublicKey)
                return (verified.profile, verified.version)
            }.value
            guard profile == "production" else { throw RingError.message("Only signed production firmware can be installed") }
            let current = try requireConnection()
            let previous = try await current.info()
            guard let capabilities = state.capabilities else {
                throw RingError.message("Verified ring capabilities are required for a firmware update")
            }
            try verifyCapabilityIdentity(info: previous, caps: capabilities)
            if !legacyFirmwareErasesRecordings(previous) {
                let status = try parseRecordingStatus(body: try await current.request(.recordingStatus).body)
                guard !(1...3).contains(Int(status.state)) else {
                    throw RingError.message("Stop recording and wait for it to finish before updating firmware")
                }
            }
            if capabilities.features.contains(where: { $0.name == "live_audio" && $0.major == 1 }) {
                _ = try await current.request(.liveSubscribe(enabled: false))
            }
            if capabilities.features.contains(where: { $0.name == "imu" && $0.major == 2 }) {
                _ = try await current.request(.stopImu)
            }
            let ota = try OtaTransfer(bundle: bundle, trustedPublicKey: trustedPublicKey, before: previous,
                                      boardTarget: capabilities.boardTarget, allowTest: false)
            let address = state.address
            let owner = "firmware-update"
            var complete = false
            defer { if !complete { ota.cancel() } }
            do {
                try current.acquireFirmware(owner: owner)
                update { $0.phase = .upgrading; $0.firmwareProgress = 0; $0.message = nil }
                try await withTimeout(milliseconds: 1_200_000) {
                    let startFrame = try ota.begin()
                    started.set()
                    try await current.sendFirmware(startFrame, owner: owner)
                    while true {
                        let packet = try await withTimeout(milliseconds: 30_000) { try await current.otaPackets.receive() }
                        let step = try ota.handle(packet: packet)
                        if let frame = step.frame { try await current.sendFirmware(frame, owner: owner) }
                        let percent = try transferPercent(sent: step.sent, total: step.total)
                        await self.reportFirmwareProgress(percent)
                        if step.transferComplete { break }
                    }
                }
                disconnectInternal()
                update { $0.phase = .reconnecting; $0.firmwareProgress = 100; $0.message = "Waiting for the ring to restart" }
                try await withTimeout(milliseconds: 90_000) {
                    try await self.awaitRestartedRing(address: address, version: version, ota: ota)
                }
                complete = true
            } catch {
                disconnectInternal()
                update {
                    $0.phase = .disconnected
                    $0.info = nil
                    $0.capabilities = nil
                    $0.firmwareProgress = nil
                    $0.message = "Firmware installation is unconfirmed: \(error.localizedDescription)"
                }
                throw error
            }
        } catch {
            if error is CancellationError { throw error }
            controllerLog.error("Update failed; installationStarted=\(started.value): \(error.localizedDescription, privacy: .public)")
            throw FirmwareUpdateError(installationStarted: started.value, underlying: error)
        }
    }

    private func reportFirmwareProgress(_ percent: Int) {
        update { $0.firmwareProgress = percent }
    }

    private func awaitRestartedRing(address: String, version: String, ota: OtaTransfer) async throws {
        while true {
            try await Task.sleep(nanoseconds: 1_000_000_000)
            let candidate: RingSession
            do {
                candidate = try await newSession(address, connectTimeoutMs: 30_000)
            } catch {
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                continue
            }
            let after: DeviceInfo
            do {
                after = try await candidate.info()
            } catch {
                candidate.close()
                if connection === candidate { connection = nil }
                if error is CancellationError || Task.isCancelled { throw CancellationError() }
                continue
            }
            if after.firmwareVersion != version {
                candidate.close()
                if connection === candidate { connection = nil }
                continue
            }
            try ota.verifyRunning(after: after)
            let capabilities = try await candidate.negotiate()
            update {
                $0.phase = .connected
                $0.info = after
                $0.capabilities = capabilities
                $0.firmwareProgress = nil
                $0.message = "Firmware update verified"
            }
            return
        }
    }

    // MARK: Signal strength

    /// Current RSSI of the connected ring (dBm). Not serialized with other operations, so it
    /// keeps working during a transfer.
    public func readSignalStrength() async throws -> Int {
        try await requireConnection().readSignalStrength()
    }

    /// RSSI of advertisements from the ring at `address` while it is not connected. Scanning
    /// stops when the stream is no longer consumed.
    public func advertisedSignalStrength(address: String) -> AsyncStream<Int> {
        guard let identifier = UUID(uuidString: address) else { return AsyncStream { $0.finish() } }
        let central = self.central
        return AsyncStream(bufferingPolicy: .bufferingNewest(16)) { continuation in
            let token = UUID()
            let task = Task {
                do {
                    try await central.poweredOn()
                } catch {
                    continuation.finish()
                    return
                }
                central.watch(identifier, token: token) { continuation.yield($0) }
            }
            continuation.onTermination = { _ in
                task.cancel()
                central.stopWatching(token: token)
            }
        }
    }

    // MARK: Sessions

    private func newSession(_ address: String, connectTimeoutMs: UInt64?) async throws -> RingSession {
        let sessionEpoch = epochCounter.increment()
        guard let identifier = UUID(uuidString: address) else { throw RingError.message("Invalid Bluetooth identifier") }
        let peripheral = try await central.peripheral(for: identifier)
        let broadcaster = self.broadcaster
        let session = try RingSession(
            central: central, peripheral: peripheral, epoch: sessionEpoch,
            emit: { broadcaster.yield($0) },
            onFailure: { [weak self] failed, error in
                Task { @MainActor in self?.sessionFailed(failed, error: error) }
            }
        )
        connection = session
        do {
            try await session.connect(connectTimeoutMs: connectTimeoutMs)
        } catch {
            session.close()
            if connection === session { connection = nil }
            throw error
        }
        return session
    }

    private func sessionFailed(_ failed: RingSession, error: Error) {
        guard connection === failed else { return }
        connection = nil
        update {
            $0.phase = .disconnected
            $0.info = nil
            $0.capabilities = nil
            $0.message = error.localizedDescription
        }
    }

    private func requireConnection() throws -> RingSession {
        guard let connection else { throw RingError.message("Connect a ring first") }
        return connection
    }

    private func disconnectInternal() {
        epochCounter.increment()
        let current = connection
        connection = nil
        current?.close()
    }

    public func close() {
        guard !closed else { return }
        closed = true
        stopScan()
        disconnectInternal()
    }
}
