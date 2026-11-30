import OpenZiloShared
import SwiftUI
import UIKit

/// The OpenZilo keyboard. Port of Input's `RingInputMethodService`: it shows ring dictation
/// progress, inserts the recognized text and offers basic editing keys. Bluetooth and speech
/// recognition run in the OpenZilo app (see `DictationBridge`).
@objc(KeyboardViewController)
final class KeyboardViewController: UIInputViewController {
    private let model = KeyboardModel()
    private var token = UUID().uuidString
    private var permitted = false
    private var visible = false
    private var lastSequence = -1
    private var consumedResults = Set<String>()
    private var lastInserted: String?
    private var activeState: DictationState?
    private var ringStatus: RingStatus?
    private var heartbeat: Timer?
    private var poll: Timer?
    private var observers: [DarwinNotification.Observer] = []
    private var consumedControls = Set<String>()
    /// A ring button or gesture message shown briefly instead of the normal status.
    private var controlNotice: (text: String, failed: Bool, until: Date)?

    override func viewDidLoad() {
        super.viewDidLoad()
        model.actions = KeyboardActions(
            nextKeyboard: { [weak self] in self?.advanceToNextInputMode() },
            undo: { [weak self] in self?.undo() },
            space: { [weak self] in self?.type(" ") },
            delete: { [weak self] in self?.deleteBackward() },
            enter: { [weak self] in self?.type("\n") },
            retry: { [weak self] in self?.restartSession() }
        )
        let host = UIHostingController(rootView: KeyboardView(model: model))
        host.view.backgroundColor = .clear
        host.view.translatesAutoresizingMaskIntoConstraints = false
        addChild(host)
        view.addSubview(host.view)
        NSLayoutConstraint.activate([
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.topAnchor.constraint(equalTo: view.topAnchor),
            host.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        host.didMove(toParent: self)
        let height = view.heightAnchor.constraint(equalToConstant: 236)
        height.priority = UILayoutPriority(999)
        height.isActive = true
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        visible = true
        model.showsNextKeyboard = needsInputModeSwitchKey
        observers = [
            DarwinNotification.Observer(DarwinNotification.dictationChanged) { [weak self] in self?.readUpdate() },
            DarwinNotification.Observer(DarwinNotification.ringChanged) { [weak self] in self?.readRingStatus() },
            DarwinNotification.Observer(DarwinNotification.ringControlChanged) { [weak self] in self?.readRingControl() },
        ]
        heartbeat = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.writePresence(notify: false) }
        }
        poll = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.readUpdate()
                self?.readRingStatus()
                self?.readRingControl()
            }
        }
        restartSession()
    }

    override func viewWillDisappear(_ animated: Bool) {
        visible = false
        heartbeat?.invalidate()
        poll?.invalidate()
        heartbeat = nil
        poll = nil
        observers = []
        if hasFullAccess {
            DictationBridge.presence.remove()
            DarwinNotification.post(DarwinNotification.keyboardChanged)
        }
        activeState = nil
        lastInserted = nil
        model.canUndo = false
        super.viewWillDisappear(animated)
    }

    override func textDidChange(_ textInput: UITextInput?) {
        super.textDidChange(textInput)
        evaluateField()
    }

    // MARK: Session

    /// Starts a fresh session token so stale results from earlier sessions are never inserted.
    private func restartSession() {
        token = UUID().uuidString
        lastSequence = -1
        consumedResults.removeAll()
        activeState = nil
        evaluateField(force: true)
        readRingStatus()
    }

    private func evaluateField(force: Bool = false) {
        let proxy = textDocumentProxy
        let contentType: UITextContentType? = proxy.textContentType ?? nil
        let allowed = permitsDictation(
            hasFocusedField: true,
            isSecureTextEntry: proxy.isSecureTextEntry ?? false,
            isPrivateContentType: isPrivateTextContentType(contentType)
        )
        let changed = allowed != permitted
        permitted = allowed
        if changed || force { writePresence(notify: true) }
        render()
    }

    private func writePresence(notify: Bool) {
        guard visible, hasFullAccess else { return }
        DictationBridge.presence.write(KeyboardPresence(token: token, permitted: permitted))
        if notify { DarwinNotification.post(DarwinNotification.keyboardChanged) }
    }

    private func readRingStatus() {
        guard hasFullAccess else { return }
        let status = DictationBridge.ringStatus.read()
        guard status != ringStatus else { return }
        ringStatus = status
        render()
    }

    private func readUpdate() {
        guard visible, hasFullAccess, let update = DictationBridge.update.read(),
              update.token == token, update.sequence > lastSequence else { return }
        lastSequence = update.sequence
        activeState = update.state
        if let result = update.result, !consumedResults.contains(result.id) {
            consumedResults.insert(result.id)
            if permitted {
                textDocumentProxy.insertText(result.text)
                lastInserted = result.text
            } else {
                activeState = DictationState(.inputRejected, failed: true)
            }
        }
        render()
    }

    // MARK: Rendering

    private func render() {
        model.canUndo = lastInserted != nil
        if !hasFullAccess {
            model.show(KeyboardText.allowFullAccess, failed: true)
            return
        }
        if !permitted {
            model.show(KeyboardText.privateField)
            return
        }
        if let notice = controlNotice {
            if notice.until > Date(), activeState?.recording != true, activeState?.processing != true {
                model.show(notice.text, failed: notice.failed)
                return
            }
            controlNotice = nil
        }
        if let state = activeState, state.message != .holdRing {
            model.show(state)
            return
        }
        switch ringStatus?.readiness {
        case .ready?: model.show(KeyboardText.holdRing)
        case .preparing?: model.show(KeyboardText.preparing)
        case .modelMissing?: model.show(KeyboardText.modelMissing, failed: true)
        case .dictationOff?: model.show(KeyboardText.dictationOff)
        case .liveUnavailable?: model.show(KeyboardText.liveUnavailable, failed: true)
        case .ringDisconnected?, nil: model.show(KeyboardText.connectRing)
        }
    }

    // MARK: Ring button and gestures

    private func readRingControl() {
        guard visible, hasFullAccess, permitted, let update = DictationBridge.ringControl.read(),
              update.token == token, update.isFresh(), !consumedControls.contains(update.id) else { return }
        consumedControls.insert(update.id)
        let name = update.label.isEmpty ? KeyboardText.button(update.button) : update.label
        switch update.phase {
        case .armed:
            showNotice(KeyboardText.gestureArmed, duration: 3)
        case .recognized:
            perform(update.action, text: update.text)
            showNotice(update.action == .none ? name : "\(name) · \(KeyboardText.action(update.action))", duration: 1.5)
        case .rejected:
            showNotice(KeyboardText.gestureRejected, failed: true, duration: 2)
        case .noMovement:
            showNotice(KeyboardText.gestureNoMovement, failed: true, duration: 2)
        case .unavailable:
            showNotice(KeyboardText.gestureUnavailable, failed: true, duration: 2.5)
        }
    }

    private func showNotice(_ text: String, failed: Bool = false, duration: TimeInterval) {
        let until = Date().addingTimeInterval(duration)
        controlNotice = (text, failed, until)
        render()
        DispatchQueue.main.asyncAfter(deadline: .now() + duration + 0.05) { [weak self] in
            MainActor.assumeIsolated { self?.render() }
        }
    }

    private func perform(_ action: KeyboardAction, text: String) {
        switch action {
        case .none: return
        case .enter: type("\n")
        case .undoDictation: undo()
        case .deleteBackward: deleteBackward()
        case .deleteToBoundary:
            let count = charactersToBoundary(before: textDocumentProxy.documentContextBeforeInput ?? "")
            for _ in 0..<count { textDocumentProxy.deleteBackward() }
            clearUndo()
        case .space: type(" ")
        case .comma: type("，")
        case .period: type("。")
        case .question: type("？")
        case .exclamation: type("！")
        case .cursorLeft:
            textDocumentProxy.adjustTextPosition(byCharacterOffset: -1)
            clearUndo()
        case .cursorRight:
            textDocumentProxy.adjustTextPosition(byCharacterOffset: 1)
            clearUndo()
        case .nextKeyboard: advanceToNextInputMode()
        case .dismissKeyboard: dismissKeyboard()
        case .snippet:
            if !text.isEmpty { type(text) }
        }
    }

    // MARK: Editing keys

    private func type(_ text: String) {
        textDocumentProxy.insertText(text)
        clearUndo()
    }

    private func deleteBackward() {
        textDocumentProxy.deleteBackward()
        clearUndo()
    }

    /// Removes the last inserted dictation if it is still right before the cursor.
    private func undo() {
        defer { clearUndo() }
        guard let text = lastInserted,
              let before = textDocumentProxy.documentContextBeforeInput, before.hasSuffix(text) else { return }
        for _ in text { textDocumentProxy.deleteBackward() }
    }

    private func clearUndo() {
        lastInserted = nil
        model.canUndo = false
    }
}
