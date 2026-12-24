import XCTest

@testable import RepFlowWatch

final class CurlRepCounterTests: XCTestCase {
    private var counter = CurlRepCounter()
    private var tick = 0

    private func append(rate: Double, frames: Int, gravity: SIMD3<Double> = .zero) {
        for _ in 0..<frames {
            counter.append(
                .init(
                    timestamp: Double(tick) / 50, userAccelerationG: .zero,
                    rotationRateRadS: SIMD3(0, -rate, 0), gravityG: gravity))
            tick += 1
        }
    }

    private func lift() {
        append(rate: 0, frames: 15)
        append(rate: 2, frames: 30)
    }

    private func lower() {
        append(rate: -2, frames: 30)
        append(rate: 0, frames: 15)
    }

    func testCountsEachCompletedCycleDuringTheSet() {
        for expected in 1...2 {
            lift()
            XCTAssertEqual(counter.count, expected - 1)
            lower()
            XCTAssertEqual(counter.count, expected)
        }
    }

    func testConsecutiveCurlsWithPartialReturnsCountDuringTheSet() {
        for bottom in [0.0, 10, 15, 20, 25, 28, 30, 35, 40] {
            counter.reset()
            tick = 0
            append(rate: 0, frames: 50, gravity: .init(1, 0, 0))
            var previous = 0.0
            // Half a cosine over 1.2 s at 50 Hz, as in the #210 reproduction.
            func rotate(from: Double, to: Double) {
                for frame in 0..<60 {
                    let fraction = (1 - cos(.pi * Double(frame) / 60)) / 2
                    let angle = (from + (to - from) * fraction) * .pi / 180
                    let rate = (angle - previous) * 50
                    append(rate: rate, frames: 1, gravity: .init(cos(angle), 0, sin(angle)))
                    previous = angle
                }
            }

            for index in 0..<10 {
                rotate(from: index == 0 ? 0 : bottom, to: 130)
                XCTAssertEqual(counter.count, index, "bottom = \(bottom)°, lift \(index + 1)")
                rotate(from: 130, to: index == 9 ? 0 : bottom)
            }
            append(rate: -previous * 50, frames: 1, gravity: .init(1, 0, 0))
            append(rate: 0, frames: 49, gravity: .init(1, 0, 0))
            XCTAssertEqual(counter.count, 10)
            XCTAssertEqual(counter.finish(), 10)
            XCTAssertTrue(counter.metrics.allSatisfy(\.isValid))
            for (rep, next) in zip(counter.reps, counter.reps.dropFirst()) {
                XCTAssertLessThanOrEqual(rep.endedAt, next.startedAt)
            }
        }
    }

    func testPartialReturnWithPauseAndWobbleNeedsAnotherLift() {
        lift()
        append(rate: -2, frames: 20)
        append(rate: 0, frames: 50)
        for _ in 0..<3 {
            append(rate: 3, frames: 6)
            append(rate: -3, frames: 6)
            append(rate: 0, frames: 15)
        }
        XCTAssertEqual(counter.count, 0)
        append(rate: -2, frames: 10)
        append(rate: 0, frames: 15)
        XCTAssertEqual(counter.finish(), 1)
    }

    func testPartialReturnDoesNotCarryAcrossAGap() {
        lift()
        append(rate: -2, frames: 20)
        append(rate: 0, frames: 15)
        tick += 20
        lift()
        XCTAssertEqual(counter.count, 0)
        lower()
        XCTAssertEqual(counter.gapCount, 1)
        XCTAssertEqual(counter.finish(), 1)
    }

    func testConfirmedRepsIncludeOrderedTimingAndAmplitude() {
        lift()
        lower()
        lift()
        lower()

        XCTAssertEqual(counter.reps.count, 2)
        XCTAssertEqual(counter.metrics.map(\.index), [1, 2])
        for (rep, metric) in zip(counter.reps, counter.metrics) {
            XCTAssertLessThan(rep.startedAt, rep.peakAt)
            XCTAssertLessThan(rep.peakAt, rep.endedAt)
            XCTAssertTrue(metric.isValid)
            XCTAssertEqual(metric.duration, rep.endedAt - rep.startedAt, accuracy: 0.001)
            XCTAssertGreaterThan(metric.amplitudeDegrees, 25)
        }
        XCTAssertLessThan(counter.reps[0].endedAt, counter.reps[1].startedAt)
    }

    func testRepAnalysisShortStableAndFatiguedGroups() throws {
        let steady = RepMetric(index: 1, liftSeconds: 0.5, lowerSeconds: 0.5, amplitudeDegrees: 80)
        XCTAssertNil(RepAnalysis(metrics: [steady, steady]))
        let stable = try XCTUnwrap(RepAnalysis(metrics: Array(repeating: steady, count: 3)))
        XCTAssertEqual(stable.tempoVariation, 0, accuracy: 0.0001)
        XCTAssertEqual(stable.hint, "节奏稳定")

        let shallow = RepMetric(index: 3, liftSeconds: 0.5, lowerSeconds: 0.5, amplitudeDegrees: 60)
        let amplitude = try XCTUnwrap(RepAnalysis(metrics: [steady, steady, shallow]))
        XCTAssertEqual(amplitude.amplitudeChange, -0.25, accuracy: 0.0001)
        XCTAssertTrue(amplitude.hint.contains("幅度下降"))

        let slow = RepMetric(index: 3, liftSeconds: 0.7, lowerSeconds: 0.8, amplitudeDegrees: 80)
        let tempo = try XCTUnwrap(RepAnalysis(metrics: [steady, steady, slow]))
        XCTAssertEqual(tempo.durationChange, 0.5, accuracy: 0.0001)
        XCTAssertGreaterThan(tempo.tempoVariation, 0)
        XCTAssertTrue(tempo.hint.contains("用时增加"))
    }

    func testTopHoldAndPartialReturnDoNotCount() {
        lift()
        append(rate: 0, frames: 40)
        append(rate: -2, frames: 8)
        append(rate: 0, frames: 20)
        XCTAssertEqual(counter.finish(), 0)
    }

    func testPauseAtTopStillAllowsAFullReturn() {
        lift()
        append(rate: 0, frames: 40)
        XCTAssertEqual(counter.count, 0)
        lower()
        XCTAssertEqual(counter.finish(), 1)
    }

    func testFinishFreezesTheEstimateEvenIfSamplesArriveLater() {
        lift()
        lower()
        lift()
        XCTAssertEqual(counter.finish(), 1)
        lower()
        XCTAssertEqual(counter.finish(), 1)
    }

    func testGapKeepsConfirmedCountButDiscardsThePartialCycle() {
        lift()
        lower()
        lift()
        tick += 20
        lower()
        XCTAssertEqual(counter.gapCount, 1)
        XCTAssertEqual(counter.count, 1)
        lift()
        lower()
        XCTAssertEqual(counter.finish(), 2)
    }

    func testResetStartsAnEmptyGroupOnANewTimeAxis() {
        lift()
        lower()
        tick += 20
        append(rate: 0, frames: 1)
        XCTAssertEqual(counter.gapCount, 1)
        XCTAssertEqual(counter.finish(), 1)
        counter.reset()
        tick = 0
        XCTAssertEqual(counter.count, 0)
        XCTAssertEqual(counter.gapCount, 0)
        XCTAssertTrue(counter.metrics.isEmpty)
        lift()
        lower()
        XCTAssertEqual(counter.finish(), 1)
    }
}
