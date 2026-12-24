import SwiftData
import XCTest

@testable import RepFlow

@MainActor
final class LiveWorkoutTests: XCTestCase {
    private let userID = UUID()
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    /// 模板：卧推 2 组 8×60 kg，引体 1 组 10 次
    private func planned() -> LiveWorkout {
        LiveWorkout(
            startedAt: start,
            planned: [
                DraftSet(exerciseID: "bench_press", reps: 8, weightGrams: 60_000),
                DraftSet(exerciseID: "bench_press", reps: 8, weightGrams: 60_000),
                DraftSet(exerciseID: "pull_up", reps: 10, weightGrams: nil),
            ])
    }

    func testTemplateGroupsIntoCardsWithPlannedValuesNotDone() {
        let live = planned()
        XCTAssertEqual(live.exercises.map(\.exerciseID), ["bench_press", "pull_up"])
        XCTAssertEqual(live.exercises[0].sets.count, 2)
        XCTAssertEqual(live.doneCount, 0)
        XCTAssertEqual(live.totalCount, 3)
        XCTAssertEqual(live.currentSetID, live.exercises[0].sets[0].id)
    }

    func testOnlyCheckedSetsAreSavedWithEndTimes() throws {
        var live = planned()
        let first = live.exercises[0].sets[0].id
        let checkedAt = start.addingTimeInterval(120)
        XCTAssertTrue(try live.toggle(first, at: checkedAt))
        live.exercises[1].sets[0].repsText = "12"
        XCTAssertTrue(try live.toggle(live.exercises[1].sets[0].id, at: checkedAt + 60))

        let saved = try live.completedSets()
        XCTAssertEqual(saved.map(\.exerciseID), ["bench_press", "pull_up"])
        XCTAssertEqual(saved.map(\.finalRepCount), [8, 12])
        XCTAssertEqual(saved.map(\.weightGrams), [60_000, nil])
        XCTAssertEqual(saved.map(\.setEndedAt), [checkedAt, checkedAt + 60])
        XCTAssertEqual(live.currentSetID, live.exercises[0].sets[1].id)

        // 再点一次就取消完成，不再保存
        XCTAssertFalse(try live.toggle(first))
        XCTAssertEqual(try live.completedSets().count, 1)
    }

    func testInvalidSetCannotBeChecked() {
        var live = LiveWorkout(startedAt: start)
        live.addExercises(["push_up"], history: [])
        let set = live.exercises[0].sets[0].id
        XCTAssertThrowsError(try live.toggle(set)) {
            XCTAssertEqual($0 as? SetInput.ValidationError, .invalidReps)
        }
        live.exercises[0].sets[0].repsText = "10"
        live.exercises[0].sets[0].weightText = "1001"
        XCTAssertThrowsError(try live.toggle(set)) {
            XCTAssertEqual($0 as? SetInput.ValidationError, .weightTooLarge)
        }
        XCTAssertEqual(live.doneCount, 0)
    }

    func testCheckedSetEditedToInvalidBlocksSavingUntilCorrected() throws {
        var live = planned()
        let card = live.exercises[0]
        let checkedAt = start.addingTimeInterval(120)
        try live.toggle(card.sets[0].id, at: checkedAt)
        try live.toggle(card.sets[1].id, at: checkedAt + 60)

        live.exercises[0].sets[0].repsText = "0"
        XCTAssertEqual(live.doneCount, 2)
        XCTAssertThrowsError(try live.completedSets()) {
            XCTAssertEqual(
                $0 as? LiveWorkout.InvalidSet,
                .init(exerciseID: card.id, setID: card.sets[0].id, reason: .invalidReps))
        }

        // 两组都不合法时同样报错，不能当成没有可保存的组
        live.exercises[0].sets[1].weightText = "1001"
        XCTAssertThrowsError(try live.completedSets())

        live.exercises[0].sets[0].repsText = "6"
        XCTAssertThrowsError(try live.completedSets()) {
            XCTAssertEqual(
                $0 as? LiveWorkout.InvalidSet,
                .init(exerciseID: card.id, setID: card.sets[1].id, reason: .weightTooLarge))
        }

        live.exercises[0].sets[1].weightText = "62.5"
        let saved = try live.completedSets()
        XCTAssertEqual(saved.map(\.finalRepCount), [6, 8])
        XCTAssertEqual(saved.map(\.weightGrams), [60_000, 62_500])
        XCTAssertEqual(saved.map(\.setEndedAt), [checkedAt, checkedAt + 60])
    }

    func testUnfinishedSetsCanBeMarkedDoneOrDiscarded() throws {
        var markAll = planned()
        try markAll.toggle(markAll.exercises[0].sets[0].id)
        try markAll.resolveUnfinished(.markAllDone, at: start + 600)
        XCTAssertEqual(markAll.doneCount, 3)
        XCTAssertEqual(try markAll.completedSets().count, 3)

        var discard = planned()
        try discard.toggle(discard.exercises[0].sets[0].id)
        try discard.resolveUnfinished(.discardUnfinished)
        // 引体一组都没做，整张卡片一起丢掉
        XCTAssertEqual(discard.exercises.map(\.exerciseID), ["bench_press"])
        XCTAssertEqual(discard.totalCount, 1)
        XCTAssertEqual(try discard.completedSets().count, 1)
    }

    func testMarkAllDoneLeavesEverythingUnchangedWhenAnySetIsInvalid() throws {
        var live = planned()
        live.addExercises(["push_up"], history: [])
        XCTAssertThrowsError(try live.resolveUnfinished(.markAllDone))
        XCTAssertEqual(live.doneCount, 0)
    }

    func testAddSetCopiesPreviousAndDeleteLastSetRemovesCard() throws {
        var live = planned()
        let card = live.exercises[1]
        live.exercises[1].sets[0].repsText = "11"
        try live.toggle(card.sets[0].id)
        live.addSet(to: card.id)
        let added = live.exercises[1].sets[1]
        XCTAssertEqual(added.repsText, "11")
        XCTAssertEqual(added.plannedReps, 10)
        XCTAssertFalse(added.isDone)

        live.deleteSet(added.id)
        live.deleteSet(card.sets[0].id)
        XCTAssertEqual(live.exercises.map(\.exerciseID), ["bench_press"])
    }

    func testNewExercisePrefillsLastWeightOfMostRecentWorkout() {
        func workout(_ seconds: Double, weights: [Int?]) -> Workout {
            let workout = Workout(
                userID: userID, startedAt: start.addingTimeInterval(seconds), timeZone: "UTC",
                origin: .phone)
            workout.sets = weights.enumerated().map { index, weight in
                WorkoutSet(
                    position: index + 1, exerciseID: "bench_press", finalRepCount: 8,
                    recordSource: .manual, weightGrams: weight)
            }
            return workout
        }
        let history = [workout(100, weights: [60_000, 62_500]), workout(0, weights: [80_000])]
        var live = LiveWorkout(startedAt: start + 1000)
        live.addExercises(["bench_press", "deadlift"], history: history)
        XCTAssertEqual(live.exercises.map(\.exerciseID), ["bench_press", "deadlift"])
        XCTAssertEqual(live.exercises[0].sets.map(\.weightText), ["62.5"])
        XCTAssertEqual(live.exercises[1].sets.map(\.weightText), [""])
    }

    func testRestTimerAdjustsAndNeverGoesNegative() throws {
        var live = LiveWorkout(startedAt: start)
        live.startRest(seconds: 90, at: start)
        var rest = try XCTUnwrap(live.rest)
        XCTAssertEqual(rest.remaining(at: start), 90)
        rest.adjust(by: RestTimer.step, now: start)
        XCTAssertEqual(rest.remaining(at: start), 105)
        rest.adjust(by: -RestTimer.step, now: start + 100)
        XCTAssertEqual(rest.remaining(at: start + 100), 0)
        XCTAssertEqual(rest.remaining(at: start + 200), 0)
    }

    func testDraftRoundTripsThroughDisk() throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let store = LiveWorkoutDraftStore(userID: userID, directory: directory)
        XCTAssertNil(store.load())

        var live = planned()
        try live.toggle(live.exercises[0].sets[0].id, at: start + 30)
        live.exercises[1].sets[0].weightText = "5"
        live.startRest(seconds: 90, at: start + 30)
        try store.save(live)
        XCTAssertEqual(store.load(), live)

        store.clear()
        XCTAssertNil(store.load())
    }

    func testSummaryCountsSavedSetsAndRecords() throws {
        let container = try WorkoutStore.makeContainer(inMemory: true)
        let store = WorkoutStore(context: ModelContext(container), userID: userID)
        try store.create(
            startedAt: start - 86_400, endedAt: start - 86_000, timeZone: "UTC", origin: .phone,
            sets: [
                WorkoutSet(
                    position: 0, exerciseID: "bench_press", finalRepCount: 8,
                    recordSource: .manual, weightGrams: 60_000)
            ])

        var live = planned()
        live.exercises[0].sets[1].weightText = "65"
        try live.resolveUnfinished(.markAllDone)
        let saved = try store.create(
            startedAt: start, endedAt: start + 45 * 60, timeZone: "UTC", origin: .phone,
            sets: try live.completedSets())

        XCTAssertEqual(
            LiveWorkoutSummary(workout: saved),
            LiveWorkoutSummary(
                duration: 45 * 60, volumeGrams: 8 * 60_000 + 8 * 65_000, exerciseCount: 2,
                setCount: 3, totalReps: 26))
        let records = WorkoutCardSummary.records(for: try store.workouts(), userID: userID)
        XCTAssertEqual(records[saved.workoutID]?.map(\.value), [65_000])
    }

    func testLibraryFiltersByNameAndMuscle() {
        let chest = ExerciseLibraryView.filter(query: "卧推", muscle: .chest)
        XCTAssertTrue(chest.contains { $0.id == "dumbbell_bench_press" })
        XCTAssertTrue(chest.allSatisfy { $0.displayName.contains("卧推") })
        XCTAssertTrue(ExerciseLibraryView.filter(query: "卧推", muscle: .legs).isEmpty)
        XCTAssertEqual(
            ExerciseLibraryView.filter(query: "", muscle: nil).count, ExerciseCatalog.all.count)
    }
}
