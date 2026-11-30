import CoreBluetooth
import Foundation
import os

let bluetoothLog = Logger(subsystem: "com.openzilo.connect", category: "Bluetooth")

public struct RingCandidate: Identifiable, Equatable, Sendable {
    /// CoreBluetooth peripheral identifier. iOS does not expose Bluetooth addresses; this UUID
    /// is stable for one iPhone and plays the role of Android's address.
    public let address: String
    public let name: String
    public let rssi: Int
    public var id: String { address }
}

/// Owns the single `CBCentralManager` and routes connection events to `GattTransport`s.
/// All CoreBluetooth state lives on `queue`.
final class BluetoothCentral: NSObject, CBCentralManagerDelegate, @unchecked Sendable {
    static let restoreIdentifier = "com.openzilo.connect.central"

    let queue = DispatchQueue(label: "com.openzilo.connect.bluetooth")
    private var manager: CBCentralManager?
    private var stateWaiters: [Promise<Void>] = []
    private var peripherals: [UUID: CBPeripheral] = [:]
    private var connectPromises: [UUID: Promise<Void>] = [:]
    private var links: [UUID: GattTransport] = [:]
    private var cancellations: [UUID: Promise<Void>] = [:]
    private var discovery: (@Sendable (RingCandidate) -> Void)?
    /// Signal-strength watchers for one peripheral each (finding a lost ring).
    private var watchers: [UUID: (peripheral: UUID, handler: @Sendable (Int) -> Void)] = [:]
    /// Tokens stopped before their `watch` call ran, so that call is ignored.
    private var stoppedWatchTokens: Set<UUID> = []

    /// Creates the central manager. Creating it may show the Bluetooth permission prompt, so
    /// the app only activates it once the user starts searching or has a saved ring. With a
    /// saved ring it must be activated at launch so iOS can restore background connections.
    func activate() {
        queue.async { _ = self.ensureManager() }
    }

    private func ensureManager() -> CBCentralManager {
        dispatchPrecondition(condition: .onQueue(queue))
        if let manager { return manager }
        let created = CBCentralManager(delegate: self, queue: queue, options: [
            CBCentralManagerOptionRestoreIdentifierKey: Self.restoreIdentifier,
            CBCentralManagerOptionShowPowerAlertKey: false,
        ])
        manager = created
        return created
    }

    func poweredOn() async throws {
        let promise: Promise<Void> = queue.sync {
            let manager = ensureManager()
            let promise = Promise<Void>()
            switch manager.state {
            case .poweredOn: promise.succeed()
            case .poweredOff: promise.fail(RingError.bluetoothOff)
            case .unauthorized: promise.fail(RingError.bluetoothUnauthorized)
            case .unsupported: promise.fail(RingError.bluetoothUnsupported)
            default: stateWaiters.append(promise)
            }
            return promise
        }
        // The first call may wait for the user to answer the Bluetooth permission prompt.
        try await withTimeout(milliseconds: 60_000) { try await promise.value() }
    }

    // MARK: Scanning

    func startScan(_ handler: @escaping @Sendable (RingCandidate) -> Void) {
        queue.async {
            let manager = self.ensureManager()
            guard manager.state == .poweredOn else { return }
            self.discovery = handler
            self.updateScanning()
        }
    }

    func stopScan() {
        queue.async {
            self.discovery = nil
            self.updateScanning()
        }
    }

    /// Reports the RSSI of every advertisement from `peripheral` until `stopWatching(token:)`.
    func watch(_ peripheral: UUID, token: UUID, handler: @escaping @Sendable (Int) -> Void) {
        queue.async {
            if self.stoppedWatchTokens.remove(token) != nil { return }
            self.watchers[token] = (peripheral, handler)
            self.updateScanning()
        }
    }

    func stopWatching(token: UUID) {
        queue.async {
            if self.watchers.removeValue(forKey: token) == nil { self.stoppedWatchTokens.insert(token) }
            self.updateScanning()
        }
    }

    /// Scans while anyone (pairing or a watcher) needs advertisements.
    private func updateScanning() {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let manager, manager.state == .poweredOn else { return }
        if discovery != nil || !watchers.isEmpty {
            manager.scanForPeripherals(withServices: [GattTransport.serviceUUID], options: [
                CBCentralManagerScanOptionAllowDuplicatesKey: true,
            ])
        } else if manager.isScanning {
            manager.stopScan()
        }
    }

    // MARK: Connections

    func peripheral(for identifier: UUID) async throws -> CBPeripheral {
        try await poweredOn()
        return try queue.sync {
            if let known = peripherals[identifier] { return known }
            guard let found = ensureManager().retrievePeripherals(withIdentifiers: [identifier]).first else {
                throw RingError.message("This iPhone no longer knows the ring. Search for it again.")
            }
            peripherals[identifier] = found
            return found
        }
    }

    /// Connects `peripheral` for `link`. Without a timeout CoreBluetooth keeps the request
    /// pending until the ring appears, even while the app is suspended.
    func connect(_ peripheral: CBPeripheral, link: GattTransport) async throws {
        let id = peripheral.identifier
        if let cancelling = queue.sync(execute: { cancellations[id] }) {
            _ = try? await withTimeoutOrNil(milliseconds: 3_000) { try await cancelling.value() }
        }
        let promise = Promise<Void>()
        queue.sync {
            connectPromises.removeValue(forKey: id)?.fail(RingError.message("Connection superseded"))
            links[id] = link
            let manager = ensureManager()
            guard manager.state == .poweredOn else {
                promise.fail(RingError.bluetoothOff)
                return
            }
            if peripheral.state == .connected {
                promise.succeed()
            } else {
                connectPromises[id] = promise
                manager.connect(peripheral, options: nil)
            }
        }
        do {
            try await promise.value()
        } catch {
            queue.async {
                if self.connectPromises[id] === promise { self.connectPromises[id] = nil }
                if self.links[id] === link {
                    self.links[id] = nil
                    self.beginCancel(peripheral)
                }
            }
            throw error
        }
    }

    /// Releases the connection owned by `link`. Ignored if another link took over.
    func cancel(_ peripheral: CBPeripheral, link: GattTransport) {
        queue.async {
            if peripheral.delegate === link { peripheral.delegate = nil }
            guard self.links[peripheral.identifier] === link else { return }
            self.links[peripheral.identifier] = nil
            self.connectPromises.removeValue(forKey: peripheral.identifier)?.fail(RingError.disconnected)
            self.beginCancel(peripheral)
        }
    }

    private func beginCancel(_ peripheral: CBPeripheral) {
        dispatchPrecondition(condition: .onQueue(queue))
        guard let manager, manager.state == .poweredOn, peripheral.state != .disconnected else { return }
        if cancellations[peripheral.identifier] == nil { cancellations[peripheral.identifier] = Promise() }
        manager.cancelPeripheralConnection(peripheral)
    }

    private func connectionEnded(_ peripheral: CBPeripheral, error: Error) {
        let id = peripheral.identifier
        cancellations.removeValue(forKey: id)?.succeed()
        connectPromises.removeValue(forKey: id)?.fail(error)
        links.removeValue(forKey: id)?.handleDisconnect(error)
    }

    // MARK: CBCentralManagerDelegate

    func centralManagerDidUpdateState(_ central: CBCentralManager) {
        let failure: RingError
        switch central.state {
        case .poweredOn:
            let waiters = stateWaiters
            stateWaiters.removeAll()
            waiters.forEach { $0.succeed() }
            return
        case .poweredOff: failure = .bluetoothOff
        case .unauthorized: failure = .bluetoothUnauthorized
        case .unsupported: failure = .bluetoothUnsupported
        case .resetting: failure = .message("Bluetooth is restarting")
        default: return
        }
        if central.state != .resetting {
            let waiters = stateWaiters
            stateWaiters.removeAll()
            waiters.forEach { $0.fail(failure) }
        }
        discovery = nil
        watchers.removeAll()
        let ended = links
        links.removeAll()
        connectPromises.values.forEach { $0.fail(failure) }
        connectPromises.removeAll()
        cancellations.values.forEach { $0.succeed() }
        cancellations.removeAll()
        ended.values.forEach { $0.handleDisconnect(failure) }
    }

    func centralManager(_ central: CBCentralManager, willRestoreState dict: [String: Any]) {
        let restored = dict[CBCentralManagerRestoredStatePeripheralsKey] as? [CBPeripheral] ?? []
        for peripheral in restored { peripherals[peripheral.identifier] = peripheral }
        bluetoothLog.info("Restored \(restored.count) peripheral(s)")
    }

    func centralManager(_ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
                        advertisementData: [String: Any], rssi RSSI: NSNumber) {
        let rssi = RSSI.intValue
        guard rssi != 127, rssi < 0 else { return }
        for watcher in watchers.values where watcher.peripheral == peripheral.identifier { watcher.handler(rssi) }
        guard let discovery else { return }
        peripherals[peripheral.identifier] = peripheral
        let advertised = (advertisementData[CBAdvertisementDataLocalNameKey] as? String)?.trimmingCharacters(in: .whitespaces)
        let name = [advertised, peripheral.name].compactMap { $0 }.first { !$0.isEmpty } ?? "OpenZilo Ring"
        discovery(RingCandidate(address: peripheral.identifier.uuidString, name: name, rssi: rssi))
    }

    func centralManager(_ central: CBCentralManager, didConnect peripheral: CBPeripheral) {
        connectPromises.removeValue(forKey: peripheral.identifier)?.succeed()
    }

    func centralManager(_ central: CBCentralManager, didFailToConnect peripheral: CBPeripheral, error: Error?) {
        connectionEnded(peripheral, error: RingError.message(
            "Bluetooth could not connect" + (error.map { " (\($0.localizedDescription))" } ?? "")
        ))
    }

    func centralManager(_ central: CBCentralManager, didDisconnectPeripheral peripheral: CBPeripheral, error: Error?) {
        connectionEnded(peripheral, error: RingError.message(
            "Bluetooth connection ended" + (error.map { " (\($0.localizedDescription))" } ?? "")
        ))
    }
}
