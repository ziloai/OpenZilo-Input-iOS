import CoreBluetooth
import Foundation

/// A byte link to a ring. `GattTransport` is the Bluetooth implementation; tests use a
/// simulated ring.
protocol RingTransport: AnyObject, Sendable {
    func connect(connectTimeoutMs: UInt64?) async throws
    func send(_ frame: Data) async throws
    func sendPrepared(_ makeFrame: @escaping () throws -> Data) async throws
    func prioritizeFirmware()
    /// Reads the connection's current signal strength (dBm).
    func readSignalStrength() async throws -> Int
    func close()
}

extension RingTransport {
    func readSignalStrength() async throws -> Int {
        throw RingError.message("Signal strength is not available on this link")
    }
}

/// One GATT link to a ring over the Nordic UART-style OpenZilo service. Port of Connect's
/// `GattTransport`: acknowledged writes, chunked to the negotiated ATT payload, one at a time.
final class GattTransport: NSObject, CBPeripheralDelegate, RingTransport, @unchecked Sendable {
    static let serviceUUID = CBUUID(string: "6E400001-B5A3-F393-E0A9-E50E24DCCA9E")
    static let writeUUID = CBUUID(string: "6E400002-B5A3-F393-E0A9-E50E24DCCA9E")
    static let notifyUUID = CBUUID(string: "6E400003-B5A3-F393-E0A9-E50E24DCCA9E")

    private let central: BluetoothCentral
    let peripheral: CBPeripheral
    private let onBytes: (Data) -> Void
    private let onClosed: (Error) -> Void

    private let lock = NSLock()
    private var ended = false
    private var outbound: CBCharacteristic?
    private var acknowledgement: Promise<Void>?
    private let ready = Promise<Void>()
    private let notificationsReady = Promise<Void>()
    private let writes = AsyncLock()
    private var signalReading: Promise<Int>?

    init(central: BluetoothCentral, peripheral: CBPeripheral,
         onBytes: @escaping (Data) -> Void, onClosed: @escaping (Error) -> Void) {
        self.central = central
        self.peripheral = peripheral
        self.onBytes = onBytes
        self.onClosed = onClosed
        super.init()
    }

    var isEnded: Bool { lock.withLock { ended } }

    /// - Parameter connectTimeoutMs: how long to wait for the ring to appear; `nil` keeps the
    ///   connection request pending (used for automatic reconnection to a saved ring).
    func connect(connectTimeoutMs: UInt64?) async throws {
        do {
            central.queue.sync { peripheral.delegate = self }
            if let connectTimeoutMs {
                try await withTimeout(milliseconds: connectTimeoutMs) {
                    try await self.central.connect(self.peripheral, link: self)
                }
            } else {
                try await central.connect(peripheral, link: self)
            }
            guard !isEnded else { throw RingError.message("Bluetooth connection was closed before it became ready") }
            central.queue.async {
                guard !self.isEnded else { return }
                self.peripheral.discoverServices([Self.serviceUUID])
            }
            try await withTimeout(milliseconds: 30_000) { try await self.notificationsReady.value() }
            guard !isEnded else { throw RingError.message("Bluetooth connection ended during setup") }
            bluetoothLog.info("Ring link ready, write payload \(self.payloadSize()) bytes")
            ready.succeed()
        } catch {
            close()
            throw error
        }
    }

    /// Android requests a high-priority connection interval for firmware transfers. iOS
    /// manages connection parameters itself, so there is nothing to request.
    func prioritizeFirmware() {
        bluetoothLog.info("Firmware transfer starting; iOS manages the connection interval")
    }

    func send(_ frame: Data) async throws {
        try await sendPrepared { frame }
    }

    /// One RSSI reading. Concurrent callers share the pending read.
    func readSignalStrength() async throws -> Int {
        try await ready.value()
        let (promise, start): (Promise<Int>, Bool) = try lock.withLock {
            guard !ended else { throw RingError.message("The ring is not connected") }
            if let pending = signalReading { return (pending, false) }
            let created = Promise<Int>()
            signalReading = created
            return (created, true)
        }
        if start {
            central.queue.async {
                guard !self.isEnded else { return }
                self.peripheral.readRSSI()
            }
        }
        do {
            return try await withTimeout(milliseconds: 2_000) { try await promise.value() }
        } catch {
            lock.withLock { if signalReading === promise { signalReading = nil } }
            throw error
        }
    }

    /// Writes a frame produced while holding the write lock, so time-sensitive frames (time
    /// sync replies) are stamped right before they are sent.
    func sendPrepared(_ makeFrame: @escaping () throws -> Data) async throws {
        await writes.lock()
        defer { writes.unlock() }
        try await ready.value()
        guard !isEnded else { throw RingError.message("The ring is not connected") }
        do {
            let chunks = gattChunks(try makeFrame(), payloadSize: payloadSize())
            for chunk in chunks {
                let waiter = Promise<Void>()
                let characteristic: CBCharacteristic = try lock.withLock {
                    guard !ended, let outbound else { throw RingError.message("The ring is not connected") }
                    guard acknowledgement == nil else { throw RingError.message("A ring write is already pending") }
                    acknowledgement = waiter
                    return outbound
                }
                central.queue.async {
                    self.peripheral.writeValue(chunk, for: characteristic, type: .withResponse)
                }
                try await withTimeout(milliseconds: 10_000) { try await waiter.value() }
            }
        } catch {
            fail(error)
            throw error
        }
    }

    /// ATT payload per write. `maximumWriteValueLength(for: .withoutResponse)` is the ATT MTU
    /// minus 3. Writes larger than that would become prepared (long) writes, which the ring
    /// firmware is not known to support, so frames are chunked like on Android.
    private func payloadSize() -> Int {
        let length = central.queue.sync { peripheral.maximumWriteValueLength(for: .withoutResponse) }
        return gattPayloadSize(mtu: length + 3)
    }

    func handleDisconnect(_ error: Error) {
        fail(error)
    }

    func close() {
        _ = finish(RingError.disconnected)
    }

    private func fail(_ error: Error) {
        guard finish(error) else { return }
        onClosed(error)
    }

    private func finish(_ error: Error) -> Bool {
        let reading: Promise<Int>? = lock.withLock {
            let pending = signalReading
            signalReading = nil
            return pending
        }
        reading?.fail(error)
        let waiter: Promise<Void>?? = lock.withLock {
            guard !ended else { return nil }
            ended = true
            let pending = acknowledgement
            acknowledgement = nil
            return .some(pending)
        }
        guard let waiter else { return false }
        ready.fail(error)
        notificationsReady.fail(error)
        waiter?.fail(error)
        central.cancel(peripheral, link: self)
        return true
    }

    // MARK: CBPeripheralDelegate (called on the central queue)

    func peripheral(_ peripheral: CBPeripheral, didDiscoverServices error: Error?) {
        guard !isEnded else { return }
        if let error {
            fail(RingError.message("Service discovery failed (\(error.localizedDescription))"))
            return
        }
        guard let service = peripheral.services?.first(where: { $0.uuid == Self.serviceUUID }) else {
            fail(RingError.message("The device does not expose the OpenZilo service"))
            return
        }
        peripheral.discoverCharacteristics([Self.writeUUID, Self.notifyUUID], for: service)
    }

    func peripheral(_ peripheral: CBPeripheral, didDiscoverCharacteristicsFor service: CBService, error: Error?) {
        guard !isEnded, service.uuid == Self.serviceUUID else { return }
        if let error {
            fail(RingError.message("Characteristic discovery failed (\(error.localizedDescription))"))
            return
        }
        let characteristics = service.characteristics ?? []
        guard let write = characteristics.first(where: { $0.uuid == Self.writeUUID }) else {
            fail(RingError.message("Missing ring write characteristic"))
            return
        }
        guard let notify = characteristics.first(where: { $0.uuid == Self.notifyUUID }) else {
            fail(RingError.message("Missing ring notification characteristic"))
            return
        }
        guard write.properties.contains(.write) else {
            fail(RingError.message("Ring requires acknowledged writes"))
            return
        }
        lock.withLock { outbound = write }
        peripheral.setNotifyValue(true, for: notify)
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateNotificationStateFor characteristic: CBCharacteristic, error: Error?) {
        guard !isEnded, characteristic.uuid == Self.notifyUUID else { return }
        if let error {
            fail(RingError.message("Notification setup failed (\(error.localizedDescription))"))
        } else if characteristic.isNotifying {
            let mtu = peripheral.maximumWriteValueLength(for: .withoutResponse) + 3
            bluetoothLog.info("Ring notifications enabled: ATT MTU \(mtu)")
            notificationsReady.succeed()
        } else {
            fail(RingError.message("Ring notifications were disabled"))
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didWriteValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Self.writeUUID else { return }
        let waiter: Promise<Void>? = lock.withLock {
            guard !ended else { return nil }
            let current = acknowledgement
            acknowledgement = nil
            return current
        }
        guard let waiter else { return }
        if let error {
            let failure = RingError.message("Ring write failed (\(error.localizedDescription))")
            waiter.fail(failure)
            fail(failure)
        } else {
            waiter.succeed()
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didReadRSSI RSSI: NSNumber, error: Error?) {
        let reading: Promise<Int>? = lock.withLock {
            let pending = signalReading
            signalReading = nil
            return pending
        }
        guard let reading else { return }
        if let error {
            reading.fail(RingError.message("Signal strength read failed (\(error.localizedDescription))"))
        } else if RSSI.intValue == 127 || RSSI.intValue >= 0 {
            reading.fail(RingError.message("Signal strength unavailable"))
        } else {
            reading.succeed(RSSI.intValue)
        }
    }

    func peripheral(_ peripheral: CBPeripheral, didUpdateValueFor characteristic: CBCharacteristic, error: Error?) {
        guard characteristic.uuid == Self.notifyUUID, !isEnded else { return }
        if let error {
            bluetoothLog.error("Ring notification failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        guard let value = characteristic.value else { return }
        onBytes(value)
    }
}
