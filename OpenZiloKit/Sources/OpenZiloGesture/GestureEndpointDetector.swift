import Foundation

/// Decides, while IMU samples stream in, when a gesture has been made, so capture can stop as
/// soon as the hand is still again instead of always waiting for the full window.
///
/// Uses the same activity measure as `GestureFeatures`: angular rate plus acceleration without
/// gravity. Movement starts after a few active samples in a row and is over once the ring has
/// been still for `stillnessAfter` seconds.
public struct GestureEndpointDetector: Sendable {
    public enum State: Sendable, Equatable {
        case waiting
        case moving
        /// The gesture is complete; stop capturing.
        case finished
        /// Nothing happened within `noMovementTimeout`.
        case noMovement
    }

    /// Stillness after the movement that ends a gesture.
    public static let stillnessAfter = 0.3
    /// Shorter movements (bumps) are ignored.
    public static let minimumMovement = 0.15
    /// Give up if no movement starts within this long.
    public static let noMovementTimeout = 1.5
    /// Hard limit for one gesture.
    public static let maximumDuration = 2.0
    /// Gravity follows the acceleration with this time constant (seconds).
    static let gravityTimeConstant = 0.4
    static let activeRunToStart = 3

    public private(set) var state: State = .waiting
    private var gravity: [Double]?
    private var firstTime: Double?
    private var lastTime: Double?
    private var motionStart: Double?
    private var lastActive: Double?
    private var run = 0

    public init() {}

    @discardableResult
    public mutating func add(_ samples: [MotionSample]) -> State {
        for sample in samples.sorted(by: { $0.time < $1.time }) where sample.accel.count == 3 && sample.gyro.count == 3 {
            guard state == .waiting || state == .moving else { break }
            add(sample)
        }
        return state
    }

    private mutating func add(_ sample: MotionSample) {
        let time = sample.time
        if let lastTime, time <= lastTime { return }
        let dt = lastTime.map { time - $0 } ?? 0
        lastTime = time
        if firstTime == nil { firstTime = time }
        if gravity == nil {
            gravity = sample.accel
        } else if var current = gravity {
            let alpha = 1 - exp(-dt / Self.gravityTimeConstant)
            for axis in 0..<3 { current[axis] += alpha * (sample.accel[axis] - current[axis]) }
            gravity = current
        }
        let linear = (0..<3).map { sample.accel[$0] - (gravity?[$0] ?? 0) }
        let activity = (sample.gyro.reduce(0) { $0 + $1 * $1 }).squareRoot() / GestureFeatures.gyroScale
            + (linear.reduce(0) { $0 + $1 * $1 }).squareRoot() / GestureFeatures.accelScale
        let active = activity > GestureFeatures.activityThreshold

        if active {
            run += 1
            lastActive = time
            if motionStart == nil, run >= Self.activeRunToStart {
                motionStart = time
                state = .moving
            }
        } else {
            run = 0
        }

        let elapsed = time - (firstTime ?? time)
        if let start = motionStart, let last = lastActive {
            if time - last >= Self.stillnessAfter, last - start >= Self.minimumMovement {
                state = .finished
            } else if time - last >= Self.stillnessAfter {
                // Too short to be a gesture: wait for a real one.
                motionStart = nil
                state = .waiting
            } else if elapsed >= Self.maximumDuration {
                state = .finished
            }
        }
        if motionStart == nil, elapsed >= Self.noMovementTimeout {
            state = .noMovement
        }
    }
}
