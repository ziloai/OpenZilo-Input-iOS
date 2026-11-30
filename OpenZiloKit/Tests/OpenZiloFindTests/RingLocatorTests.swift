import Foundation
import XCTest
@testable import OpenZiloFind

/// A ring in a simulated room with fading and body shadowing.
private struct SimulatedRoom {
    let ring: LocatorPoint
    let reference: Double
    let exponent: Double
    let bodyLoss: Double
    var rng: SplitMix64

    mutating func rssi(at point: LocatorPoint, heading: Double) -> Double {
        let dx = ring.x - point.x
        let dz = ring.z - point.z
        let flat = max((dx * dx + dz * dz).squareRoot(), 1e-6)
        let distance = (flat * flat + 0.8 * 0.8).squareRoot()
        let behind = max(0, -(dx * cos(heading) + dz * sin(heading)) / flat)
        // Spatially varying shadowing plus per-sample noise.
        let shadow = 3 * sin(1.3 * point.x + 0.4) * cos(1.1 * point.z - 0.7)
        return reference - 10 * exponent * log10(distance) - bodyLoss * behind + shadow + rng.normal() * 2
    }
}

final class RingLocatorTests: XCTestCase {
    func testAngleDifferenceWraps() {
        XCTAssertEqual(angleDifference(0.1, -0.1), 0.2, accuracy: 1e-9)
        XCTAssertEqual(angleDifference(Double.pi - 0.1, -Double.pi + 0.1), -0.2, accuracy: 1e-9)
        XCTAssertEqual(angleDifference(-Double.pi + 0.1, Double.pi - 0.1), 0.2, accuracy: 1e-9)
    }

    func testSkipsSamplesUntilThePhoneMovesOrTurns() {
        var locator = RingLocator(origin: LocatorPoint(x: 0, z: 0))
        let start = LocatorPoint(x: 0, z: 0)
        XCTAssertTrue(locator.add(.init(position: start, heading: 0, rssi: -70, time: 0)))
        XCTAssertFalse(locator.add(.init(position: LocatorPoint(x: 0.1, z: 0), heading: 0.1, rssi: -70, time: 0.5)))
        XCTAssertTrue(locator.add(.init(position: LocatorPoint(x: 0.3, z: 0), heading: 0, rssi: -70, time: 1)))
        XCTAssertTrue(locator.add(.init(position: LocatorPoint(x: 0.3, z: 0), heading: 0.5, rssi: -70, time: 1.5)))
        // Standing still still counts every few seconds.
        XCTAssertTrue(locator.add(.init(position: LocatorPoint(x: 0.3, z: 0), heading: 0.5, rssi: -70, time: 4)))
        XCTAssertEqual(locator.samples, 4)
    }

    func testTurningAroundPointsTowardsTheRing() {
        var room = SimulatedRoom(ring: LocatorPoint(x: -2, z: 4), reference: -58, exponent: 2.2, bodyLoss: 10,
                                 rng: SplitMix64(seed: 11))
        var locator = RingLocator(origin: LocatorPoint(x: 0, z: 0), seed: 3)
        let here = LocatorPoint(x: 0, z: 0)
        // One slow turn: a sample every 30 degrees, twice round.
        for step in 0..<24 {
            let heading = Double(step) * Double.pi / 6
            locator.add(.init(position: here, heading: heading, rssi: room.rssi(at: here, heading: heading),
                              time: Double(step) * 0.6))
        }
        let estimate = locator.estimate(from: here)
        let truth = atan2(4.0, -2.0)
        XCTAssertLessThan(abs(angleDifference(estimate.bearing, truth)), 45 * Double.pi / 180,
                          "bearing \(estimate.bearing), expected \(truth)")
    }

    /// Regression: with the ring next to the phone the distance stayed at the prior's ~9 m.
    func testRingNextToThePhoneIsClose() {
        var room = SimulatedRoom(ring: LocatorPoint(x: 0.15, z: 0.1), reference: -55, exponent: 2.2, bodyLoss: 8,
                                 rng: SplitMix64(seed: 21))
        var locator = RingLocator(origin: LocatorPoint(x: 0, z: 0), seed: 5)
        var position = LocatorPoint(x: 0, z: 0)
        var heading = 0.0
        var time = 0.0
        func sample() {
            locator.add(.init(position: position, heading: heading, rssi: room.rssi(at: position, heading: heading), time: time))
            time += 0.6
        }
        for _ in 0..<14 {
            heading += 2 * Double.pi / 14
            sample()
        }
        for _ in 0..<6 {
            position.x += 0.2
            sample()
        }
        for _ in 0..<6 {
            position.x -= 0.2
            sample()
        }
        let estimate = locator.estimate(from: position)
        XCTAssertLessThan(estimate.distance, 2.5, "distance \(estimate.distance)")
    }

    /// The full flow: turn around once, then follow the arrow. Most runs should end within a
    /// metre and a half of the ring.
    func testFollowingTheArrowFindsTheRing() {
        var found = 0
        let runs = 6
        for seed in 0..<UInt64(runs) {
            var placement = SplitMix64(seed: 100 + seed)
            let distance = 3 + placement.unit() * 5
            let angle = placement.unit() * 2 * Double.pi
            var room = SimulatedRoom(ring: LocatorPoint(x: distance * cos(angle), z: distance * sin(angle)),
                                     reference: -55 - placement.unit() * 10, exponent: 1.9 + placement.unit() * 0.8,
                                     bodyLoss: 6 + placement.unit() * 6, rng: SplitMix64(seed: 200 + seed))
            var locator = RingLocator(origin: LocatorPoint(x: 0, z: 0), seed: 300 + seed)
            var position = LocatorPoint(x: 0, z: 0)
            var heading = placement.unit() * 2 * Double.pi
            var time = 0.0
            let interval = 0.6
            // Turn around in place over about eight seconds.
            for _ in 0..<14 {
                heading += 2 * Double.pi / 14
                locator.add(.init(position: position, heading: heading, rssi: room.rssi(at: position, heading: heading), time: time))
                time += interval
            }
            // Then walk at 0.6 m/s towards the most likely direction.
            while time < 90 {
                if position.distance(to: room.ring) < 1.5 {
                    found += 1
                    break
                }
                let estimate = locator.estimate(from: position)
                heading = estimate.bearing
                position.x += 0.36 * cos(heading)
                position.z += 0.36 * sin(heading)
                locator.add(.init(position: position, heading: heading, rssi: room.rssi(at: position, heading: heading), time: time))
                time += interval
            }
        }
        XCTAssertGreaterThanOrEqual(found, runs - 1, "found the ring in \(found) of \(runs) runs")
    }
}
