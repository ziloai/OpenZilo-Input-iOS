import Foundation
import XCTest
@testable import OpenZiloGesture

final class GestureEndpointTests: XCTestCase {
    /// 100 Hz samples; `motion(t)` gives the gyro z rate in dps.
    private func samples(seconds: Double, motion: (Double) -> Double) -> [MotionSample] {
        (0..<Int(seconds * 100)).map { index in
            let t = Double(index) / 100
            return MotionSample(time: t, accel: [0, 0, 1], gyro: [0, 0, motion(t)])
        }
    }

    /// Feeds 32-sample batches like the ring and returns the time of the last sample in the
    /// batch where the detector reached a final state.
    private func run(_ all: [MotionSample]) -> (GestureEndpointDetector.State, Double?) {
        var detector = GestureEndpointDetector()
        var index = 0
        while index < all.count {
            let batch = Array(all[index..<min(index + 32, all.count)])
            index += 32
            let state = detector.add(batch)
            if state == .finished || state == .noMovement { return (state, batch.last?.time) }
        }
        return (detector.state, nil)
    }

    private func bell(_ t: Double, start: Double, duration: Double, peak: Double = 400) -> Double {
        let u = (t - start) / duration
        return u >= 0 && u <= 1 ? peak * sin(Double.pi * u) * sin(Double.pi * u) : 0
    }

    func testStopsShortlyAfterTheMovement() throws {
        // Movement from 0.4 s to 1.1 s.
        let (state, at) = run(samples(seconds: 2.2) { self.bell($0, start: 0.4, duration: 0.7) })
        XCTAssertEqual(state, .finished)
        let time = try XCTUnwrap(at)
        // Still for 0.3 s, plus up to one 0.32 s batch.
        XCTAssertGreaterThan(time, 1.2)
        XCTAssertLessThan(time, 1.8, "stopped at \(time) s instead of waiting for the full window")
    }

    func testGivesUpWithoutMovement() throws {
        let (state, at) = run(samples(seconds: 2.2) { _ in 0 })
        XCTAssertEqual(state, .noMovement)
        XCTAssertLessThan(try XCTUnwrap(at), 1.9)
    }

    func testEndsAtTheLimitWhenMovementContinues() throws {
        let (state, at) = run(samples(seconds: 3) { 300 + 100 * sin($0 * 9) })
        XCTAssertEqual(state, .finished)
        let time = try XCTUnwrap(at)
        XCTAssertGreaterThanOrEqual(time, GestureEndpointDetector.maximumDuration - 0.01)
        XCTAssertLessThan(time, GestureEndpointDetector.maximumDuration + 0.35)
    }

    func testIgnoresAShortBumpBeforeTheGesture() throws {
        let (state, at) = run(samples(seconds: 2.2) { t in
            self.bell(t, start: 0.1, duration: 0.08, peak: 600) + self.bell(t, start: 0.6, duration: 0.6)
        })
        XCTAssertEqual(state, .finished)
        // Not right after the bump, but after the gesture ending at 1.2 s.
        XCTAssertGreaterThan(try XCTUnwrap(at), 1.4)
    }
}
