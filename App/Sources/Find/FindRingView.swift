import ARKit
import OpenZiloCore
import OpenZiloFind
import SwiftUI

/// Full-screen "find my ring" guidance: camera preview with an arrow, distance, signal bar and
/// an overhead map of where the ring is likely to be.
@MainActor
struct FindRingView: View {
    @State private var service: FindRingService
    @State private var showMap = true
    @Environment(\.dismiss) private var dismiss

    init(controller: RingController, address: String) {
        _service = State(initialValue: FindRingService(controller: controller, address: address))
    }

    var body: some View {
        ZStack {
            CameraPreview(session: service.session)
                .ignoresSafeArea()
            LinearGradient(colors: [.black.opacity(0.55), .clear, .black.opacity(0.65)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            VStack(spacing: 16) {
                header
                Spacer()
                centre
                Spacer()
                footer
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .preferredColorScheme(.dark)
        .onAppear { service.start() }
        .onDisappear { service.stop() }
    }

    // MARK: Header

    private var header: some View {
        HStack {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.headline)
                    .padding(10)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel(L("ui_close"))
            Spacer()
            Text(L("find_title")).font(.headline)
            Spacer()
            Button {
                service.restart()
            } label: {
                Image(systemName: "arrow.counterclockwise")
                    .font(.headline)
                    .padding(10)
                    .background(.ultraThinMaterial, in: Circle())
            }
            .accessibilityLabel(L("find_restart"))
        }
    }

    // MARK: Centre

    @ViewBuilder
    private var centre: some View {
        switch service.phase {
        case .unsupported:
            message(icon: "exclamationmark.triangle", text: L("find_unsupported"))
        case .starting:
            message(icon: "camera.viewfinder", text: L("find_starting"))
        case .trackingLimited:
            message(icon: "camera.metering.unknown", text: L("find_tracking_limited"))
        case .turning:
            VStack(spacing: 18) {
                ZStack {
                    Circle().stroke(.white.opacity(0.25), lineWidth: 10)
                    Circle()
                        .trim(from: 0, to: service.turnProgress)
                        .stroke(.white, style: StrokeStyle(lineWidth: 10, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                        .animation(.easeOut(duration: 0.2), value: service.turnProgress)
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .font(.system(size: 44, weight: .semibold))
                }
                .frame(width: 150, height: 150)
                Text(L("find_turn_instruction"))
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                Button(L("find_skip_turn")) { service.skipTurn() }
                    .buttonStyle(.bordered)
            }
        case .searching:
            VStack(spacing: 16) {
                arrow(firm: false)
                    .opacity(service.relativeBearing == nil ? 0 : 0.35)
                Text(L("find_walk_instruction"))
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
            }
        case .guiding:
            VStack(spacing: 16) {
                arrow(firm: service.confidence >= FindRingService.firmConfidence)
                Text(L(service.confidence >= FindRingService.firmConfidence ? "find_follow_arrow" : "find_follow_arrow_rough"))
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
            }
        case .near:
            VStack(spacing: 16) {
                Image(systemName: "dot.radiowaves.left.and.right")
                    .font(.system(size: 96, weight: .semibold))
                    .symbolEffect(.pulse)
                Text(L("find_near"))
                    .font(.title2.weight(.bold))
                    .multilineTextAlignment(.center)
                Text(L("find_near_detail"))
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func arrow(firm: Bool) -> some View {
        Image(systemName: "location.north.fill")
            .font(.system(size: 150, weight: .bold))
            .foregroundStyle(firm ? Color.green : Color.yellow)
            .shadow(color: .black.opacity(0.4), radius: 8)
            .rotationEffect(.radians(service.relativeBearing ?? 0))
            .animation(.easeOut(duration: 0.25), value: service.relativeBearing)
            .accessibilityLabel(L("find_arrow_accessibility", Int(((service.relativeBearing ?? 0) * 180 / .pi).rounded())))
    }

    private func message(icon: String, text: String) -> some View {
        VStack(spacing: 16) {
            Image(systemName: icon).font(.system(size: 56))
            Text(text)
                .font(.title3.weight(.semibold))
                .multilineTextAlignment(.center)
        }
    }

    // MARK: Footer

    private var footer: some View {
        VStack(spacing: 12) {
            if showMap, service.map.phone != nil {
                FindMapView(map: service.map)
                    .frame(height: 170)
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    if let distance = service.distance, service.distanceSettled,
                       service.phase == .guiding || service.phase == .near {
                        Text(L("find_distance", distance))
                            .font(.system(.title, design: .rounded).weight(.bold))
                            .monospacedDigit()
                    } else {
                        Text(L("find_distance_unknown"))
                            .font(.title3.weight(.semibold))
                    }
                    Spacer()
                    Button {
                        showMap.toggle()
                    } label: {
                        Image(systemName: showMap ? "map.fill" : "map")
                    }
                    .accessibilityLabel(L("find_toggle_map"))
                }
                SignalBar(signal: service.signal)
                Text(sourceText + " · " + L("find_update_rate", service.updateRate))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                if service.source != .none, service.updateRate < 1.5 {
                    Text(L("find_slow_signal"))
                        .font(.footnote)
                        .foregroundStyle(.yellow)
                }
            }
            .padding(14)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        }
    }

    private var sourceText: String {
        switch service.source {
        case .none: return L("find_source_none")
        case .connection: return L("find_source_connection")
        case .advertising: return L("find_source_advertising")
        }
    }
}

/// Signal strength as a "warmer / colder" bar.
private struct SignalBar: View {
    let signal: Double?

    var body: some View {
        // -90 dBm (across the home) to -50 dBm (right next to the phone).
        let level = signal.map { min(max(($0 + 90) / 40, 0), 1) } ?? 0
        VStack(alignment: .leading, spacing: 4) {
            GeometryReader { geometry in
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.2))
                    Capsule()
                        .fill(LinearGradient(colors: [.blue, .yellow, .red], startPoint: .leading, endPoint: .trailing))
                        .frame(width: max(geometry.size.width * level, 6))
                        .animation(.easeOut(duration: 0.3), value: level)
                }
            }
            .frame(height: 10)
            HStack {
                Text(L("find_far")).font(.caption2)
                Spacer()
                Text(signal.map { L("find_signal_dbm", Int($0.rounded())) } ?? "—")
                    .font(.caption2.monospacedDigit())
                Spacer()
                Text(L("find_close")).font(.caption2)
            }
            .foregroundStyle(.secondary)
        }
    }
}

/// Overhead map centred on the phone, turned so that the facing direction is up.
private struct FindMapView: View {
    let map: FindMap
    /// Metres from the centre to the edge of the shorter side.
    private let range = 6.0

    var body: some View {
        Canvas { context, size in
            guard let phone = map.phone else { return }
            let centre = CGPoint(x: size.width / 2, y: size.height / 2)
            let scale = Double(min(size.width, size.height)) / 2 / range
            func project(_ point: LocatorPoint) -> CGPoint {
                let dx = point.x - phone.x
                let dz = point.z - phone.z
                let radius = (dx * dx + dz * dz).squareRoot()
                let angle = angleDifference(atan2(dz, dx), map.heading)
                return CGPoint(x: centre.x + radius * sin(angle) * scale, y: centre.y - radius * cos(angle) * scale)
            }
            // Range rings every two metres.
            for metres in stride(from: 2.0, through: range * 1.5, by: 2.0) {
                let radius = metres * scale
                context.stroke(Path(ellipseIn: CGRect(x: centre.x - radius, y: centre.y - radius, width: radius * 2, height: radius * 2)),
                               with: .color(.white.opacity(0.12)), lineWidth: 1)
            }
            for dot in map.particles {
                let point = project(dot.point)
                let rect = CGRect(x: point.x - 1.5, y: point.y - 1.5, width: 3, height: 3)
                context.fill(Path(ellipseIn: rect), with: .color(.orange.opacity(0.15 + 0.85 * dot.strength)))
            }
            if map.path.count > 1 {
                var line = Path()
                line.move(to: project(map.path[0]))
                for point in map.path.dropFirst() { line.addLine(to: project(point)) }
                context.stroke(line, with: .color(.cyan.opacity(0.8)), lineWidth: 2)
            }
            if let estimate = map.centre {
                let point = project(estimate)
                context.stroke(Path(ellipseIn: CGRect(x: point.x - 9, y: point.y - 9, width: 18, height: 18)),
                               with: .color(.white), lineWidth: 2)
            }
            var marker = Path()
            marker.move(to: CGPoint(x: centre.x, y: centre.y - 9))
            marker.addLine(to: CGPoint(x: centre.x - 7, y: centre.y + 7))
            marker.addLine(to: CGPoint(x: centre.x + 7, y: centre.y + 7))
            marker.closeSubpath()
            context.fill(marker, with: .color(.white))
        }
        .clipShape(RoundedRectangle(cornerRadius: 16))
        .accessibilityHidden(true)
    }
}

/// The ARKit camera feed.
private struct CameraPreview: UIViewRepresentable {
    let session: ARSession

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView(frame: .zero)
        view.session = session
        view.automaticallyUpdatesLighting = false
        view.rendersCameraGrain = false
        return view
    }

    func updateUIView(_ view: ARSCNView, context: Context) {}
}
