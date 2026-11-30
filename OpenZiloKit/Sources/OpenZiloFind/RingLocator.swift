import Foundation

/// A point on the floor plane, in metres (ARKit world x and z).
public struct LocatorPoint: Sendable, Equatable {
    public var x: Double
    public var z: Double

    public init(x: Double, z: Double) {
        self.x = x
        self.z = z
    }

    func distance(to other: LocatorPoint) -> Double {
        ((x - other.x) * (x - other.x) + (z - other.z) * (z - other.z)).squareRoot()
    }
}

/// Estimates where a lost ring is from Bluetooth signal strength measured while the user walks
/// and turns with the phone, using the phone's position and heading from ARKit.
///
/// A particle filter over the ring's floor position and four nuisance parameters:
/// - the RSSI at 1 m (ring orientation, transmit power, antenna),
/// - the path-loss exponent (room),
/// - how much the user's body attenuates the signal when the ring is behind them,
/// - the height of the phone above the ring (estimated so that a ring right next to the phone
///   can be close in the model; a fixed 0.7 m kept it at least that far away).
///
/// Distance alone is a weak cue: walking a metre changes RSSI by a dB or two, well inside indoor
/// fading. Body shadowing (often around 10 dB) is the strong directional cue, which is why the
/// user is asked to turn around once before walking. Each sample is
/// `rssi = reference - 10 * exponent * log10(d) - bodyLoss * max(0, -cos(angle to ring))`
/// with a heavy-tailed error. Parameters were tuned in simulation, including worlds that do not
/// match this model (weaker or narrower body shadowing, more noise).
public struct RingLocator: Sendable {
    public struct Configuration: Sendable {
        public var particleCount = 2_500
        /// Radius around the starting point the ring is assumed to be in (metres).
        public var searchRadius = 12.0
        /// Share of the initial particles spread evenly by distance rather than by area. Even by
        /// area puts most of them far away, so the first distance shown was the prior's ~8.5 m
        /// even with the ring next to the phone.
        public var radialPriorShare = 0.5
        /// RSSI at 1 m. Measured with the OpenZilo ring and an iPhone: about -50 dBm right next
        /// to the phone and -65 to -70 dBm at 1 m. A narrower range pins the distance down
        /// better but tolerates less fading (simulation), so this leaves room either side.
        public var referenceRange: ClosedRange<Double> = -82 ... -52
        public var exponentRange: ClosedRange<Double> = 1.6 ... 3.2
        public var bodyLossRange: ClosedRange<Double> = 0 ... 14
        /// Height of the phone above the ring (metres), estimated.
        public var heightRange: ClosedRange<Double> = 0.05 ... 1.2
        /// Spread of a measurement around the model (dB).
        public var noise = 7.0
        public var outlierProbability = 0.1
        /// A sample counts fully after the phone moved this far or turned this much since the
        /// last one; nearby samples share their fading and would make the filter overconfident.
        public var minimumStep = 0.25
        public var minimumTurn = 20 * Double.pi / 180
        /// Standing still, a sample counts with `stillWeight` once per `stillInterval` seconds.
        public var stillInterval = 2.0
        public var stillWeight = 0.3
        /// Share of particles scattered afresh on each resampling, so a wrong guess can recover.
        public var injection = 0.05
        public var positionJitter = 0.12
        public var referenceJitter = 0.4
        public var exponentJitter = 0.03
        public var bodyJitter = 0.3
        public var heightJitter = 0.03

        public init() {}
    }

    public struct Sample: Sendable {
        public var position: LocatorPoint
        /// Direction the user faces on the floor plane: `atan2(z, x)` of the facing vector.
        public var heading: Double
        /// Mean RSSI over the sample (dBm).
        public var rssi: Double
        /// Seconds, monotonic.
        public var time: Double

        public init(position: LocatorPoint, heading: Double, rssi: Double, time: Double) {
            self.position = position
            self.heading = heading
            self.rssi = rssi
            self.time = time
        }
    }

    public struct Estimate: Sendable, Equatable {
        /// Most likely direction to the ring from the query point, as `atan2(z, x)`.
        public var bearing: Double
        /// Probability mass within 30° of `bearing` (0...1).
        public var confidence: Double
        /// Weighted median distance from the query point (metres, on the floor).
        public var distance: Double
        /// RMS spread of the particles around their mean (metres).
        public var spread: Double
        /// Weighted mean ring position.
        public var centre: LocatorPoint
        /// Samples that have updated the filter.
        public var samples: Int
    }

    public let configuration: Configuration
    public private(set) var samples = 0
    private var rng: SplitMix64
    private var x: [Double]
    private var z: [Double]
    private var reference: [Double]
    private var exponent: [Double]
    private var bodyLoss: [Double]
    private var height: [Double]
    private var logWeight: [Double]
    private var last: Sample?

    public init(origin: LocatorPoint, configuration: Configuration = Configuration(), seed: UInt64 = 0x5EED) {
        self.configuration = configuration
        rng = SplitMix64(seed: seed)
        let count = configuration.particleCount
        x = [Double](repeating: 0, count: count)
        z = x
        reference = x
        exponent = x
        bodyLoss = x
        height = x
        logWeight = x
        for index in 0..<count { scatter(index, around: origin) }
    }

    /// Particles for display: positions and normalized weights.
    public var particles: [(point: LocatorPoint, weight: Double)] {
        let weights = normalizedWeights()
        return (0..<x.count).map { (LocatorPoint(x: x[$0], z: z[$0]), weights[$0]) }
    }

    /// Adds a sample. Returns false if it was skipped because the phone has not moved or turned
    /// enough since the last one.
    @discardableResult
    public mutating func add(_ sample: Sample) -> Bool {
        let weight: Double
        if let last {
            let moved = sample.position.distance(to: last.position)
            let turned = abs(angleDifference(sample.heading, last.heading))
            if moved >= configuration.minimumStep || turned >= configuration.minimumTurn {
                weight = 1
            } else if sample.time - last.time >= configuration.stillInterval {
                weight = configuration.stillWeight
            } else {
                return false
            }
        } else {
            weight = 1
        }
        last = sample

        let sigma = configuration.noise
        let gaussian = 1 / (sigma * (2 * Double.pi).squareRoot())
        let outlier = configuration.outlierProbability
        let floor = outlier / 60
        let facingX = cos(sample.heading)
        let facingZ = sin(sample.heading)
        var maximum = -Double.infinity
        for index in 0..<x.count {
            let dx = x[index] - sample.position.x
            let dz = z[index] - sample.position.z
            let flat = max((dx * dx + dz * dz).squareRoot(), 1e-6)
            let distance = max((flat * flat + height[index] * height[index]).squareRoot(), 0.1)
            let behind = max(0, -(dx * facingX + dz * facingZ) / flat)
            let predicted = reference[index] - 10 * exponent[index] * log10(distance) - bodyLoss[index] * behind
            let residual = (sample.rssi - predicted) / sigma
            let likelihood = (1 - outlier) * gaussian * exp(-0.5 * residual * residual) + floor
            logWeight[index] += weight * log(likelihood)
            maximum = max(maximum, logWeight[index])
        }
        for index in 0..<x.count { logWeight[index] -= maximum }
        samples += 1

        let weights = normalizedWeights()
        let effective = 1 / weights.reduce(0) { $0 + $1 * $1 }
        if effective < Double(x.count) / 2 { resample(weights, around: sample.position) }
        return true
    }

    /// The estimate as seen from `point` (the phone's current position).
    public func estimate(from point: LocatorPoint) -> Estimate {
        let weights = normalizedWeights()
        let count = x.count
        let bins = 36
        var histogram = [Double](repeating: 0, count: bins)
        var angles = [Double](repeating: 0, count: count)
        var distances = [Double](repeating: 0, count: count)
        var meanX = 0.0
        var meanZ = 0.0
        for index in 0..<count {
            let dx = x[index] - point.x
            let dz = z[index] - point.z
            angles[index] = atan2(dz, dx)
            distances[index] = (dx * dx + dz * dz).squareRoot()
            let bin = Int((angles[index] + Double.pi) / (2 * Double.pi) * Double(bins)) % bins
            histogram[max(bin, 0)] += weights[index]
            meanX += weights[index] * x[index]
            meanZ += weights[index] * z[index]
        }
        // The mode of the bearing distribution, not its mean: with two candidate areas the mean
        // would point between them.
        var best = 0
        var bestScore = -1.0
        for bin in 0..<bins {
            let score = histogram[bin] + 0.5 * (histogram[(bin + bins - 1) % bins] + histogram[(bin + 1) % bins])
            if score > bestScore {
                bestScore = score
                best = bin
            }
        }
        let centre = -Double.pi + (Double(best) + 0.5) * 2 * Double.pi / Double(bins)
        let window = 30 * Double.pi / 180
        var vectorX = 0.0
        var vectorZ = 0.0
        var mass = 0.0
        var spread = 0.0
        for index in 0..<count {
            if abs(angleDifference(angles[index], centre)) <= window {
                vectorX += weights[index] * cos(angles[index])
                vectorZ += weights[index] * sin(angles[index])
                mass += weights[index]
            }
            let ex = x[index] - meanX
            let ez = z[index] - meanZ
            spread += weights[index] * (ex * ex + ez * ez)
        }
        let order = (0..<count).sorted { distances[$0] < distances[$1] }
        var cumulative = 0.0
        var median = distances[order[count - 1]]
        for index in order {
            cumulative += weights[index]
            if cumulative >= 0.5 {
                median = distances[index]
                break
            }
        }
        return Estimate(
            bearing: mass > 0 ? atan2(vectorZ, vectorX) : centre,
            confidence: mass,
            distance: median,
            spread: spread.squareRoot(),
            centre: LocatorPoint(x: meanX, z: meanZ),
            samples: samples
        )
    }

    // MARK: Internals

    private func normalizedWeights() -> [Double] {
        let raw = logWeight.map { exp($0) }
        let total = raw.reduce(0, +)
        guard total > 0, total.isFinite else { return [Double](repeating: 1 / Double(raw.count), count: raw.count) }
        return raw.map { $0 / total }
    }

    private mutating func scatter(_ index: Int, around point: LocatorPoint) {
        let spread = rng.unit() < configuration.radialPriorShare ? rng.unit() : rng.unit().squareRoot()
        let radius = configuration.searchRadius * spread
        let angle = rng.unit() * 2 * Double.pi
        x[index] = point.x + radius * cos(angle)
        z[index] = point.z + radius * sin(angle)
        reference[index] = rng.uniform(configuration.referenceRange)
        exponent[index] = rng.uniform(configuration.exponentRange)
        bodyLoss[index] = rng.uniform(configuration.bodyLossRange)
        height[index] = rng.uniform(configuration.heightRange)
        logWeight[index] = 0
    }

    /// Systematic resampling with jitter, then scatters a few particles afresh.
    private mutating func resample(_ weights: [Double], around point: LocatorPoint) {
        let count = x.count
        let step = 1 / Double(count)
        var position = rng.unit() * step
        var cumulative = weights[0]
        var source = 0
        var picked = [Int](repeating: 0, count: count)
        for index in 0..<count {
            while position > cumulative, source < count - 1 {
                source += 1
                cumulative += weights[source]
            }
            picked[index] = source
            position += step
        }
        let oldX = x, oldZ = z, oldReference = reference, oldExponent = exponent, oldBody = bodyLoss, oldHeight = height
        for index in 0..<count {
            let from = picked[index]
            x[index] = oldX[from] + rng.normal() * configuration.positionJitter
            z[index] = oldZ[from] + rng.normal() * configuration.positionJitter
            reference[index] = clamp(oldReference[from] + rng.normal() * configuration.referenceJitter, configuration.referenceRange)
            exponent[index] = clamp(oldExponent[from] + rng.normal() * configuration.exponentJitter, configuration.exponentRange)
            bodyLoss[index] = clamp(oldBody[from] + rng.normal() * configuration.bodyJitter, configuration.bodyLossRange)
            height[index] = clamp(oldHeight[from] + rng.normal() * configuration.heightJitter, configuration.heightRange)
            logWeight[index] = 0
        }
        let fresh = Int(Double(count) * configuration.injection)
        for _ in 0..<fresh { scatter(Int(rng.next() % UInt64(count)), around: point) }
    }
}

/// Signed difference `a - b` wrapped to -π...π.
public func angleDifference(_ a: Double, _ b: Double) -> Double {
    var value = (a - b).truncatingRemainder(dividingBy: 2 * Double.pi)
    if value > Double.pi { value -= 2 * Double.pi }
    if value < -Double.pi { value += 2 * Double.pi }
    return value
}

private func clamp(_ value: Double, _ range: ClosedRange<Double>) -> Double {
    min(max(value, range.lowerBound), range.upperBound)
}

/// Small deterministic generator so the filter is reproducible in tests.
struct SplitMix64: RandomNumberGenerator, Sendable {
    private var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }

    /// Uniform in [0, 1).
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }

    mutating func uniform(_ range: ClosedRange<Double>) -> Double {
        range.lowerBound + unit() * (range.upperBound - range.lowerBound)
    }

    /// Standard normal (Box–Muller).
    mutating func normal() -> Double {
        let u1 = max(unit(), 1e-12)
        let u2 = unit()
        return (-2 * log(u1)).squareRoot() * cos(2 * Double.pi * u2)
    }
}
