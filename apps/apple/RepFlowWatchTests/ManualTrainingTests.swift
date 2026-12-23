import XCTest

@testable import RepFlowWatch

final class ManualTrainingTests: XCTestCase {
    private var fileURL: URL!
    private let start = Date(timeIntervalSince1970: 1_790_000_000)

    override func setUpWithError() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(
            UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        fileURL = directory.appendingPathComponent("manual-training.json")
    }

    override func tearDownWithError() throws {
        try FileManager.default.removeItem(at: fileURL.deletingLastPathComponent())
    }

    func testAutomaticSetNumberAdvancesOnlyAfterSave() throws {
        let training = ManualTraining(fileURL: fileURL)
        XCTAssertEqual(training.currentSetNumber, 1)
        training.startSet(exerciseID: "dumbbell_curl", automaticCurl: true)
        XCTAssertEqual(training.currentSetNumber, 1)
        let id = try XCTUnwrap(training.current?.candidate?.id)
        training.freezeAutomaticCount(setID: id, estimate: 5, at: Date())
        XCTAssertEqual(training.currentSetNumber, 1)
        training.saveSet()
        XCTAssertEqual(training.currentSetNumber, 2)
        training.startSet(exerciseID: "dumbbell_curl", automaticCurl: true)
        XCTAssertEqual(training.phase, .active)
        XCTAssertEqual(training.currentSetNumber, 2)
        training.discardSet()
        XCTAssertEqual(training.currentSetNumber, 2)
        training.finishWorkout()
        training.prepareNewWorkout()
        XCTAssertEqual(training.currentSetNumber, 1)
    }

    func testWeightButtonsPreserveExactInputAndDistinguishZeroFromBlank() throws {
        var text = ""
        for _ in 0..<10 { text = try XCTUnwrap(WeightAdjustment.increase.applying(to: text)) }
        XCTAssertEqual(try SetInput.weightGrams(from: text), 5000)
        XCTAssertEqual(WeightAdjustment.decrease.applying(to: "5.125"), "4.625")
        XCTAssertEqual(WeightAdjustment.decrease.applying(to: "0.25"), "0")
        XCTAssertEqual(WeightAdjustment.decrease.applying(to: "0"), "")
        XCTAssertNil(WeightAdjustment.decrease.applying(to: ""))
        XCTAssertEqual(WeightAdjustment.increase.applying(to: "999.9"), "1000")
        XCTAssertNil(WeightAdjustment.increase.applying(to: "1000"))
        XCTAssertNil(WeightAdjustment.increase.applying(to: "1.2.3"))
    }

    func testAllSharedExercisesCanCompleteManualSetsWithoutDuplicateSaves() throws {
        let training = ManualTraining(fileURL: fileURL)
        XCTAssertTrue(training.storageReady)
        training.startSet(exerciseID: "unknown", at: start)
        XCTAssertEqual(training.phase, .choose)
        for exercise in ExerciseCatalog.all {
            training.startSet(exerciseID: exercise.id, at: start)
            let candidateID = training.current?.candidate?.id
            training.startSet(exerciseID: "push_up", at: start)
            XCTAssertEqual(training.current?.candidate?.id, candidateID)
            training.adjustReps(by: 1)
            XCTAssertEqual(training.current?.candidate?.reps, 1)
            training.endSet(at: start.addingTimeInterval(30))
            training.adjustReps(by: -1)
            training.saveSet()
            XCTAssertEqual(training.phase, .review)
            XCTAssertEqual(training.current?.candidate?.reps, 0)
            training.adjustReps(by: 1)
            training.saveSet()
            training.saveSet()
            XCTAssertEqual(training.phase, .rest)
        }
        XCTAssertEqual(training.current?.sets.map(\.exerciseID), ExerciseCatalog.all.map(\.id))
        XCTAssertEqual(training.current?.sets.count, ExerciseCatalog.all.count)
        XCTAssertEqual(training.current?.totalReps, ExerciseCatalog.all.count)
        XCTAssertEqual(
            ManualTraining(fileURL: fileURL).current?.totalReps, ExerciseCatalog.all.count)
    }

    func testRestartRestoresCandidateThenSavedWorkoutAndKeepsHistory() throws {
        var training = ManualTraining(fileURL: fileURL)
        training.startSet(exerciseID: "dumbbell_curl", at: start)
        let workoutID = training.current?.id
        let setID = training.current?.candidate?.id
        training = ManualTraining(fileURL: fileURL)
        XCTAssertEqual(training.phase, .active)
        XCTAssertEqual(training.current?.candidate?.id, setID)
        training.endSet(at: start.addingTimeInterval(10))
        training.adjustReps(by: 1)
        training.adjustReps(by: 1)
        training = ManualTraining(fileURL: fileURL)
        XCTAssertEqual(training.phase, .review)
        XCTAssertEqual(training.current?.candidate?.reps, 2)
        training.saveSet()
        training.finishWorkout(at: start.addingTimeInterval(20))
        training = ManualTraining(fileURL: fileURL)
        XCTAssertEqual(training.phase, .summary)
        XCTAssertEqual(training.current?.sets.first?.id, setID)
        XCTAssertEqual(training.current?.totalReps, 2)
        training.prepareNewWorkout()
        training.startSet(exerciseID: "deadlift", at: start.addingTimeInterval(30))
        XCTAssertNotEqual(training.current?.id, workoutID)
        XCTAssertEqual(training.snapshot.workouts.first?.totalReps, 2)
        XCTAssertEqual(training.current?.candidate?.reps, 0)
    }

    func testManualExerciseCountsWhileTrainingAndRestoresSavedReps() {
        let training = ManualTraining(fileURL: fileURL)
        training.startSet(exerciseID: "machine_crunch", automaticCurl: false, at: start)
        training.adjustReps(by: -1)
        XCTAssertEqual(training.current?.candidate?.reps, 0)
        training.adjustReps(by: 1)
        training.adjustReps(by: 1)
        training.endSet(at: start.addingTimeInterval(10))
        XCTAssertEqual(training.current?.candidate?.reps, 2)
        training.adjustReps(by: -1)
        training.saveSet()
        let restored = ManualTraining(fileURL: fileURL)
        XCTAssertEqual(restored.current?.sets.first?.reps, 1)
        XCTAssertTrue(restored.current?.readyMessages.isEmpty == true)
    }

    func testFailedSaveAndEndKeepCandidateAndDiskUntilRetry() throws {
        var failWrite = false
        let training = ManualTraining(
            fileURL: fileURL,
            write: { data, url in
                if failWrite { throw CocoaError(.fileWriteOutOfSpace) }
                try data.write(to: url, options: .atomic)
            })
        training.startSet(exerciseID: "push_up", at: start)
        training.endSet(at: start.addingTimeInterval(10))
        training.adjustReps(by: 1)
        let savedData = try Data(contentsOf: fileURL)
        failWrite = true
        training.saveSet()
        XCTAssertEqual(training.phase, .review)
        XCTAssertEqual(training.current?.candidate?.reps, 1)
        XCTAssertEqual(training.current?.sets.count, 0)
        XCTAssertEqual(try Data(contentsOf: fileURL), savedData)
        XCTAssertTrue(training.errorMessage.contains("保存失败"))
        training.finishWorkout(discardCandidate: true, at: start.addingTimeInterval(20))
        XCTAssertEqual(training.phase, .review)
        XCTAssertNotNil(training.current?.candidate)
        XCTAssertNil(training.current?.endedAt)
        failWrite = false
        training.saveSet()
        training.saveSet()
        XCTAssertEqual(training.current?.sets.count, 1)
        XCTAssertEqual(training.errorMessage, "")
    }

    func testEndRequiresExplicitDiscardAndNeverDeletesConfirmedSets() throws {
        let training = ManualTraining(fileURL: fileURL)
        training.startSet(exerciseID: "bench_press", at: start)
        training.endSet(at: start.addingTimeInterval(10))
        training.adjustReps(by: 1)
        training.saveSet()
        let savedID = training.current?.sets.first?.id
        training.startSet(exerciseID: "pull_up", at: start.addingTimeInterval(20))
        training.finishWorkout(at: start.addingTimeInterval(30))
        XCTAssertEqual(training.phase, .active)
        training.endSet(at: start.addingTimeInterval(30))
        training.finishWorkout(at: start.addingTimeInterval(40))
        XCTAssertEqual(training.phase, .review)
        training.finishWorkout(discardCandidate: true, at: start.addingTimeInterval(40))
        XCTAssertEqual(training.phase, .summary)
        XCTAssertEqual(training.current?.sets.map(\.id), [savedID].compactMap { $0 })
        XCTAssertNil(training.current?.candidate)
    }

    func testDiscardKeepsWorkoutAndNextSetHasNewIdentity() throws {
        let training = ManualTraining(fileURL: fileURL)
        training.startSet(exerciseID: "dumbbell_curl", at: start)
        let previousID = training.current?.candidate?.id
        let workoutID = training.current?.id
        training.endSet(at: start.addingTimeInterval(10))
        training.discardSet()
        training.startSet(exerciseID: "dumbbell_shoulder_press", at: start.addingTimeInterval(20))
        XCTAssertEqual(training.current?.id, workoutID)
        XCTAssertNotEqual(training.current?.candidate?.id, previousID)
        XCTAssertEqual(training.current?.sets.count, 0)
    }

    func testUpperBoundAndBackwardClockDoNotCorruptCandidate() throws {
        let training = ManualTraining(fileURL: fileURL)
        training.startSet(exerciseID: "dumbbell_squat", at: start)
        training.endSet(at: start.addingTimeInterval(-1))
        XCTAssertEqual(training.phase, .active)
        training.endSet(at: start.addingTimeInterval(10))
        var snapshot = training.snapshot
        snapshot.workouts[0].candidate?.reps = 9999
        try JSONEncoder().encode(snapshot).write(to: fileURL)
        training.reload()
        training.adjustReps(by: 1)
        XCTAssertEqual(training.current?.candidate?.reps, 9999)
        training.adjustReps(by: -1)
        XCTAssertEqual(training.current?.candidate?.reps, 9998)
        training.saveSet()
        training.finishWorkout(at: start)
        XCTAssertEqual(training.phase, .rest)
    }

    func testUnreadableOrFutureVersionStorageIsPreservedAndBlocksWrites() throws {
        for data in [Data("invalid JSON".utf8), Data("{\"version\":2,\"workouts\":[]}".utf8)] {
            try data.write(to: fileURL)
            let training = ManualTraining(fileURL: fileURL)
            XCTAssertFalse(training.storageReady)
            training.startSet(exerciseID: "push_up", at: start)
            XCTAssertEqual(try Data(contentsOf: fileURL), data)
            XCTAssertFalse(training.errorMessage.isEmpty)
        }
    }
}
