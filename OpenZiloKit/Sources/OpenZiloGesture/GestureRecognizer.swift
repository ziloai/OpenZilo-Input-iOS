import Foundation

/// One IMU reading in physical units.
public struct MotionSample: Codable, Sendable, Equatable {
    /// Seconds (any origin; only differences matter).
    public var time: Double
    /// Acceleration in g, including gravity.
    public var accel: [Double]
    /// Angular rate in degrees per second.
    public var gyro: [Double]

    public init(time: Double, accel: [Double], gyro: [Double]) {
        self.time = time
        self.accel = accel
        self.gyro = gyro
    }

    /// Converts a raw ring sample using the ranges the ring reported when IMU reporting started.
    public init(timeMs: UInt32, rawAccel: [Int16], rawGyro: [Int16], accelRangeG: Double, gyroRangeDps: Double) {
        time = Double(timeMs) / 1000
        accel = rawAccel.map { Double($0) / 32768 * accelRangeG }
        gyro = rawGyro.map { Double($0) / 32768 * gyroRangeDps }
    }
}

/// A recorded example of a gesture, already preprocessed.
public struct GestureTemplate: Codable, Sendable, Equatable, Identifiable {
    public var id: UUID
    public var gestureId: UUID
    /// Feature frames at `GestureFeatures.rate`.
    public var frames: [[Double]]

    public init(id: UUID = UUID(), gestureId: UUID, frames: [[Double]]) {
        self.id = id
        self.gestureId = gestureId
        self.frames = frames
    }
}

/// Turns a raw capture window into the frames compared by DTW.
///
/// Resamples to 50 Hz, removes gravity with a slow low-pass filter, trims the stillness before
/// and after the movement, and scales angular rate and linear acceleration so both count
/// about equally.
public enum GestureFeatures {
    public static let rate = 50.0
    /// Below this the capture is treated as "no movement".
    static let minimumActive = 0.15
    static let gyroScale = 300.0
    static let accelScale = 1.0
    static let activityThreshold = 0.35

    public enum Failure: Error, Equatable {
        case tooFewSamples
        case noMovement
    }

    public static func frames(from samples: [MotionSample]) throws -> [[Double]] {
        let sorted = samples
            .filter { $0.accel.count == 3 && $0.gyro.count == 3 }
            .sorted { $0.time < $1.time }
        guard sorted.count >= 10, let first = sorted.first, let last = sorted.last, last.time - first.time > 0.3 else {
            throw Failure.tooFewSamples
        }
        // Linear resampling to a fixed rate.
        var resampled: [MotionSample] = []
        var cursor = 0
        var time = first.time
        while time <= last.time {
            while cursor + 1 < sorted.count, sorted[cursor + 1].time < time { cursor += 1 }
            let a = sorted[cursor]
            let b = sorted[min(cursor + 1, sorted.count - 1)]
            let span = b.time - a.time
            let t = span > 0 ? min(max((time - a.time) / span, 0), 1) : 0
            resampled.append(MotionSample(
                time: time,
                accel: (0..<3).map { a.accel[$0] + (b.accel[$0] - a.accel[$0]) * t },
                gyro: (0..<3).map { a.gyro[$0] + (b.gyro[$0] - a.gyro[$0]) * t }
            ))
            time += 1 / rate
        }
        // Gravity: start from the mean of the first 0.1 s, then follow slowly.
        let head = resampled.prefix(5)
        var gravity = (0..<3).map { axis in head.reduce(0) { $0 + $1.accel[axis] } / Double(head.count) }
        var features: [[Double]] = []
        var activity: [Double] = []
        for sample in resampled {
            for axis in 0..<3 { gravity[axis] = 0.95 * gravity[axis] + 0.05 * sample.accel[axis] }
            let linear = (0..<3).map { sample.accel[$0] - gravity[$0] }
            let frame = sample.gyro.map { $0 / gyroScale } + linear.map { $0 / accelScale }
            features.append(frame)
            let gyroMagnitude = (sample.gyro.reduce(0) { $0 + $1 * $1 }).squareRoot() / gyroScale
            let linearMagnitude = (linear.reduce(0) { $0 + $1 * $1 }).squareRoot() / accelScale
            activity.append(gyroMagnitude + linearMagnitude)
        }
        // Smooth the activity over 0.1 s and trim stillness, keeping 0.1 s of margin.
        let window = 2
        let smoothed = activity.indices.map { index -> Double in
            let range = max(0, index - window)...min(activity.count - 1, index + window)
            return range.reduce(0) { $0 + activity[$1] } / Double(range.count)
        }
        guard let start = smoothed.firstIndex(where: { $0 > activityThreshold }),
              let end = smoothed.lastIndex(where: { $0 > activityThreshold }),
              Double(end - start) / rate >= minimumActive else {
            throw Failure.noMovement
        }
        let margin = Int(0.1 * rate)
        return Array(features[max(0, start - margin)...min(features.count - 1, end + margin)])
    }
}

/// Dynamic time warping distance between two frame sequences, normalized by their combined
/// length so short and long gestures are comparable. A Sakoe–Chiba band limits the warping.
public func dtwDistance(_ a: [[Double]], _ b: [[Double]], band: Double = 0.35) -> Double {
    let n = a.count
    let m = b.count
    guard n > 0, m > 0 else { return .infinity }
    let width = max(Int(Double(max(n, m)) * band), abs(n - m) + 1)
    var previous = [Double](repeating: .infinity, count: m + 1)
    var current = [Double](repeating: .infinity, count: m + 1)
    previous[0] = 0
    for i in 1...n {
        current[0] = .infinity
        let low = max(1, i * m / n - width)
        let high = min(m, i * m / n + width)
        if low > 1 { for j in 1..<low { current[j] = .infinity } }
        if low <= high {
            for j in low...high {
                var cost = 0.0
                for k in 0..<min(a[i - 1].count, b[j - 1].count) {
                    let d = a[i - 1][k] - b[j - 1][k]
                    cost += d * d
                }
                cost = cost.squareRoot()
                current[j] = cost + min(previous[j], current[j - 1], previous[j - 1])
            }
        }
        if high < m { for j in (high + 1)...m { current[j] = .infinity } }
        swap(&previous, &current)
    }
    return previous[m] / Double(n + m)
}

/// Nearest-template gesture recognition with rejection.
///
/// Each gesture is scored by the mean distance to its two closest templates. The best gesture
/// is accepted only if it is within that gesture's own threshold (derived from how far its
/// templates are from each other) and clearly better than the runner-up.
public struct GestureRecognizer: Sendable {
    public struct Result: Sendable, Equatable {
        public var gestureId: UUID?
        /// Best gesture even when rejected, for display.
        public var bestId: UUID?
        public var distance: Double
        public var threshold: Double
        /// Best distance divided by the runner-up's (lower is clearer).
        public var ambiguity: Double
    }

    public struct Quality: Sendable, Equatable {
        /// Leave-one-out accuracy over all templates (0...1).
        public var accuracy: Double
        /// Pairs of gestures whose templates were mistaken for each other.
        public var confusions: [Pair]

        public struct Pair: Sendable, Equatable, Hashable {
            public var a: UUID
            public var b: UUID
        }
    }

    /// The runner-up must be at least this much farther away.
    public static let maximumAmbiguity = 0.8
    /// Thresholds are this multiple of a gesture's typical template-to-template distance.
    public static let thresholdFactor = 1.8
    /// Used while a gesture has a single template.
    public static let defaultThreshold = 0.35

    public private(set) var templates: [GestureTemplate]
    private var thresholds: [UUID: Double] = [:]

    public init(templates: [GestureTemplate]) {
        self.templates = templates
        thresholds = Self.thresholds(for: templates, factor: Self.thresholdFactor, fallback: Self.defaultThreshold)
    }

    public var gestureIds: Set<UUID> { Set(templates.map(\.gestureId)) }

    public func recognize(_ frames: [[Double]]) -> Result {
        recognize(frames, excluding: nil)
    }

    /// How well the templates separate, by recognizing each one against the others.
    public func quality() -> Quality {
        guard templates.count > 1 else { return Quality(accuracy: 1, confusions: []) }
        var correct = 0
        var tested = 0
        var confusions = Set<Quality.Pair>()
        for template in templates {
            let sameCount = templates.filter { $0.gestureId == template.gestureId }.count
            guard sameCount > 1 else { continue }
            tested += 1
            let result = recognize(template.frames, excluding: template.id)
            if result.bestId == template.gestureId {
                correct += 1
            } else if let other = result.bestId {
                let ordered = [template.gestureId, other].sorted { $0.uuidString < $1.uuidString }
                confusions.insert(Quality.Pair(a: ordered[0], b: ordered[1]))
            }
        }
        return Quality(accuracy: tested == 0 ? 1 : Double(correct) / Double(tested),
                       confusions: Array(confusions))
    }

    private func recognize(_ frames: [[Double]], excluding excluded: UUID?) -> Result {
        var distances: [UUID: [Double]] = [:]
        for template in templates where template.id != excluded {
            distances[template.gestureId, default: []].append(dtwDistance(frames, template.frames))
        }
        let scores = distances.mapValues { values -> Double in
            let sorted = values.sorted()
            return sorted.count >= 2 ? (sorted[0] + sorted[1]) / 2 : sorted[0]
        }
        let ranked = scores.sorted { $0.value < $1.value }
        guard let best = ranked.first else {
            return Result(gestureId: nil, bestId: nil, distance: .infinity, threshold: 0, ambiguity: 1)
        }
        let threshold = thresholds[best.key] ?? Self.defaultThreshold
        let ambiguity = ranked.count > 1 && ranked[1].value > 0 ? best.value / ranked[1].value : 0
        let accepted = best.value <= threshold && ambiguity <= Self.maximumAmbiguity
        return Result(gestureId: accepted ? best.key : nil, bestId: best.key, distance: best.value,
                      threshold: threshold, ambiguity: ambiguity)
    }

    private static func thresholds(for templates: [GestureTemplate], factor: Double, fallback: Double) -> [UUID: Double] {
        var result: [UUID: Double] = [:]
        let groups = Dictionary(grouping: templates, by: \.gestureId)
        for (id, group) in groups {
            guard group.count > 1 else {
                result[id] = fallback
                continue
            }
            // Typical distance from each template to its nearest sibling.
            var nearest: [Double] = []
            for template in group {
                let others = group.filter { $0.id != template.id }.map { dtwDistance(template.frames, $0.frames) }
                if let closest = others.min() { nearest.append(closest) }
            }
            let mean = nearest.reduce(0, +) / Double(nearest.count)
            result[id] = max(mean * factor, fallback * 0.5)
        }
        return result
    }
}
