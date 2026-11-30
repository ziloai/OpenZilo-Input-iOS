import OpenZiloCore
import OpenZiloGesture
import OpenZiloShared
import SwiftUI

/// Localized name of a keyboard action.
func actionTitle(_ action: KeyboardAction) -> String {
    L("keyboard_action_\(action.rawValue)")
}

/// Ring button and gesture bindings for the keyboard.
@MainActor
struct GestureSettingsView: View {
    let model: AppModel
    @State private var newName = ""
    @State private var naming = false
    @State private var testResult: String?
    @State private var testing = false

    private var service: GestureService { model.gestures }

    var body: some View {
        let settings = service.settings
        Form {
            Section {
                ActionPicker(title: L("gesture_single_press"), binding: settings.singlePress) { service.setSinglePress($0) }
                ActionPicker(title: L("gesture_double_press"), binding: settings.doublePress) { service.setDoublePress($0) }
                    .disabled(service.hasTrainedGestures)
            } header: {
                Text(L("gesture_buttons"))
            } footer: {
                Text(L(service.hasTrainedGestures ? "gesture_double_press_gestures" : "gesture_buttons_footer"))
            }

            Section {
                ForEach(settings.gestures) { gesture in
                    NavigationLink {
                        GestureDetailView(model: model, gestureId: gesture.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(gesture.name)
                            Text(L("gesture_row_detail", actionTitle(gesture.action), service.samples(for: gesture)))
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { offsets in
                    for index in offsets { service.deleteGesture(settings.gestures[index]) }
                }
                Button {
                    newName = ""
                    naming = true
                } label: {
                    Label(L("gesture_add"), systemImage: "plus")
                }
            } header: {
                Text(L("gesture_list"))
            } footer: {
                Text(L("gesture_list_footer"))
            }

            if let quality = service.quality {
                Section(L("gesture_quality")) {
                    LabeledContent(L("gesture_quality_accuracy"), value: "\(Int((quality.accuracy * 100).rounded()))%")
                    ForEach(quality.confusions, id: \.self) { pair in
                        Text(L("gesture_confused", service.gestureName(pair.a) ?? "?", service.gestureName(pair.b) ?? "?"))
                            .font(.footnote)
                            .foregroundStyle(.orange)
                    }
                }
            }

            if service.hasTrainedGestures {
                Section {
                    Button {
                        runTest()
                    } label: {
                        HStack {
                            Text(L("gesture_test"))
                            Spacer()
                            if testing { CaptureStatus(state: service.captureState) }
                        }
                    }
                    .disabled(testing || model.controller.state.phase != .connected)
                    if let testResult {
                        Text(testResult).font(.callout)
                    }
                } footer: {
                    Text(L("gesture_test_footer"))
                }
            }
        }
        .navigationTitle(L("gesture_title"))
        .alert(L("gesture_add"), isPresented: $naming) {
            TextField(L("gesture_name_placeholder"), text: $newName)
            Button(L("ui_cancel"), role: .cancel) {}
            Button(L("gesture_create")) {
                let name = newName.trimmingCharacters(in: .whitespacesAndNewlines)
                if !name.isEmpty { service.addGesture(named: name) }
            }
        }
    }

    private func runTest() {
        testing = true
        testResult = nil
        Task {
            defer { testing = false }
            do {
                let result = try await service.test()
                if let id = result.gestureId {
                    testResult = L("gesture_test_match", service.gestureName(id) ?? "?", result.distance, result.threshold)
                } else {
                    testResult = L("gesture_test_no_match", service.gestureName(result.bestId) ?? "?", result.distance, result.threshold)
                }
            } catch {
                testResult = error.localizedDescription
            }
        }
    }
}

/// Recording examples of one gesture and choosing its action.
@MainActor
private struct GestureDetailView: View {
    let model: AppModel
    let gestureId: UUID
    @State private var message: String?
    @State private var recording = false

    private var service: GestureService { model.gestures }

    var body: some View {
        if let gesture = service.settings.gestures.first(where: { $0.id == gestureId }) {
            let count = service.samples(for: gesture)
            Form {
                Section {
                    TextField(L("gesture_name_placeholder"), text: Binding(
                        get: { gesture.name },
                        set: { value in
                            var changed = gesture
                            changed.name = value
                            service.updateGesture(changed)
                        }
                    ))
                    ActionPicker(title: L("gesture_action"), binding: ButtonBinding(action: gesture.action, snippet: gesture.snippet)) { binding in
                        var changed = gesture
                        changed.action = binding.action
                        changed.snippet = binding.snippet
                        service.updateGesture(changed)
                    }
                }

                Section {
                    LabeledContent(L("gesture_samples"), value: "\(count) / \(GestureService.samplesPerGesture)")
                    Button {
                        record(gesture)
                    } label: {
                        HStack {
                            Text(L(count == 0 ? "gesture_record_first" : "gesture_record_more"))
                            Spacer()
                            if recording { CaptureStatus(state: service.captureState) }
                        }
                    }
                    .disabled(recording || model.controller.state.phase != .connected)
                    if let message {
                        Text(message).font(.footnote)
                    }
                    if count > 0 {
                        Button(L("gesture_clear_samples"), role: .destructive) { service.clearSamples(of: gesture) }
                    }
                } header: {
                    Text(L("gesture_training"))
                } footer: {
                    Text(L(model.controller.state.phase == .connected ? "gesture_training_footer" : "connect_ring_first"))
                }
            }
            .navigationTitle(gesture.name)
        } else {
            Text(L("gesture_deleted"))
        }
    }

    private func record(_ gesture: RingGesture) {
        recording = true
        message = nil
        Task {
            defer { recording = false }
            do {
                try await service.recordSample(for: gesture)
                let count = service.samples(for: gesture)
                message = count >= GestureService.samplesPerGesture ? L("gesture_record_done") : L("gesture_record_saved", count)
            } catch {
                message = error.localizedDescription
            }
        }
    }
}

/// Shows what the capture is doing: get ready, move now, processing.
private struct CaptureStatus: View {
    let state: GestureService.CaptureState

    var body: some View {
        switch state {
        case .idle, .starting:
            ProgressView()
        case .recording:
            Text(L("gesture_move_now")).font(.headline).foregroundStyle(.green)
        case .processing:
            ProgressView()
        }
    }
}

/// Picks a keyboard action, with a text field for the snippet.
private struct ActionPicker: View {
    let title: String
    let binding: ButtonBinding
    let onChange: (ButtonBinding) -> Void

    var body: some View {
        Picker(title, selection: Binding(get: { binding.action }, set: { onChange(ButtonBinding(action: $0, snippet: binding.snippet)) })) {
            ForEach(KeyboardAction.allCases, id: \.self) { action in
                Text(actionTitle(action)).tag(action)
            }
        }
        if binding.action == .snippet {
            TextField(L("keyboard_action_snippet_placeholder"), text: Binding(
                get: { binding.snippet },
                set: { onChange(ButtonBinding(action: .snippet, snippet: $0)) }
            ))
        }
    }
}
