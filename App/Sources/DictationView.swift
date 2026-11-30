import OpenZiloShared
import OpenZiloSpeech
import SwiftUI
import UIKit

/// Port of OpenZilo Input's setup screen and speech model settings.
@MainActor
struct DictationView: View {
    let model: AppModel
    @State private var text = ""
    @State private var password = ""
    @Environment(\.openURL) private var openURL

    var body: some View {
        let dictation = model.dictation
        let engines = model.speechEngines
        NavigationStack {
            Form {
                Section {
                    Text(L("setup")).font(.headline)
                    Text(L("usage")).font(.subheadline)
                }

                Section {
                    Text(L("keyboard_steps")).font(.subheadline)
                    Button(L("open_settings")) { openSettings() }
                } header: {
                    Text(L("keyboard_setup"))
                } footer: {
                    Text(L("full_access_explanation"))
                }

                Section {
                    Toggle(L("ring_dictation"), isOn: Binding(get: { dictation.enabled }, set: { dictation.setEnabled($0) }))
                    LabeledContent(L("dictation_status"), value: L(readinessKey(dictation.readiness, engine: engines.engine)))
                } footer: {
                    Text(L("ring_dictation_footer"))
                }

                Section {
                    NavigationLink(L("gesture_title")) { GestureSettingsView(model: model) }
                } footer: {
                    Text(L("gesture_entry_footer"))
                }

                Section {
                    if SpeechEngineSettings.systemAvailable {
                        Picker(L("speech_engine"), selection: Binding(get: { engines.engine }, set: { engines.setEngine($0) })) {
                            Text(L("speech_engine_local")).tag(SpeechEngineKind.local)
                            Text(L("speech_engine_system")).tag(SpeechEngineKind.system)
                        }
                    }
                    if engines.engine == .system {
                        SystemSpeechSection(engines: engines)
                    } else {
                        SpeechModelSection(models: model.speechModels)
                    }
                } header: {
                    Text(L("recognition"))
                } footer: {
                    Text(L(engines.engine == .system ? "system_speech_description" : "local_description"))
                }

                Section {
                    TextField(L("test_field"), text: $text, axis: .vertical)
                        .lineLimit(3...6)
                    SecureField(L("password_test"), text: $password)
                } header: {
                    Text(L("test_input"))
                } footer: {
                    Text(L("privacy"))
                }

                Section {
                    Button(L("ui_app_language")) { openSettings() }
                    NavigationLink(L("licenses")) { LicensesView() }
                } footer: {
                    Text(L("ui_app_language_footer"))
                }
            }
            .navigationTitle(L("ui_tab_dictation"))
        }
    }

    private func openSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
    }

    private func readinessKey(_ readiness: RingStatus.Readiness, engine: SpeechEngineKind) -> String {
        switch readiness {
        case .ready: return "hold_ring"
        case .preparing: return "preparing_live"
        case .ringDisconnected: return "connect_ring_first"
        case .modelMissing: return engine == .system ? "system_speech_unavailable" : "local_unavailable"
        case .dictationOff: return "dictation_off"
        case .liveUnavailable: return "live_unavailable"
        }
    }
}

@MainActor
private struct SpeechModelSection: View {
    let models: SpeechModels
    @Environment(\.openURL) private var openURL

    var body: some View {
        let state = models.state
        VStack(alignment: .leading, spacing: 10) {
            Text(L("speech_model_name")).font(.headline)
            Text(L("speech_model_languages")).font(.subheadline)
            Text(L(statusKey(state.stage)))
                .foregroundStyle(state.stage == .failed ? Color.red : Color.primary)
            switch state.stage {
            case .checking, .verifying:
                ProgressView().progressViewStyle(.linear)
            case .downloading:
                ProgressView(value: state.total > 0 ? min(Double(state.downloaded) / Double(state.total), 1) : 0)
                Text(L("speech_model_progress", Double(state.downloaded) / 1_048_576, Double(state.total) / 1_048_576))
                    .font(.footnote.monospacedDigit())
            case .ready:
                Text(L("speech_acceleration_cpu", currentSpeechThreads())).font(.footnote)
            case .failed:
                Text(L("speech_model_retry_detail")).font(.footnote)
            case .missing:
                EmptyView()
            }
            if state.stage == .missing || state.stage == .failed {
                Text(L("speech_model_size", Int((models.missingBytes + 1_048_575) / 1_048_576))).font(.footnote)
            }
            Text(L("speech_model_privacy")).font(.footnote).foregroundStyle(.secondary)
            HStack {
                Button(L("speech_model_license")) { openURL(senseVoiceLicenseURL) }
                    .buttonStyle(.borderless)
                Spacer()
                switch state.stage {
                case .downloading, .verifying:
                    Button(L("ui_cancel")) { models.cancelDownload() }
                        .buttonStyle(.bordered)
                case .missing, .failed:
                    Button(L(state.stage == .failed ? "speech_model_retry" : "speech_model_download")) { models.download() }
                        .buttonStyle(.borderedProminent)
                case .checking, .ready:
                    EmptyView()
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func statusKey(_ stage: SpeechModelState.Stage) -> String {
        switch stage {
        case .checking: return "speech_model_checking"
        case .downloading: return "speech_model_downloading"
        case .verifying: return "speech_model_verifying"
        case .ready: return "speech_model_ready"
        case .failed: return "speech_model_failed"
        case .missing: return "speech_model_missing"
        }
    }
}

/// Status and download of Apple's on-device model for the chosen language.
@MainActor
private struct SystemSpeechSection: View {
    let engines: SpeechEngineSettings

    var body: some View {
        let stage = engines.systemStage
        VStack(alignment: .leading, spacing: 10) {
            Picker(L("system_speech_language"), selection: Binding(get: { engines.language }, set: { engines.setLanguage($0) })) {
                ForEach(SystemSpeechLanguage.allCases) { language in
                    Text(L(language.titleKey)).tag(language)
                }
            }
            Text(L(statusKey(stage)))
                .foregroundStyle(stage == .failed || stage == .unsupported ? Color.red : Color.primary)
            switch stage {
            case .checking:
                ProgressView().progressViewStyle(.linear)
            case .downloading:
                ProgressView(value: engines.downloadProgress)
            default:
                EmptyView()
            }
            if !engines.systemDetail.isEmpty {
                Text(engines.systemDetail).font(.footnote).foregroundStyle(.secondary)
            }
            if stage == .notInstalled || stage == .failed {
                HStack {
                    Spacer()
                    Button(L(stage == .failed ? "speech_model_retry" : "system_speech_download")) { engines.downloadSystemModel() }
                        .buttonStyle(.borderedProminent)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func statusKey(_ stage: SpeechEngineSettings.SystemStage) -> String {
        switch stage {
        case .checking: return "speech_model_checking"
        case .unsupported: return "system_speech_unsupported"
        case .notInstalled: return "system_speech_not_installed"
        case .downloading: return "speech_model_downloading"
        case .ready: return "speech_model_ready"
        case .failed: return "speech_model_failed"
        }
    }
}

@MainActor
struct LicensesView: View {
    private struct Document: Identifiable {
        let title: String
        let resource: String
        var id: String { resource }
    }

    private let documents = [
        Document(title: "NOTICE", resource: "NOTICE"),
        Document(title: "Mozilla Public License 2.0", resource: "MPL-2.0"),
        Document(title: "Apache License 2.0", resource: "Apache-2.0"),
    ]

    var body: some View {
        List(documents) { document in
            let title = document.title
            NavigationLink(title) {
                ScrollView {
                    Text(Self.load(document.resource))
                        .font(.system(.footnote, design: .monospaced))
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding()
                        .textSelection(.enabled)
                }
                .navigationTitle(title)
                .navigationBarTitleDisplayMode(.inline)
            }
        }
        .navigationTitle(L("licenses"))
    }

    private static func load(_ resource: String) -> String {
        guard let url = Bundle.main.url(forResource: resource, withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return text
    }
}
