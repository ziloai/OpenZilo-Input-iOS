import ARKit
import Foundation
import Observation
import OpenZiloCore
import OpenZiloFind
import UIKit
import os

private let findLog = Logger(subsystem: "com.openzilo.connect", category: "Find")

/// Guides the user to a lost ring: ARKit tracks where the phone is and which way it faces,
/// Bluetooth reports the ring's signal strength, and `RingLocator` turns both into a direction
/// and a distance.
///
/// The user first turns around once (their body blocks the signal when the ring is behind them,
/// which is the strongest directional cue), then walks; the arrow sharpens as they move.
@MainActor
@Observable
final class FindRingService: NSObject {
    enum Phase: Equatable {
        case unsupported
        case starting
        /// Initial turn in place; `turnProgress` goes from 0 to 1.
        case turning
        /// Not enough evidence for an arrow yet: walk a few steps in different directions.
        case searching
        case guiding
        /// Within about a metre.
        case near
        /// ARKit lost tracking (too dark, covered camera, moving too fast).
        case trackingLimited
    }

    enum SignalSource: Equatable {
        case none
        case connection
        case advertising
    }

    private(set) var phase: Phase = .starting
    private(set) var turnProgress = 0.0
    /// Direction to the ring relative to where the phone faces, in radians; positive is right.
    private(set) var relativeBearing: Double?
    private(set) var confidence = 0.0
    private(set) var distance: Double?
    /// Smoothed RSSI (dBm).
    private(set) var signal: Double?
    /// Fresh (changed) RSSI readings per second over the last few seconds.
    private(set) var updateRate = 0.0
    /// Whether `distance` is settled enough to show as a number.
    private(set) var distanceSettled = false
    private(set) var source: SignalSource = .none
    private(set) var map = FindMap()

    let session = ARSession()

    @ObservationIgnored private let controller: RingController
    @ObservationIgnored private let address: String
    @ObservationIgnored private var locator: RingLocator?
    @ObservationIgnored private var pose: Pose?
    @ObservationIgnored private var pending: [Reading] = []
    @ObservationIgnored private var signalTask: Task<Void, Never>?
    @ObservationIgnored private var advertisingTask: Task<Void, Never>?
    @ObservationIgnored private var estimateTask: Task<Void, Never>?
    @ObservationIgnored private var turned = 0.0
    @ObservationIgnored private var lastTurnHeading: Double?
    @ObservationIgnored private var smoothedBearing: Double?
    @ObservationIgnored private var path: [LocatorPoint] = []
    @ObservationIgnored private var running = false
    @ObservationIgnored private var lastRaw: Double?
    @ObservationIgnored private var lastFreshAt = 0.0
    @ObservationIgnored private var freshTimes: [Double] = []
    @ObservationIgnored private var strongest: Double?
    @ObservationIgnored private var weakest: Double?

    /// Below this the arrow is hidden and the user is asked to walk around.
    static let arrowConfidence = 0.35
    /// From here the arrow is drawn as certain.
    static let firmConfidence = 0.6

    private struct Pose {
        var position: LocatorPoint
        var heading: Double
    }

    private struct Reading {
        var rssi: Double
        var pose: Pose
        var time: Double
    }

    init(controller: RingController, address: String) {
        self.controller = controller
        self.address = address
        super.init()
        session.delegate = self
    }

    static var isSupported: Bool { ARWorldTrackingConfiguration.isSupported }

    func start() {
        guard !running else { return }
        guard Self.isSupported else {
            phase = .unsupported
            return
        }
        running = true
        UIApplication.shared.isIdleTimerDisabled = true
        restart()
        signalTask = Task { [weak self] in await self?.collectSignal() }
        estimateTask = Task { [weak self] in
            while !Task.isCancelled {
                self?.updateEstimate()
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    func stop() {
        guard running else { return }
        running = false
        UIApplication.shared.isIdleTimerDisabled = false
        signalTask?.cancel()
        advertisingTask?.cancel()
        estimateTask?.cancel()
        signalTask = nil
        advertisingTask = nil
        estimateTask = nil
        session.pause()
    }

    /// Starts over: new tracking origin, new estimate, turn around again.
    func restart() {
        let configuration = ARWorldTrackingConfiguration()
        configuration.worldAlignment = .gravity
        session.run(configuration, options: [.resetTracking, .removeExistingAnchors])
        locator = nil
        pose = nil
        pending = []
        path = []
        turned = 0
        lastTurnHeading = nil
        smoothedBearing = nil
        turnProgress = 0
        relativeBearing = nil
        confidence = 0
        distance = nil
        distanceSettled = false
        lastRaw = nil
        freshTimes = []
        strongest = nil
        weakest = nil
        map = FindMap()
        phase = .starting
    }

    /// Lets the user walk straight away without turning around first.
    func skipTurn() {
        guard phase == .turning || phase == .starting else { return }
        turned = 2 * Double.pi
        turnProgress = 1
        phase = .searching
    }

    // MARK: Signal strength

    private func collectSignal() async {
        while !Task.isCancelled {
            if controller.state.phase == .connected {
                advertisingTask?.cancel()
                advertisingTask = nil
                source = .connection
                do {
                    add(rssi: Double(try await controller.readSignalStrength()))
                } catch {
                    findLog.debug("RSSI read failed: \(error.localizedDescription, privacy: .public)")
                }
                try? await Task.sleep(nanoseconds: 150_000_000)
            } else {
                if advertisingTask == nil {
                    source = .advertising
                    let stream = controller.advertisedSignalStrength(address: address)
                    advertisingTask = Task { [weak self] in
                        for await value in stream {
                            guard !Task.isCancelled else { break }
                            self?.add(rssi: Double(value))
                        }
                    }
                }
                try? await Task.sleep(nanoseconds: 500_000_000)
            }
        }
    }

    private func add(rssi: Double) {
        let now = ProcessInfo.processInfo.systemUptime
        // While connected, iOS returns the RSSI of the last packet the ring sent. With the ring's
        // idle connection parameters that is about once every 1.4 s, so most reads repeat the
        // previous value; counting those as new measurements made the filter overconfident.
        if rssi == lastRaw, now - lastFreshAt < 1.5 { return }
        lastRaw = rssi
        lastFreshAt = now
        freshTimes.append(now)
        freshTimes.removeAll { now - $0 > 5 }
        updateRate = Double(freshTimes.count) / 5

        let smoothed = signal.map { 0.6 * $0 + 0.4 * rssi } ?? rssi
        signal = smoothed
        strongest = max(strongest ?? smoothed, smoothed)
        weakest = min(weakest ?? smoothed, smoothed)
        guard let pose, phase != .trackingLimited else { return }
        pending.append(Reading(rssi: rssi, pose: pose, time: now))
        // Average a couple of fresh readings into one sample.
        guard pending.count >= 2 || now - pending[0].time >= 1.0 else { return }
        let count = Double(pending.count)
        let position = LocatorPoint(x: pending.reduce(0) { $0 + $1.pose.position.x } / count,
                                    z: pending.reduce(0) { $0 + $1.pose.position.z } / count)
        let heading = atan2(pending.reduce(0) { $0 + sin($1.pose.heading) },
                            pending.reduce(0) { $0 + cos($1.pose.heading) })
        let rssiMean = pending.reduce(0) { $0 + $1.rssi } / count
        pending = []
        if locator == nil { locator = RingLocator(origin: position, seed: UInt64.random(in: 1...UInt64.max)) }
        locator?.add(.init(position: position, heading: heading, rssi: rssiMean, time: now))
    }

    // MARK: Pose

    fileprivate func update(transform: simd_float4x4, tracking: ARCamera.TrackingState) {
        guard running else { return }
        guard case .normal = tracking else {
            if phase != .starting { phase = .trackingLimited }
            return
        }
        // Facing direction on the floor: where the back camera looks when the phone is upright,
        // where the top edge points when it is held flat. ARKit's camera x axis runs from the
        // top edge (portrait) towards the bottom, and -z is the back camera's direction.
        let back = -transform.columns.2
        let top = -transform.columns.0
        let fx = Double(back.x + top.x)
        let fz = Double(back.z + top.z)
        let position = LocatorPoint(x: Double(transform.columns.3.x), z: Double(transform.columns.3.z))
        let heading = (fx * fx + fz * fz) > 1e-4 ? atan2(fz, fx) : (pose?.heading ?? 0)
        pose = Pose(position: position, heading: heading)
        if path.last.map({ hypot($0.x - position.x, $0.z - position.z) > 0.15 }) ?? true { path.append(position) }

        if phase == .starting || phase == .trackingLimited {
            phase = turned >= 2 * Double.pi ? .searching : .turning
        }
        if phase == .turning {
            if let last = lastTurnHeading { turned += abs(angleDifference(heading, last)) }
            lastTurnHeading = heading
            turnProgress = min(turned / (2 * Double.pi), 1)
            if turned >= 2 * Double.pi { phase = .searching }
        }
    }

    // MARK: Estimate

    private func updateEstimate() {
        guard running, let pose, let locator, locator.samples >= 4 else { return }
        let estimate = locator.estimate(from: pose.position)
        confidence = estimate.confidence
        distance = estimate.distance
        distanceSettled = estimate.spread < 3 || estimate.distance < 1.5
        let relative = angleDifference(estimate.bearing, pose.heading)
        // Smooth the arrow so it does not jitter with every sample.
        if let previous = smoothedBearing {
            smoothedBearing = previous + 0.35 * angleDifference(relative, previous)
        } else {
            smoothedBearing = relative
        }
        relativeBearing = smoothedBearing.map { angleDifference($0, 0) }
        map = FindMap(phone: pose.position, heading: pose.heading, path: path,
                      particles: Self.thin(locator.particles), centre: estimate.centre)

        guard phase != .turning, phase != .trackingLimited, phase != .starting else { return }
        if estimate.distance < 1.0 || isSignalNear {
            phase = .near
        } else if estimate.confidence >= Self.arrowConfidence {
            phase = .guiding
        } else {
            phase = .searching
        }
    }

    /// Near by signal alone. Measured with the ring: about -50 dBm right next to the phone and
    /// -65 to -70 dBm at 1 m, so -60 dBm is roughly half a metre. Also near when at the strongest
    /// seen this session and well above the weakest.
    static let nearSignal = -60.0

    private var isSignalNear: Bool {
        guard let signal, let strongest, let weakest else { return false }
        if signal >= Self.nearSignal { return true }
        return signal >= strongest - 2 && strongest - weakest >= 18
    }

    /// A few hundred particles for drawing, heaviest first.
    private static func thin(_ particles: [(point: LocatorPoint, weight: Double)]) -> [FindMap.Dot] {
        let sorted = particles.sorted { $0.weight > $1.weight }.prefix(400)
        let top = sorted.first?.weight ?? 1
        return sorted.map { FindMap.Dot(point: $0.point, strength: top > 0 ? $0.weight / top : 0) }
    }
}

/// What the overhead map draws, in ARKit floor coordinates.
struct FindMap: Equatable {
    struct Dot: Equatable {
        var point: LocatorPoint
        /// Relative weight, 0...1.
        var strength: Double
    }

    var phone: LocatorPoint?
    var heading = 0.0
    var path: [LocatorPoint] = []
    var particles: [Dot] = []
    var centre: LocatorPoint?
}

extension FindRingService: ARSessionDelegate {
    // ARKit calls the delegate on the main queue (`delegateQueue` is nil).
    nonisolated func session(_ session: ARSession, didUpdate frame: ARFrame) {
        let transform = frame.camera.transform
        let tracking = frame.camera.trackingState
        MainActor.assumeIsolated { self.update(transform: transform, tracking: tracking) }
    }

    nonisolated func sessionInterruptionEnded(_ session: ARSession) {
        // Tracking restarts from a new origin, so earlier positions no longer line up.
        MainActor.assumeIsolated { if self.running { self.restart() } }
    }

    nonisolated func session(_ session: ARSession, didFailWithError error: Error) {
        findLog.error("AR session failed: \(error.localizedDescription, privacy: .public)")
        MainActor.assumeIsolated { self.phase = .trackingLimited }
    }
}
