import Foundation
import LibOpenZilo

public enum RingError: LocalizedError, Equatable {
    case message(String)
    case disconnected
    case bluetoothOff
    case bluetoothUnauthorized
    case bluetoothUnsupported

    public var errorDescription: String? {
        switch self {
        case .message(let text): return text
        case .disconnected: return "Ring disconnected"
        case .bluetoothOff: return "Turn on Bluetooth before using the ring"
        case .bluetoothUnauthorized: return "Allow Bluetooth access for OpenZilo in Settings"
        case .bluetoothUnsupported: return "This device does not support Bluetooth Low Energy"
        }
    }

    /// Permission problems stop automatic reconnection (Android's `SecurityException`).
    public var isPermissionProblem: Bool { self == .bluetoothUnauthorized || self == .bluetoothUnsupported }
}

/// A request the ring or the protocol engine rejected (Connect's `RingRequestException`).
public struct RingRequestError: LocalizedError {
    public let message: String
    public let code: ErrorCode
    public let recovery: Recovery
    public let deviceCode: Int?

    public init(_ message: String, code: ErrorCode, recovery: Recovery, deviceCode: Int? = nil) {
        self.message = message
        self.code = code
        self.recovery = recovery
        self.deviceCode = deviceCode
    }

    public var errorDescription: String? { message }
}

public struct RingIdentityMismatch: LocalizedError {
    public init() {}
    public var errorDescription: String? { "The connected ring does not match the saved binding" }
}

public struct FirmwareUpdateError: LocalizedError {
    public let installationStarted: Bool
    public let underlying: Error

    public init(installationStarted: Bool, underlying: Error) {
        self.installationStarted = installationStarted
        self.underlying = underlying
    }

    public var errorDescription: String? { underlying.localizedDescription }
}
