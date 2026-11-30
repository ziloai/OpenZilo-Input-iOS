import Foundation

/// An editing action the OpenZilo keyboard performs when the ring button is pressed or a motion
/// gesture is recognized. The app decides which action; the keyboard performs it on the focused
/// field, since only the keyboard can edit text.
public enum KeyboardAction: String, Codable, CaseIterable, Sendable {
    case none
    /// Inserts a line break. Most chat apps send the message on return.
    case enter
    /// Removes the last dictated text if it is still right before the cursor.
    case undoDictation
    case deleteBackward
    /// Deletes back to the previous space or punctuation mark.
    case deleteToBoundary
    case space
    case comma
    case period
    case question
    case exclamation
    case cursorLeft
    case cursorRight
    case nextKeyboard
    case dismissKeyboard
    /// Inserts user-defined text.
    case snippet
}

/// What the app tells the keyboard about a ring button press or gesture.
public struct RingControlUpdate: Codable, Equatable {
    public enum Phase: String, Codable {
        /// IMU capture started: the user should move now.
        case armed
        /// Perform `action`.
        case recognized
        /// Movement captured but it matched no gesture well enough.
        case rejected
        case noMovement
        /// The ring could not start motion capture.
        case unavailable
    }

    /// Unique per update; the keyboard performs `action` at most once per id.
    public var id: String
    /// The keyboard presence token this update is for.
    public var token: String
    public var phase: Phase
    /// The gesture's name, or empty for a button press (the keyboard names those itself).
    public var label: String
    public var button: Button?
    public var action: KeyboardAction
    /// Text for `.snippet`.
    public var text: String
    public var createdAt: Date

    public enum Button: String, Codable {
        case single
        case double
    }

    public init(id: String = UUID().uuidString, token: String, phase: Phase, label: String = "",
                button: Button? = nil, action: KeyboardAction = .none, text: String = "", createdAt: Date = Date()) {
        self.id = id
        self.token = token
        self.phase = phase
        self.label = label
        self.button = button
        self.action = action
        self.text = text
        self.createdAt = createdAt
    }

    /// Updates older than this are ignored, so a keyboard that reappears later does not replay
    /// an old action.
    public static let lifetime: TimeInterval = 5

    public func isFresh(at now: Date = Date()) -> Bool {
        now.timeIntervalSince(createdAt) < Self.lifetime && createdAt <= now.addingTimeInterval(1)
    }
}

extension DictationBridge {
    /// Ring button presses and gestures (app → keyboard).
    public static let ringControl = SharedDocument<RingControlUpdate>("ring-control")
}

extension DarwinNotification {
    public static let ringControlChanged = "com.openzilo.connect.ring-control-changed"
}

/// Deletes back to the previous boundary: trailing spaces first, then characters up to (not
/// including) the previous space or punctuation mark; at least one character. Returns how many
/// characters to delete from `before` (the text before the cursor).
public func charactersToBoundary(before: String) -> Int {
    let boundaries = CharacterSet.whitespacesAndNewlines.union(.punctuationCharacters)
    func isBoundary(_ character: Character) -> Bool {
        character.unicodeScalars.allSatisfy { boundaries.contains($0) }
    }
    var count = 0
    var characters = Array(before)
    // Boundary characters right before the cursor go first (e.g. "，" or trailing spaces).
    while let last = characters.last, isBoundary(last) {
        characters.removeLast()
        count += 1
    }
    if count > 0 { return count }
    while let last = characters.last, !isBoundary(last) {
        characters.removeLast()
        count += 1
    }
    return max(count, before.isEmpty ? 0 : 1)
}
