import XCTest

@testable import RepFlowWatch

final class MotionPulseRepCounterTests: XCTestCase {
    func testSampleGapBoundaryAcrossAllExercises() {
        for mode in AutomaticRepExercise.allCases {
            for start in [0.0, 2.0, 10_000.0] {
                let sampling = RepSampling()
                let id = UUID()
                sampling.reset(for: id, mode: mode)
                for offset in [0.0, 0.2, 0.4] {
                    sampling.append(
                        .init(
                            timestamp: start + offset, userAccelerationG: .zero,
                            rotationRateRadS: .zero, gravityG: .init(1, 0, 0)), for: id)
                }
                guard case .counting = sampling.phase else {
                    XCTFail("\(mode) interrupted at 200 ms from \(start)")
                    continue
                }
                XCTAssertEqual(sampling.count, 0)
                sampling.append(
                    .init(
                        timestamp: start + 0.601, userAccelerationG: .zero,
                        rotationRateRadS: .zero, gravityG: .init(1, 0, 0)), for: id)
                guard case .interrupted = sampling.phase else {
                    return XCTFail("\(mode) ignored 201 ms gap")
                }
            }
        }
    }

    func testTrialPulsesAtDifferentCadencesAndAmplitudes() throws {
        for mode in AutomaticRepExercise.allCases where mode.isTrial {
            let profile = try XCTUnwrap(mode.pulseProfile)
            for period in [70, 90, 120, 160] {
                for bottom in [0.0, 0.15] {
                    checkPulses(profile, period: period, bottom: bottom, exercise: mode.rawValue)
                }
            }
        }
    }

    private func checkPulses(
        _ profile: MotionPulseRepCounter.Profile, period: Int, bottom: Double, exercise: String
    ) {
        var counter = MotionPulseRepCounter(profile: profile)
        var tick = 0
        func feed(_ strength: Double) {
            let value: SIMD3<Double>
            switch profile.signal {
            case .accelerationMagnitude:
                value = .init(1 + 0.65 * profile.polarity * strength, 0, 0)
            case .forearmInclination, .relativeInclination:
                let angle = strength * Double.pi / 2
                value = .init(cos(angle), 0, sin(angle))
            }
            counter.append(at: 10_000 + Double(tick) / 50, totalAccelerationG: value)
            tick += 1
        }
        for _ in 0..<40 { feed(0) }
        for rep in 1...10 {
            let top = rep.isMultiple(of: 2) ? 0.8 : 1.0
            for frame in 0..<(period / 2) {
                let phase = 4 * Double.pi * Double(frame) / Double(period)
                feed(bottom + (top - bottom) * (1 - cos(phase)) / 2)
            }
            for _ in 0..<(period / 2) { feed(bottom) }
            XCTAssertEqual(counter.count, rep, "\(exercise) at \(period) frames, low \(bottom)")
            if rep == 5 {
                for _ in 0..<100 { feed(bottom) }
                XCTAssertEqual(counter.count, rep, exercise)
            }
        }
        XCTAssertEqual(counter.finish(), 10, exercise)
        XCTAssertEqual(counter.gapCount, 0, exercise)
    }

    func testOneWeakRowCannotAuthorizeAnother() throws {
        let profile = try XCTUnwrap(AutomaticRepExercise.row.pulseProfile)
        var counter = MotionPulseRepCounter(profile: profile)
        var tick = 0
        func feed(_ value: Double) {
            counter.append(at: Double(tick) / 50, totalAccelerationG: .init(value, 0, 0))
            tick += 1
        }
        for _ in 0..<40 { feed(1) }
        // Two strong rows establish the rhythm. Neither later peak clears the normal gate.
        for (top, expected) in [(1.0, 1), (1.0, 2), (0.8, 3), (0.78, 3)] {
            for frame in 0..<70 {
                let phase = 4 * Double.pi * Double(frame) / 70
                let envelope = frame < 35 ? (1 - cos(phase)) / 2 : 0
                feed(1 - 0.65 * (0.15 + (top - 0.15) * envelope))
            }
            XCTAssertEqual(counter.count, expected)
        }
    }

    func testBenchPressMinimumSeparation() throws {
        let profile = try XCTUnwrap(AutomaticRepExercise.benchPress.pulseProfile)
        for period in [43, 44, 45] {
            var counts: [Int] = []
            for start in [0.0, 123_456.0] {
                var counter = MotionPulseRepCounter(profile: profile)
                for tick in 0..<(80 + 10 * period) {
                    let index = tick - 40
                    let active = index >= 0 && index < 10 * period && index % period < 15
                    counter.append(
                        at: start + Double(tick) / 50,
                        totalAccelerationG: .init(active ? 1.65 : 1, 0, 0))
                }
                counts.append(counter.finish())
            }
            XCTAssertEqual(counts[0], counts[1])
            // The gate uses filtered threshold crossings, which can shift by a frame
            // as the baseline settles. At 44 frames, only some crossings are too close.
            switch period {
            case 43: XCTAssertEqual(counts[0], 5)
            case 44: XCTAssertTrue((5..<10).contains(counts[0]))
            default: XCTAssertEqual(counts[0], 10)
            }
        }
    }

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
