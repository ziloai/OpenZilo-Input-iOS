import Observation
import OpenZiloShared
import SwiftUI

struct KeyboardActions {
    var nextKeyboard: () -> Void = {}
    var undo: () -> Void = {}
    var space: () -> Void = {}
    var delete: () -> Void = {}
    var enter: () -> Void = {}
    var retry: () -> Void = {}
}

/// Localized keyboard texts. The keyboard localizes on its own so it follows its own language.
enum KeyboardText {
    static var allowFullAccess: String { K("allow_full_access") }
    static var privateField: String { K("private_field") }
    static var holdRing: String { K("hold_ring") }
    static var preparing: String { K("preparing_live") }
    static var modelMissing: String { K("local_unavailable") }
    static var dictationOff: String { K("dictation_off") }
    static var liveUnavailable: String { K("live_unavailable") }
    static var connectRing: String { K("connect_ring_first") }

    static var gestureArmed: String { K("gesture_armed") }
    static var gestureRejected: String { K("gesture_rejected") }
    static var gestureNoMovement: String { K("gesture_no_movement") }
    static var gestureUnavailable: String { K("gesture_unavailable") }

    static func button(_ button: RingControlUpdate.Button?) -> String {
        button == .double ? K("ring_double_press") : K("ring_single_press")
    }

    static func action(_ action: KeyboardAction) -> String {
        K("keyboard_action_\(action.rawValue)")
    }

    static func message(_ message: DictationState.Message) -> String {
        switch message {
        case .holdRing: return K("hold_ring")
        case .listening: return K("listening")
        case .recognizing: return K("recognizing")
        case .inserted: return K("inserted")
        case .inputRejected: return K("input_rejected")
        case .noMatch: return K("speech_no_match")
        case .incompleteAudio: return K("incomplete_audio")
        case .recognitionFailed: return K("speech_failed")
        case .modelMissing: return K("local_unavailable")
        case .connectRingFirst: return K("connect_ring_first")
        }
    }
}

func K(_ key: String) -> String {
    NSLocalizedString(key, comment: "")
}

@MainActor
@Observable
final class KeyboardModel {
    var message = ""
    var failed = false
    var recording = false
    var processing = false
    var audioLevel: Float = 0
    var preview = ""
    var seconds = 0
    var canUndo = false
    var showsNextKeyboard = true
    @ObservationIgnored var actions = KeyboardActions()

    var canEdit: Bool { !recording && !processing }

    func show(_ text: String, failed: Bool = false) {
        message = text
        self.failed = failed
        recording = false
        processing = false
        audioLevel = 0
        preview = ""
        seconds = 0
    }

    func show(_ state: DictationState) {
        message = state.recording && state.seconds > 0
            ? "\(KeyboardText.message(state.message)) · \(String(format: K("recording_duration"), state.seconds))"
            : KeyboardText.message(state.message)
        failed = state.failed
        recording = state.recording
        processing = state.processing
        audioLevel = state.audioLevel
        preview = state.preview
        seconds = state.seconds
    }
}

@MainActor
struct KeyboardView: View {
    let model: KeyboardModel

    var body: some View {
        VStack(spacing: 8) {
            HStack(spacing: 8) {
                Text(model.message)
                    .font(.subheadline)
                    .foregroundStyle(model.failed ? Color.red : Color.primary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityAddTraits(.updatesFrequently)
                if model.recording {
                    AudioWave(level: model.audioLevel)
                        .frame(width: 64, height: 24)
                } else if model.failed {
                    Button(K("retry")) { model.actions.retry() }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
            }
            .padding(.horizontal, 16)
            .frame(minHeight: 44)

            Group {
                if model.processing {
                    ProgressView().progressViewStyle(.linear)
                } else {
                    Text(model.preview.isEmpty ? " " : model.preview)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 16)
            .frame(height: 40)

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                if model.showsNextKeyboard {
                    KeyButton(systemImage: "globe", label: K("switch_keyboard"), action: model.actions.nextKeyboard)
                        .frame(width: 48)
                }
                KeyButton(systemImage: "arrow.uturn.backward", label: K("undo"), action: model.actions.undo)
                    .disabled(!model.canEdit || !model.canUndo)
                KeyButton(title: K("space"), label: K("space"), action: model.actions.space)
                    .frame(maxWidth: .infinity)
                    .layoutPriority(1)
                    .disabled(!model.canEdit)
                KeyButton(systemImage: "delete.left", label: K("delete"), action: model.actions.delete)
                    .disabled(!model.canEdit)
                KeyButton(systemImage: "return", label: K("enter_key"), action: model.actions.enter)
                    .disabled(!model.canEdit)
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 6)
            .frame(height: 52)
        }
        .padding(.top, 8)
    }
}

private struct KeyButton: View {
    var systemImage: String?
    var title: String?
    let label: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    init(systemImage: String, label: String, action: @escaping () -> Void) {
        self.systemImage = systemImage
        self.label = label
        self.action = action
    }

    init(title: String, label: String, action: @escaping () -> Void) {
        self.title = title
        self.label = label
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Group {
                if let systemImage {
                    Image(systemName: systemImage).font(.system(size: 18, weight: .regular))
                } else if let title {
                    Text(title).font(.body)
                }
            }
            .frame(minWidth: 44, maxWidth: .infinity, maxHeight: .infinity)
            .foregroundStyle(isEnabled ? Color.primary : Color.secondary)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color(uiColor: .secondarySystemBackground))
                    .shadow(color: .black.opacity(0.25), radius: 0, x: 0, y: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }
}

/// Animated sine wave scaled by the ring audio level (Input's `AudioWave`).
private struct AudioWave: View {
    let level: Float

    var body: some View {
        Canvas { context, size in
            let center = size.height / 2
            var path = Path()
            for step in 0...48 {
                let t = Double(step) / 48
                let envelope = sin(Double.pi * t)
                let offset = sin(6 * Double.pi * t) * envelope * Double(level) * center * 0.8
                let point = CGPoint(x: size.width * t, y: center + offset)
                if step == 0 { path.move(to: point) } else { path.addLine(to: point) }
            }
            context.stroke(path, with: .foreground, style: StrokeStyle(lineWidth: 2, lineCap: .round))
        }
        .foregroundStyle(.tint)
        .animation(.easeOut(duration: 0.1), value: level)
        .accessibilityHidden(true)
    }
}
