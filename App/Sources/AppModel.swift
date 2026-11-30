import Foundation
import Observation
import OpenZiloCore
import OpenZiloSpeech

/// Application-wide state (Android's `ConnectApplication` + `InputApplication`).
@MainActor
@Observable
final class AppModel {
    static let shared = AppModel()

    let controller = RingController()
    let firmware = FirmwareCatalog()
    let speechModels = SpeechModels()
    let speechEngines = SpeechEngineSettings()
    let connection: ConnectionManager
    let dictation: DictationService
    let translator: TranslatorService
    let gestures: GestureService
    private(set) var upgrading = false

    @ObservationIgnored private var started = false

    private init() {
        connection = ConnectionManager(controller: controller)
        dictation = DictationService(controller: controller, models: speechModels, engines: speechEngines)
        translator = TranslatorService(controller: controller, dictation: dictation)
        gestures = GestureService(controller: controller)
    }

    func start() {
        guard !started else { return }
        started = true
        dictation.start()
        translator.start()
        gestures.start()
        connection.start()
    }

    func becameActive() {
        connection.start()
        speechEngines.refreshSystem()
        dictation.refresh()
    }

    func upgradeFirmware(_ prepared: PreparedFirmware) async throws {
        guard !upgrading else { throw RingError.message(L("ui_phase_updating")) }
        upgrading = true
        connection.upgrading = true
        defer {
            upgrading = false
            connection.upgrading = false
        }
        try await controller.upgrade(bundle: prepared.bytes, trustedPublicKey: firmwarePublicKey)
    }
}

struct RingBinding: Codable, Equatable {
    var address: String
    var name: String
    var identity: String
    var autoConnect: Bool
}

/// Remembers the bound ring and keeps reconnecting to it. Port of the connection handling in
/// Connect's `ConnectService`; iOS keeps the Bluetooth connection request pending while the
/// app is suspended and wakes it when the ring comes back.
@MainActor
@Observable
final class ConnectionManager {
    private(set) var binding: RingBinding?
    @ObservationIgnored var upgrading = false

    @ObservationIgnored private let controller: RingController
    @ObservationIgnored private var connectionTask: Task<Void, Never>?
    @ObservationIgnored private var taskGeneration = 0
    @ObservationIgnored private let defaults = UserDefaults.standard
    private static let bindingKey = "ring-binding"

    init(controller: RingController) {
        self.controller = controller
        if let data = defaults.data(forKey: Self.bindingKey) {
            binding = try? JSONDecoder().decode(RingBinding.self, from: data)
        }
        if binding != nil { controller.activateBluetooth() }
    }

    /// Resumes automatic reconnection if the user left it on.
    func start() {
        if binding?.autoConnect == true { resume() }
    }

    func connect(_ candidate: RingCandidate) {
        controller.stopScan()
        replaceConnectionTask { [weak self] in
            guard let self else { return }
            do {
                try await self.controller.connect(address: candidate.address)
                let connected = self.controller.state
                guard let info = connected.info else { return }
                let saved = RingBinding(address: candidate.address, name: connected.deviceName,
                                        identity: ringIdentity(info, address: candidate.address), autoConnect: true)
                self.save(saved)
                await self.maintainConnection(saved)
            } catch {
                // The controller reports the failure in its state.
            }
        }
    }

    func resume() {
        guard var current = binding else { return }
        if connectionTask != nil && current.autoConnect { return }
        current.autoConnect = true
        save(current)
        let active = current
        replaceConnectionTask { [weak self] in await self?.maintainConnection(active) }
    }

    /// Disconnects and stops automatic reconnection (Android's "Disconnect"/"Pause auto-connect").
    func pause() {
        if var current = binding {
            current.autoConnect = false
            save(current)
        }
        replaceConnectionTask { [weak self] in try? await self?.controller.disconnect() }
    }

    func forget() {
        save(nil)
        replaceConnectionTask { [weak self] in try? await self?.controller.disconnect() }
    }

    private func save(_ value: RingBinding?) {
        binding = value
        if let value, let data = try? JSONEncoder().encode(value) {
            defaults.set(data, forKey: Self.bindingKey)
        } else {
            defaults.removeObject(forKey: Self.bindingKey)
        }
    }

    private func replaceConnectionTask(_ block: @escaping @MainActor () async -> Void) {
        let previous = connectionTask
        previous?.cancel()
        taskGeneration += 1
        let generation = taskGeneration
        connectionTask = Task { [weak self] in
            await previous?.value
            await block()
            if let self, self.taskGeneration == generation { self.connectionTask = nil }
        }
    }

    private func maintainConnection(_ binding: RingBinding) async {
        var retryDelay: UInt64 = 1_000
        while !Task.isCancelled {
            if controller.state.phase != .disconnected {
                do {
                    try await controller.waitUntil { $0.phase == .disconnected }
                } catch {
                    return
                }
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            while upgrading && !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
            if Task.isCancelled { return }
            do {
                try await controller.connect(address: binding.address, expectedIdentity: binding.identity,
                                             rememberedName: binding.name, waitForRing: true)
                retryDelay = 1_000
            } catch is CancellationError {
                return
            } catch is RingIdentityMismatch {
                var paused = binding
                paused.autoConnect = false
                save(paused)
                return
            } catch let error as RingError where error.isPermissionProblem {
                return
            } catch {
                if Task.isCancelled { return }
                try? await Task.sleep(nanoseconds: retryDelay * 1_000_000)
                retryDelay = min(retryDelay * 2, 60_000)
            }
        }
    }
}
