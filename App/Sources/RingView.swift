import OpenZiloCore
import SwiftUI

/// Port of Connect's "Ring" tab.
@MainActor
struct RingView: View {
    let model: AppModel
    @State private var notice: String?
    @State private var scanStarting = false
    @State private var finding = false

    private var controller: RingController { model.controller }

    var body: some View {
        let ring = controller.state
        let binding = model.connection.binding
        let upgrading = model.upgrading
        let scanning = ring.phase == .scanning
        let busy = upgrading || [.connecting, .upgrading, .reconnecting].contains(ring.phase)
        NavigationStack {
            List {
                Section {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(ring.info?.model ?? binding?.name ?? L("ui_your_ring"))
                            .font(.headline)
                        Text(phaseSummary(ring.phase, waiting: binding?.autoConnect == true))
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                    if scanning || busy {
                        ProgressView().progressViewStyle(.linear)
                    }
                    if ring.phase != .connected {
                        Text(L("ui_connection_instruction"))
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    actions(ring: ring, binding: binding, busy: busy, upgrading: upgrading, scanning: scanning)
                }

                if binding != nil {
                    Section {
                        Button {
                            finding = true
                        } label: {
                            Label(L("find_ring"), systemImage: "location.viewfinder")
                        }
                        .disabled(upgrading)
                    } footer: {
                        Text(L("find_ring_footer"))
                    }
                }

                if binding != nil {
                    Section {
                        Button(L("ui_forget_ring"), role: .destructive) { model.connection.forget() }
                            .disabled(upgrading)
                    }
                }

                if binding == nil, !controller.scanResults.isEmpty, ring.phase != .connected {
                    Section(L("ui_nearby_rings")) {
                        ForEach(controller.scanResults) { candidate in
                            Button {
                                notice = nil
                                model.connection.connect(candidate)
                            } label: {
                                HStack {
                                    Text(candidate.name.isEmpty ? L("ui_brand") : candidate.name)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text(L("ui_signal_connect", candidate.rssi))
                                        .foregroundStyle(.secondary)
                                    Image(systemName: "chevron.right")
                                        .font(.footnote)
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .disabled(busy)
                        }
                    }
                }

                Section(L("ui_device_info")) {
                    LabeledContent(L("ui_battery"), value: ring.info.map {
                        $0.batteryCharging ? L("ui_battery_charging_value", Int($0.batteryPercent)) : L("ui_battery_value", Int($0.batteryPercent))
                    } ?? L("ui_after_connection"))
                    LabeledContent(L("ui_firmware_version"), value: ring.info?.firmwareVersion ?? L("ui_unknown_value"))
                    LabeledContent(L("ui_available_storage"), value: ring.info.map {
                        L("ui_storage_value", Int($0.audioStorageAvailable / 1024))
                    } ?? L("ui_unknown_value"))
                    LabeledContent(L("ui_device_capabilities"), value: ring.capabilities.map {
                        L("ui_capabilities_count", $0.features.count)
                    } ?? L("ui_not_negotiated"))
                }

                if let text = notice ?? ring.message, !text.isEmpty {
                    Section {
                        Text(text).font(.footnote)
                    }
                }
            }
            .navigationTitle(L("ui_tab_ring"))
            .onDisappear { controller.stopScan() }
            .fullScreenCover(isPresented: $finding) {
                if let address = model.connection.binding?.address {
                    FindRingView(controller: controller, address: address)
                }
            }
        }
    }

    @ViewBuilder
    private func actions(ring: RingSnapshot, binding: RingBinding?, busy: Bool, upgrading: Bool, scanning: Bool) -> some View {
        if ring.phase == .connected {
            HStack(spacing: 12) {
                Button {
                    Task {
                        do { try await controller.refresh() } catch { report(L("ui_refresh_failed"), error) }
                    }
                } label: {
                    Text(L("ui_refresh")).frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(busy)
                Button {
                    model.connection.pause()
                } label: {
                    Text(L("ui_disconnect")).frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .disabled(busy)
            }
            .controlSize(.large)
        } else if let binding {
            Button {
                notice = nil
                if binding.autoConnect { model.connection.pause() } else { model.connection.resume() }
            } label: {
                Text(L(binding.autoConnect ? "ui_pause_reconnect" : "ui_reconnect")).frame(maxWidth: .infinity)
            }
            .buttonStyle(binding.autoConnect ? AnyPrimitiveButtonStyle(.bordered) : AnyPrimitiveButtonStyle(.borderedProminent))
            .controlSize(.large)
            .disabled(upgrading)
        } else {
            Button {
                scan()
            } label: {
                Text(L(scanning || scanStarting ? "ui_scanning" : "ui_find_connect")).frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(scanning || scanStarting || busy)
        }
    }

    private func scan() {
        guard !scanStarting else { return }
        scanStarting = true
        notice = nil
        Task {
            defer { scanStarting = false }
            do { try await controller.scan() } catch { report(L("ui_scan_failed"), error) }
        }
    }

    private func report(_ summary: String, _ error: Error) {
        if error is CancellationError { return }
        let detail = error.localizedDescription
        notice = detail.isEmpty ? summary : L("ui_error_details", summary, detail)
    }

    private func phaseSummary(_ phase: RingPhase, waiting: Bool) -> String {
        switch phase {
        case .connected: return L("ui_phase_connected")
        case .connecting: return L(waiting ? "ui_waiting_for_ring" : "ui_phase_connecting")
        case .scanning: return L("ui_scanning")
        case .upgrading: return L("ui_phase_updating")
        case .reconnecting: return L("ui_phase_verifying")
        case .disconnected: return L(waiting ? "ui_waiting_for_ring" : "ui_phase_disconnected")
        }
    }
}

/// Type-erases `PrimitiveButtonStyle` so a button can switch between styles.
struct AnyPrimitiveButtonStyle: PrimitiveButtonStyle {
    private let make: (Configuration) -> AnyView

    init<Style: PrimitiveButtonStyle>(_ style: Style) {
        make = { AnyView(style.makeBody(configuration: $0)) }
    }

    func makeBody(configuration: Configuration) -> some View {
        make(configuration)
    }
}
