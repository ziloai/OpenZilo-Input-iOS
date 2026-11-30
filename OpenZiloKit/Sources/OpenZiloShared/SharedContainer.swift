import Foundation

/// The App Group shared by the OpenZilo app and the OpenZilo keyboard extension.
///
/// The identifier comes from the `OpenZiloAppGroup` Info.plist key, which both targets set
/// from the `OPENZILO_APP_GROUP` build setting, so the app and the extension always agree.
public enum SharedContainer {
    public static var groupIdentifier: String? {
        guard let value = Bundle.main.object(forInfoDictionaryKey: "OpenZiloAppGroup") as? String,
              !value.isEmpty, !value.hasPrefix("$(") else { return nil }
        return value
    }

    /// The shared directory, or `nil` when the App Group is unavailable. A keyboard without
    /// Full Access cannot open the shared container.
    public static var directory: URL? {
        guard let group = groupIdentifier,
              let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { return nil }
        let directory = root.appendingPathComponent("Dictation", isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            return directory
        } catch {
            return nil
        }
    }
}

/// A small JSON document in the shared container. Writes are atomic (write + rename), so a
/// reader in the other process sees either the previous or the new value, never a mix.
public struct SharedDocument<Value: Codable> {
    public let name: String

    public init(_ name: String) { self.name = name }

    private var url: URL? { SharedContainer.directory?.appendingPathComponent("\(name).json") }

    public func read() -> Value? {
        guard let url, let data = try? Data(contentsOf: url) else { return nil }
        return try? Self.decoder.decode(Value.self, from: data)
    }

    @discardableResult
    public func write(_ value: Value) -> Bool {
        guard let url, let data = try? Self.encoder.encode(value) else { return false }
        do {
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch {
            return false
        }
    }

    public func remove() {
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
    }

    private static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        return encoder
    }

    private static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .millisecondsSince1970
        return decoder
    }
}

/// Cross-process signals. Darwin notifications carry no payload; receivers re-read the
/// corresponding `SharedDocument`.
public enum DarwinNotification {
    public static let keyboardChanged = "com.openzilo.connect.keyboard-changed"
    public static let dictationChanged = "com.openzilo.connect.dictation-changed"
    public static let ringChanged = "com.openzilo.connect.ring-changed"

    public static func post(_ name: String) {
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(name as CFString), nil, nil, true
        )
    }

    /// Observes one Darwin notification until deallocated. The handler runs on the main queue.
    public final class Observer {
        private let handler: () -> Void
        private let name: String

        public init(_ name: String, handler: @escaping () -> Void) {
            self.name = name
            self.handler = handler
            CFNotificationCenterAddObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                Unmanaged.passUnretained(self).toOpaque(),
                { _, observer, _, _, _ in
                    guard let observer else { return }
                    let target = Unmanaged<Observer>.fromOpaque(observer).takeUnretainedValue()
                    DispatchQueue.main.async { target.handler() }
                },
                name as CFString, nil, .deliverImmediately
            )
        }

        deinit {
            CFNotificationCenterRemoveObserver(
                CFNotificationCenterGetDarwinNotifyCenter(),
                Unmanaged.passUnretained(self).toOpaque(),
                CFNotificationName(name as CFString), nil
            )
        }
    }
}
