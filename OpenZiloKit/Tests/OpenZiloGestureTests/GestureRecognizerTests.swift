import Foundation
import XCTest
@testable import OpenZiloGesture

/// Deterministic generator for synthetic captures.
private struct Generator {
    var state: UInt64

    mutating func next() -> Double {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return Double((z ^ (z >> 31)) >> 11) / Double(1 << 53)
    }

    mutating func uniform(_ low: Double, _ high: Double) -> Double { low + next() * (high - low) }

    mutating func normal() -> Double {
        let u1 = max(next(), 1e-12)
        return (-2 * log(u1)).squareRoot() * cos(2 * Double.pi * next())
    }
}

private enum Kind: CaseIterable {
    case swipeLeft, swipeRight, flickUp, circle, shake, wristRoll
}

/// A 2.2 s capture at 100 Hz with the gesture somewhere in the middle, varied in speed,
/// size and timing, with sensor noise and a slightly tilted ring.
private func capture(_ kind: Kind?, _ g: inout Generator) -> [MotionSample] {
    let duration = g.uniform(0.6, 1.0)
    let start = g.uniform(0.3, 2.2 - duration - 0.2)
    let size = g.uniform(0.75, 1.3)
    let tilt = (g.uniform(-0.15, 0.15), g.uniform(-0.15, 0.15))
    var samples: [MotionSample] = []
    for index in 0..<220 {
        let t = Double(index) / 100
        let u = (t - start) / duration
        var gyro = [0.0, 0.0, 0.0]
        var accel = [tilt.0, tilt.1, 1.0]
        if let kind, u >= 0, u <= 1 {
            let bell = sin(Double.pi * u) * sin(Double.pi * u)
            let swing = sin(2 * Double.pi * u)
            switch kind {
            case .swipeLeft:
                gyro[2] = 400 * size * bell
                accel[0] -= 0.8 * size * swing
            case .swipeRight:
                gyro[2] = -400 * size * bell
                accel[0] += 0.8 * size * swing
            case .flickUp:
                gyro[0] = 450 * size * bell
                accel[1] += 0.7 * size * swing
            case .circle:
                gyro[0] = 250 * size * sin(2 * Double.pi * u)
                gyro[1] = 250 * size * cos(2 * Double.pi * u) * sin(Double.pi * u)
            case .shake:
                accel[1] += 1.4 * size * sin(6 * Double.pi * u)
                gyro[2] = 60 * size * sin(6 * Double.pi * u)
            case .wristRoll:
                gyro[1] = 380 * size * sin(2 * Double.pi * u)
            }
        }
        for axis in 0..<3 {
            gyro[axis] += g.normal() * 4
            accel[axis] += g.normal() * 0.02
        }
        samples.append(MotionSample(time: t, accel: accel, gyro: gyro))
    }
    return samples
}

/// Everyday movement that is not one of the gestures: slow drifting rotation and a bump.
private func distractor(_ g: inout Generator) -> [MotionSample] {
    let phase = g.uniform(0, 2 * Double.pi)
    let axis = Int(g.uniform(0, 3)) % 3
    return (0..<220).map { index in
        let t = Double(index) / 100
        var gyro = [0.0, 0.0, 0.0]
        gyro[axis] = 150 * sin(1.3 * Double.pi * t + phase)
        gyro[(axis + 1) % 3] = 90 * sin(2.1 * Double.pi * t)
        var accel = [0.0, 0.0, 1.0]
        accel[(axis + 2) % 3] += 0.5 * sin(3.1 * Double.pi * t + phase)
        for k in 0..<3 {
            gyro[k] += g.normal() * 4
            accel[k] += g.normal() * 0.02
        }
        return MotionSample(time: t, accel: accel, gyro: gyro)
    }
}

final class GestureRecognizerTests: XCTestCase {
    private let ids = Dictionary(uniqueKeysWithValues: Kind.allCases.map { ($0, UUID()) })

    private func train(_ g: inout Generator, perGesture: Int = 5) throws -> GestureRecognizer {
        var templates: [GestureTemplate] = []
        for kind in Kind.allCases {
            for _ in 0..<perGesture {
                templates.append(GestureTemplate(gestureId: ids[kind]!, frames: try GestureFeatures.frames(from: capture(kind, &g))))
            }
        }
        return GestureRecognizer(templates: templates)
    }

    func testStillCaptureHasNoMovement() {
        var g = Generator(state: 1)
        XCTAssertThrowsError(try GestureFeatures.frames(from: capture(nil, &g))) { error in
            XCTAssertEqual(error as? GestureFeatures.Failure, .noMovement)
        }
    }

    func testTrimsStillnessAroundTheGesture() throws {
        var g = Generator(state: 2)
        let frames = try GestureFeatures.frames(from: capture(.swipeLeft, &g))
        // 0.6–1.0 s of movement plus margins, out of a 2.2 s capture.
        XCTAssertLessThan(Double(frames.count) / GestureFeatures.rate, 1.6)
        XCTAssertGreaterThan(Double(frames.count) / GestureFeatures.rate, 0.4)
    }

    func testDTWIsZeroForIdenticalAndTolerantToSpeed() {
        let a = (0..<50).map { [sin(Double($0) / 8), 0.0] }
        let slower = (0..<75).map { [sin(Double($0) / 12), 0.0] }
        let other = (0..<50).map { [-sin(Double($0) / 8), 0.0] }
        XCTAssertEqual(dtwDistance(a, a), 0, accuracy: 1e-12)
        XCTAssertLessThan(dtwDistance(a, slower), dtwDistance(a, other) / 3)
    }

    func testRecognizesTrainedGestures() throws {
        var g = Generator(state: 7)
        let recognizer = try train(&g)
        var correct = 0
        var wrong = 0
        var total = 0
        for kind in Kind.allCases {
            for _ in 0..<20 {
                total += 1
                let result = recognizer.recognize(try GestureFeatures.frames(from: capture(kind, &g)))
                if result.gestureId == ids[kind] {
                    correct += 1
                } else if result.gestureId != nil {
                    wrong += 1
                }
            }
        }
        let accuracy = Double(correct) / Double(total)
        XCTAssertGreaterThanOrEqual(accuracy, 0.9, "accuracy \(accuracy), wrong \(wrong) of \(total)")
        // A wrong action is worse than none: misrecognitions must be rare.
        XCTAssertLessThanOrEqual(Double(wrong) / Double(total), 0.03, "wrong \(wrong) of \(total)")
    }

    func testRejectsMostEverydayMovement() throws {
        var g = Generator(state: 9)
        let recognizer = try train(&g)
        var accepted = 0
        let trials = 40
        for _ in 0..<trials {
            guard let frames = try? GestureFeatures.frames(from: distractor(&g)) else { continue }
            if recognizer.recognize(frames).gestureId != nil { accepted += 1 }
        }
        XCTAssertLessThanOrEqual(accepted, trials / 5, "accepted \(accepted) of \(trials) non-gestures")
    }

    func testQualityFlagsConfusableGestures() throws {
        var g = Generator(state: 11)
        let left = UUID()
        let alsoLeft = UUID()
        var templates: [GestureTemplate] = []
        for _ in 0..<4 {
            templates.append(GestureTemplate(gestureId: left, frames: try GestureFeatures.frames(from: capture(.swipeLeft, &g))))
            templates.append(GestureTemplate(gestureId: alsoLeft, frames: try GestureFeatures.frames(from: capture(.swipeLeft, &g))))
        }
        let quality = GestureRecognizer(templates: templates).quality()
        XCTAssertLessThan(quality.accuracy, 0.9)
        XCTAssertFalse(quality.confusions.isEmpty)

        let distinct = try train(&g, perGesture: 4).quality()
        XCTAssertGreaterThanOrEqual(distinct.accuracy, 0.9)
    }

    func testConvertsRawRingSamples() {
        let sample = MotionSample(timeMs: 1500, rawAccel: [2048, 0, -2048], rawGyro: [16384, 0, 0],
                                  accelRangeG: 16, gyroRangeDps: 2000)
        XCTAssertEqual(sample.time, 1.5)
        XCTAssertEqual(sample.accel[0], 1, accuracy: 1e-9)
        XCTAssertEqual(sample.accel[2], -1, accuracy: 1e-9)
        XCTAssertEqual(sample.gyro[0], 1000, accuracy: 1e-9)
    }
}
