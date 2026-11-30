import OpenZiloCore
import SwiftUI

/// Port of Connect's "Firmware" tab.
@MainActor
struct FirmwareView: View {
    let model: AppModel
    @State private var installCandidate: PreparedFirmware?
    @State private var firmwareNotice: String?
    @State private var notesRelease: FirmwareRelease?

    private var catalog: FirmwareCatalog { model.firmware }

    var body: some View {
        let ring = model.controller.state
        let state = catalog.state
        let upgrading = model.upgrading
        let busy = upgrading || [.connecting, .upgrading, .reconnecting].contains(ring.phase)
        let active = upgrading || ring.phase == .upgrading || ring.phase == .reconnecting
        let current = ring.info?.firmwareVersion
        NavigationStack {
            List {
                if active || state.downloading || firmwareNotice != nil {
                    statusSection(ring: ring, state: state, active: active)
                }

                Section {
                    HStack(spacing: 12) {
                        Image(systemName: "cpu")
                            .font(.title2)
                            .foregroundStyle(.tint)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L("ui_current_version"))
                            Text(current.map { shortVersion($0) } ?? L("ui_connect_first"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if state.checking {
                            ProgressView()
                        } else {
                            Button {
                                catalog.refresh()
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .accessibilityLabel(L("ui_check_updates"))
                            .buttonStyle(.borderless)
                            .disabled(busy || state.downloading)
                        }
                    }
                }

                if let selected = state.selected {
                    releaseSection(selected: selected, ring: ring, state: state, busy: busy, current: current)
                    let notes = selected.releaseNotes(chinese: prefersChinese)
                    if !notes.isEmpty {
                        Section {
                            Button {
                                notesRelease = selected
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(L("ui_release_notes")).foregroundStyle(.primary)
                                    Text(notes.split(separator: "\n").first.map(String.init) ?? "")
                                        .font(.footnote)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                } else if !state.checking && state.failure == nil {
                    Section { Text(L("ui_no_firmware_releases")) }
                }

                if let failure = state.failure {
                    Section {
                        HStack {
                            Text(L(failureKey(failure)))
                            Spacer()
                            Button(L("ui_retry")) { catalog.retry() }
                                .buttonStyle(.bordered)
                                .disabled(busy)
                        }
                    }
                }
            }
            .navigationTitle(L("ui_tab_firmware"))
            .onAppear { catalog.load() }
            .alert(
                installCandidate.map { L("ui_confirm_install", $0.metadata.version) } ?? "",
                isPresented: Binding(get: { installCandidate != nil }, set: { if !$0 { installCandidate = nil } }),
                presenting: installCandidate
            ) { candidate in
                Button(L("ui_cancel"), role: .cancel) {}
                Button(L("ui_install_now")) { install(candidate) }
            } message: { _ in
                Text(L(legacyFirmwareErasesRecordings(ring.info) ? "ui_legacy_upgrade_precautions" : "ui_upgrade_precautions"))
            }
            .sheet(item: $notesRelease) { release in
                NavigationStack {
                    ScrollView {
                        Text(release.releaseNotes(chinese: prefersChinese))
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                    .navigationTitle(L("ui_release_notes"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button(L("ui_ok")) { notesRelease = nil }
                        }
                    }
                }
                .presentationDetents([.medium, .large])
            }
        }
    }

    @ViewBuilder
    private func statusSection(ring: RingSnapshot, state: FirmwareCatalogState, active: Bool) -> some View {
        let restarting = ring.phase == .reconnecting
        let progress = ring.firmwareProgress
        let working = active || state.downloading
        let title: String = {
            if active && restarting { return L("ui_phase_verifying") }
            if active && progress != nil { return L("ui_phase_updating") }
            if active { return L("ui_firmware_preparing") }
            if state.verifying { return L("ui_firmware_verifying") }
            if state.downloading { return L("ui_firmware_downloading") }
            return L(firmwareNotice ?? "ui_upgrade_unconfirmed")
        }()
        let detail: String = {
            if active && restarting { return L("ui_firmware_restart_detail") }
            if active { return L("ui_firmware_transfer_detail") }
            if state.verifying { return L("ui_firmware_verify_detail") }
            if state.downloading { return L("ui_firmware_download_detail") }
            if firmwareNotice == "ui_upgrade_verified" { return L("ui_firmware_verified_detail") }
            return L("ui_firmware_retry_detail")
        }()
        Section {
            HStack(spacing: 12) {
                if working {
                    ProgressView()
                } else {
                    Image(systemName: firmwareNotice == "ui_upgrade_verified" ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                        .font(.title2)
                        .foregroundStyle(.tint)
                }
                Text(title).font(.headline)
                Spacer()
                if active, let progress, !restarting {
                    Text(verbatim: "\(progress)%").font(.title3.monospacedDigit())
                }
            }
            if working {
                if active, !restarting, let progress {
                    ProgressView(value: Double(progress), total: 100)
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            }
            Text(detail)
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func releaseSection(selected: FirmwareRelease, ring: RingSnapshot, state: FirmwareCatalogState,
                                busy: Bool, current: String?) -> some View {
        let ready = state.prepared
        let compatible: Bool = {
            guard let ready, let info = ring.info else { return false }
            return info.model == ready.metadata.model &&
                (ready.metadata.sourceVersions.isEmpty || ready.metadata.sourceVersions.contains(info.firmwareVersion))
        }()
        let installed = selected.version == current
        let otaSupported = ring.supports("ota", major: 1)
        let actionKey: String = {
            if installed { return "ui_installed" }
            if state.verifying { return "ui_firmware_verifying" }
            if state.downloading { return "ui_firmware_downloading" }
            if ready == nil { return "ui_firmware_download" }
            if current == nil { return "ui_connect_first" }
            if !compatible { return "ui_incompatible_firmware" }
            if !otaSupported { return "ui_ota_unavailable" }
            return "ui_install_now"
        }()
        let headerKey: String = {
            if selected.version == current { return "ui_up_to_date" }
            if let current, firmwareVersionIsNewer(selected.version, than: current) { return "ui_firmware_new_version" }
            return "ui_available_versions"
        }()
        Section {
            HStack(spacing: 12) {
                Image(systemName: "arrow.down.circle.fill")
                    .font(.largeTitle)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text(L(headerKey)).font(.headline)
                    Text(shortVersion(selected.version))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            Picker(L("ui_version"), selection: Binding(
                get: { selected.id },
                set: { id in
                    if let release = state.releases.first(where: { $0.id == id }) { catalog.select(release) }
                }
            )) {
                ForEach(state.releases) { release in
                    Text(release.version).tag(release.id)
                }
            }
            .disabled(busy || state.checking)
            HStack {
                Text(String(selected.publishedAt.prefix(10)))
                Spacer()
                if ready != nil {
                    Label(L("ui_verified"), systemImage: "checkmark.seal.fill")
                } else {
                    Text(L("ui_firmware_size", selected.size / 1024))
                }
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            Button {
                if let ready { installCandidate = ready } else { catalog.download() }
            } label: {
                Text(L(actionKey)).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(busy || state.checking || state.downloading || installed ||
                      (ready != nil && !(ring.phase == .connected && compatible && otaSupported)))
        }
    }

    private func install(_ candidate: PreparedFirmware) {
        installCandidate = nil
        firmwareNotice = nil
        Task {
            do {
                try await model.upgradeFirmware(candidate)
                firmwareNotice = "ui_upgrade_verified"
            } catch {
                if error is CancellationError { return }
                if let failure = error as? FirmwareUpdateError, !failure.installationStarted {
                    firmwareNotice = "ui_upgrade_not_started"
                } else {
                    firmwareNotice = "ui_upgrade_unconfirmed"
                }
            }
        }
    }

    private var prefersChinese: Bool {
        Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true
    }

    private func shortVersion(_ version: String) -> String {
        String(version.split(separator: "-", maxSplits: 1).first ?? Substring(version))
    }

    private func failureKey(_ failure: FirmwareFailure) -> String {
        switch failure {
        case .check: return "ui_update_check_failed"
        case .download: return "ui_firmware_download_failed"
        case .verification: return "ui_bundle_verification_failed"
        }
    }
}
