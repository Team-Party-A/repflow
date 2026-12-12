import XCTest

@testable import RepFlowWatch

final class MotionPulseRepCounterTests: XCTestCase {
    func testEveryExposedTrialCanCountContinuousPulsesAndSaveCorrectedReps() throws {
        let trials = AutomaticRepExercise.allCases.filter(\.isTrial)
        XCTAssertEqual(trials.count, 19)
        for exercise in trials {
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(
                UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: file) }
            let training = ManualTraining(fileURL: file)
            training.startSet(exerciseID: exercise.rawValue, automaticCurl: true)
            let set = try XCTUnwrap(training.current?.candidate)
            let sampling = RepSampling()
            sampling.reset(for: set.id, mode: exercise)
            let profile = try XCTUnwrap(exercise.pulseProfile)
            let input = pulses(profile: profile)
            for (index, acceleration) in input.enumerated() {
                sampling.append(
                    .init(
                        timestamp: Double(index) * 0.02, userAccelerationG: acceleration,
                        rotationRateRadS: .zero, gravityG: .zero), for: set.id)
            }
            XCTAssertEqual(sampling.count, 3, exercise.rawValue)
            sampling.stop()
            guard case .stopped(let end) = sampling.phase else { return XCTFail("应结束计次") }
            training.freezeAutomaticCount(setID: set.id, estimate: sampling.count, at: end)
            training.adjustReps(by: 1)
            training.saveSet()
            let data = try XCTUnwrap(training.current?.readyMessages.first?.payload)
            let message = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertEqual(message["exercise_id"] as? String, exercise.rawValue)
            XCTAssertEqual(message["estimated_rep_count"] as? Int, 3)
            XCTAssertEqual(message["final_rep_count"] as? Int, 4)
            XCTAssertNil(message["rep_metrics"])
        }
    }

    func testRestPartialPulseAndGapDoNotAddReps() throws {
        let profile = try XCTUnwrap(AutomaticRepExercise.squat.pulseProfile)
        var counter = MotionPulseRepCounter(profile: profile)
        for index in 0..<150 {
            counter.append(at: Double(index) * 0.02, totalAccelerationG: .init(0, 0, 1))
        }
        XCTAssertEqual(counter.count, 0)
        for index in 150..<165 {
            counter.append(at: Double(index) * 0.02, totalAccelerationG: .init(0, 0, 1.6))
        }
        XCTAssertEqual(counter.count, 0)
        counter.append(at: 4, totalAccelerationG: .init(0, 0, 1))
        XCTAssertEqual(counter.gapCount, 1)
        XCTAssertEqual(counter.finish(), 0)
        XCTAssertEqual(counter.finish(), 0)
    }

    func testTrialExerciseStillAcceptsManualSet() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        let training = ManualTraining(fileURL: file)
        training.startSet(exerciseID: "dumbbell_squat", automaticCurl: false)
        training.endSet()
        training.adjustReps(by: 1)
        training.saveSet()
        XCTAssertEqual(training.current?.sets.first?.reps, 1)
        XCTAssertTrue(training.current?.readyMessages.isEmpty == true)
    }

    private func pulses(profile: MotionPulseRepCounter.Profile) -> [SIMD3<Double>] {
        let rest = SIMD3<Double>(1, 0, 0)
        let motion: SIMD3<Double>
        switch profile.signal {
        case .accelerationMagnitude: motion = .init(1 + 0.65 * profile.polarity, 0, 0)
        case .forearmInclination, .relativeInclination: motion = .init(0, 0, 1)
        }
        let cycle = Array(repeating: motion, count: 32) + Array(repeating: rest, count: 66)
        return Array(repeating: rest, count: 25) + cycle + cycle + cycle
    }
}
