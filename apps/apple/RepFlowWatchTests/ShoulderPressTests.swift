import XCTest

@testable import RepFlowWatch

final class ShoulderPressTests: XCTestCase {
    private func samples(
        _ phases: [(Double, Int)], gravity: SIMD3<Double> = .init(-1, 0, 0),
        rotation: Double = 1, startingAt start: Double = 0
    ) -> [CurlRepCounter.Sample] {
        var ticks = 0
        return phases.flatMap { acceleration, frames in
            (0..<frames).map { _ in
                defer { ticks += 1 }
                return CurlRepCounter.Sample(
                    timestamp: start + Double(ticks) / 50,
                    userAccelerationG: -gravity * acceleration,
                    rotationRateRadS: .init(0, rotation, 0), gravityG: gravity)
            }
        }
    }

    private let cycle: [(Double, Int)] = [(0.45, 13), (-0.52, 11), (0, 16)]

    func testContinuousShoulderPressesWithEitherForearmAxisSign() {
        for sign in [-1.0, 1.0] {
            var counter = ShoulderPressRepCounter()
            for sample in samples(cycle + cycle + cycle, gravity: .init(sign, 0, 0)) {
                counter.append(sample)
            }
            XCTAssertEqual(counter.count, 3)
            XCTAssertEqual(counter.finish(), 3)
            for sample in samples(cycle, startingAt: 4) { counter.append(sample) }
            XCTAssertEqual(counter.count, 3)
        }
    }

    func testRejectsIncompletePushBrakingAloneAndInadequateEvidence() {
        var incomplete = ShoulderPressRepCounter()
        for sample in samples([(0.45, 13), (-0.52, 11)]) { incomplete.append(sample) }
        XCTAssertEqual(incomplete.finish(), 0)

        var brakingOnly = ShoulderPressRepCounter()
        for sample in samples([(-0.52, 11), (0, 16), (0, 30)]) { brakingOnly.append(sample) }
        XCTAssertEqual(brakingOnly.count, 0)

        var lowForearm = ShoulderPressRepCounter()
        for sample in samples(cycle, gravity: .init(0, 0, -1)) { lowForearm.append(sample) }
        XCTAssertEqual(lowForearm.count, 0)

        var stationary = ShoulderPressRepCounter()
        for sample in samples(cycle, rotation: 0) { stationary.append(sample) }
        XCTAssertEqual(stationary.count, 0)
    }

    func testGapCannotCompletePendingRepOrErasePreviousCount() {
        var counter = ShoulderPressRepCounter()
        for sample in samples(cycle + [(0.45, 13)]) { counter.append(sample) }
        for sample in samples([(-0.52, 11), (0, 16)], startingAt: 1.5) {
            counter.append(sample)
        }
        XCTAssertEqual(counter.gapCount, 1)
        XCTAssertEqual(counter.count, 1)
    }

    func testShoulderPressSamplingCanSaveCorrectedCountUsingExistingMessage() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let training = ManualTraining(fileURL: file)
        training.startSet(
            exerciseID: "dumbbell_shoulder_press", automaticCurl: true, weightGrams: 5000)
        let id = try XCTUnwrap(training.current?.candidate?.id)
        let sampling = RepSampling()
        sampling.reset(for: id, mode: .shoulderPress)
        for sample in samples(cycle + cycle) { sampling.append(sample, for: id) }
        XCTAssertEqual(sampling.count, 2)
        XCTAssertTrue(sampling.metrics.isEmpty)
        sampling.stop()
        guard case .stopped(let end) = sampling.phase else { return XCTFail("应结束采样") }

        training.freezeAutomaticCount(setID: id, estimate: sampling.count, at: end)
        training.adjustReps(by: 1)
        training.saveSet()
        let payload = try XCTUnwrap(training.current?.readyMessages.first?.payload)
        let fields = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: Any])
        XCTAssertEqual(fields["exercise_id"] as? String, "dumbbell_shoulder_press")
        XCTAssertEqual(fields["estimated_rep_count"] as? Int, 2)
        XCTAssertEqual(fields["final_rep_count"] as? Int, 3)
        XCTAssertEqual(fields["weight_grams"] as? Int, 5000)
        XCTAssertNil(fields["rep_metrics"])
    }
}
