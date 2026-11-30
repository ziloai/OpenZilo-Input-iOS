import Foundation

/// iOS has no cross-app service binding like Android's Connect AIDL API, and a keyboard
/// extension can neither talk to Bluetooth reliably nor load a 400 MB speech model inside its
/// memory limit. The OpenZilo app therefore owns the ring connection and speech recognition,
/// and the keyboard exchanges three small documents with it through the App Group:
///
/// - `KeyboardPresence` (keyboard → app): written while the keyboard is visible, refreshed
///   every second. The app only decodes ring audio while a fresh presence for a permitted
///   (non-private) field exists.
/// - `RingStatus` (app → keyboard): connection phase and whether ring audio is ready.
/// - `DictationUpdate` (app → keyboard): progress for one keyboard session and, at the end,
///   the polished text to insert.
public enum DictationBridge {
    public static let presence = SharedDocument<KeyboardPresence>("keyboard-presence")
    public static let ringStatus = SharedDocument<RingStatus>("ring-status")
    public static let update = SharedDocument<DictationUpdate>("dictation-update")

    /// The keyboard refreshes its presence every second; anything older is treated as gone.
    public static let presenceLifetime: TimeInterval = 4
}

public struct KeyboardPresence: Codable, Equatable {
    /// A fresh random token for every time the keyboard appears.
    public var token: String
    /// Whether the focused field may receive dictation (see `permitsDictation`).
    public var permitted: Bool
    public var heartbeat: Date

    public init(token: String, permitted: Bool, heartbeat: Date = Date()) {
        self.token = token
        self.permitted = permitted
        self.heartbeat = heartbeat
    }

    public func isActive(at now: Date = Date()) -> Bool {
        permitted && now.timeIntervalSince(heartbeat) < DictationBridge.presenceLifetime && heartbeat <= now.addingTimeInterval(1)
    }
}

public struct RingStatus: Codable, Equatable {
    public enum Readiness: String, Codable {
        /// Ring audio is subscribed; holding the ring button dictates.
        case ready
        /// The app is enabling the ring's live audio.
        case preparing
        /// No ring is connected in the OpenZilo app.
        case ringDisconnected
        /// The local speech model has not been downloaded yet.
        case modelMissing
        /// Ring dictation is turned off in the OpenZilo app.
        case dictationOff
        /// The ring firmware does not offer live audio.
        case liveUnavailable
    }

    public var readiness: Readiness
    public var deviceName: String
    public var updatedAt: Date

    public init(readiness: Readiness, deviceName: String = "", updatedAt: Date = Date()) {
        self.readiness = readiness
        self.deviceName = deviceName
        self.updatedAt = updatedAt
    }
}

/// Mirrors Input's `DictationState`. Messages are keys localized by the keyboard so it can
/// follow its own language.
public struct DictationState: Codable, Equatable {
    public enum Message: String, Codable {
        case holdRing
        case listening
        case recognizing
        case inserted
        case inputRejected
        case noMatch
        case incompleteAudio
        case recognitionFailed
        case modelMissing
        case connectRingFirst
    }

    public var message: Message
    public var audioLevel: Float
    public var preview: String
    public var recording: Bool
    public var processing: Bool
    public var seconds: Int
    public var failed: Bool

    public init(_ message: Message, audioLevel: Float = 0, preview: String = "", recording: Bool = false,
                processing: Bool = false, seconds: Int = 0, failed: Bool = false) {
        self.message = message
        self.audioLevel = audioLevel
        self.preview = preview
        self.recording = recording
        self.processing = processing
        self.seconds = seconds
        self.failed = failed
    }
}

public struct DictationUpdate: Codable, Equatable {
    /// The keyboard presence token this update belongs to.
    public var token: String
    /// Increases with every update so the keyboard can ignore stale reads.
    public var sequence: Int
    public var state: DictationState
    /// Final text to insert. Present only once per recognition.
    public var result: Result?

    public struct Result: Codable, Equatable {
        public var id: String
        public var text: String

        public init(id: String = UUID().uuidString, text: String) {
            self.id = id
            self.text = text
        }
    }

    public init(token: String, sequence: Int, state: DictationState, result: Result? = nil) {
        self.token = token
        self.sequence = sequence
        self.state = state
        self.result = result
    }
}
