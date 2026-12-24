import SwiftData
import XCTest

@testable import RepFlow

// #188：上次成绩、热身组、备注与主观强度
@MainActor
final class WorkoutNotesAndWarmupTests: XCTestCase {
    private let userID = UUID()
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private var container: ModelContainer!

    override func setUp() async throws {
        container = try WorkoutStore.makeContainer(inMemory: true)
    }

    private var store: WorkoutStore {
        WorkoutStore(context: container.mainContext, userID: userID)
    }

    private func set(
        _ reps: Int, _ kg: Int?, warmup: Bool = false, exerciseID: String = "bench_press"
    ) -> WorkoutSet {
        let set = WorkoutSet(
            position: 0, exerciseID: exerciseID, finalRepCount: reps, recordSource: .manual,
            weightGrams: kg.map { $0 * 1000 })
        set.isWarmup = warmup
        return set
    }

    @discardableResult
    private func create(daysAgo: Double, _ sets: [WorkoutSet]) throws -> Workout {
        let startedAt = start - daysAgo * 86_400
        return try store.create(
            startedAt: startedAt, endedAt: startedAt + 1800, timeZone: "UTC", origin: .phone,
            sets: sets)
    }

    // MARK: 上次成绩

    func testPreviousSetsPickLatestWorkoutWithSameExerciseAndSkipCurrent() throws {
        try create(daysAgo: 5, [set(5, 80)])
        try create(
            daysAgo: 2, [set(10, 20, warmup: true), set(8, 45), set(8, 45), set(6, 45)])
        // 更近，但没练卧推，或只做了热身
        try create(daysAgo: 1, [set(12, nil, exerciseID: "pull_up")])
        try create(daysAgo: 0.5, [set(10, 20, warmup: true)])
        // 本次训练自己
        try create(daysAgo: 0, [set(3, 100)])

        let live = LiveWorkout(startedAt: start)
        let history = try store.workouts()
        XCTAssertEqual(
            LiveWorkout.previousText(live.previousSets(of: "bench_press", in: history)),
            "上次 8×45 · 8×45 · 6×45 kg")
        XCTAssertNil(LiveWorkout.previousText(live.previousSets(of: "deadlift", in: history)))
    }

    // 恢复旧草稿时，草稿开始之后的训练不算「上次」
    func testPreviousIgnoresWorkoutsAtOrAfterStart() throws {
        try create(daysAgo: 1, [set(8, 45)])
        try create(daysAgo: 0, [set(8, 60)])
        try create(daysAgo: -1.0 / 24, [set(8, 75)])
        let history = try store.workouts()

        var live = LiveWorkout(startedAt: start)
        live.addExercises(["bench_press"], history: history)
        XCTAssertEqual(live.previousTexts(in: history), ["bench_press": "上次 8×45 kg"])
        XCTAssertEqual(live.exercises[0].sets.map(\.weightText), ["45"])
    }

    // 开练后历史才到或被修改：动作列表没变也要刷新，且不动用户已填的重量
    func testPreviousRefreshesWhenHistoryArrivesLateOrChanges() throws {
        var live = LiveWorkout(startedAt: start)
        live.addExercises(["bench_press"], history: [])
        live.exercises[0].sets[0].weightText = "50"
        let before = live
        let emptyKey = live.previousKey(in: [])
        XCTAssertEqual(live.previousTexts(in: []), [:])

        let late = try create(daysAgo: 1, [set(8, 45)])
        let arrivedKey = live.previousKey(in: try store.workouts())
        XCTAssertNotEqual(arrivedKey, emptyKey)
        XCTAssertEqual(
            live.previousTexts(in: try store.workouts()), ["bench_press": "上次 8×45 kg"])

        try store.updateSet(
            late.sets[0], in: late,
            to: DraftSet(exerciseID: "bench_press", reps: 6, weightGrams: 45_000))
        XCTAssertNotEqual(live.previousKey(in: try store.workouts()), arrivedKey)
        XCTAssertEqual(
            live.previousTexts(in: try store.workouts()), ["bench_press": "上次 6×45 kg"])

        try store.delete(late)
        XCTAssertEqual(live.previousKey(in: try store.workouts()), emptyKey)
        XCTAssertEqual(live.previousTexts(in: try store.workouts()), [:])
        XCTAssertEqual(live, before)
    }

    func testPreviousTextWithoutWeight() {
        XCTAssertEqual(LiveWorkout.previousText([set(12, nil), set(10, 0)]), "上次 12 · 10 次")
        XCTAssertEqual(LiveWorkout.previousText([set(8, 45), set(6, nil)]), "上次 8×45 · 6×— kg")
    }

    // MARK: 热身组

    func testWarmupIsSavedButNotCopiedToNextSet() throws {
        var live = LiveWorkout(
            startedAt: start,
            planned: [DraftSet(exerciseID: "bench_press", reps: 8, weightGrams: 20_000)])
        live.exercises[0].sets[0].isWarmup = true
        live.addSet(to: live.exercises[0].id)
        XCTAssertEqual(live.exercises[0].sets.map(\.isWarmup), [true, false])
        try live.resolveUnfinished(.markAllDone)
        XCTAssertEqual(try live.completedSets().map(\.isWarmup), [true, false])
    }

    func testWarmupExcludedFromStatsAndRecordsButStillStored() throws {
        try create(daysAgo: 7, [set(8, 60)])
        // 热身组重量更大，仍不能算纪录
        let workout = try create(daysAgo: 0, [set(5, 100, warmup: true), set(8, 50)])

        XCTAssertEqual(workout.orderedSets.count, 2)
        XCTAssertEqual(workout.totalReps, 8)
        let summary = LiveWorkoutSummary(workout: workout)
        XCTAssertEqual(summary.setCount, 1)
        XCTAssertEqual(summary.volumeGrams, 400_000)

        var totals = StatsTotals()
        totals.add(workout)
        XCTAssertEqual(totals.setCount, 1)
        XCTAssertEqual(totals.totalReps, 8)
        XCTAssertEqual(totals.volumeGrams, 400_000)
        XCTAssertEqual(TrainingStats.muscleLoad(of: [workout], metric: .sets)[.chest], 1)
        XCTAssertEqual(TrainingStats.exerciseSummaries(of: [workout]).map(\.setCount), [1])
        XCTAssertEqual(
            TrainingStats.sessions(of: "bench_press", in: [workout])[0].maxWeightGrams, 50_000)

        let records = WorkoutCardSummary.records(for: try store.workouts(), userID: userID)
        XCTAssertEqual(records[workout.workoutID], [])
    }

    func testWarmupOnlyExerciseStaysListedWithZeroSets() throws {
        let workout = try create(
            daysAgo: 0,
            [set(10, 20, warmup: true), set(12, nil, exerciseID: "pull_up")])
        XCTAssertEqual(
            TrainingStats.exerciseSummaries(of: [workout]),
            [
                ExerciseSummary(exerciseID: "pull_up", setCount: 1, totalReps: 12),
                ExerciseSummary(exerciseID: "bench_press", setCount: 0, totalReps: 0),
            ])
        XCTAssertEqual(TrainingStats.sessions(of: "bench_press", in: [workout]).count, 1)
    }

    func testWarmupIsUploadedAsOrdinarySet() throws {
        try create(daysAgo: 0, [set(10, 20, warmup: true), set(8, 45)])
        let snapshot = try XCTUnwrap(
            try container.mainContext.fetch(FetchDescriptor<UploadTask>()).first?.requestSnapshot)
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: snapshot) as? [String: Any])
        let sets = try XCTUnwrap(body["sets"] as? [[String: Any]])
        XCTAssertEqual(sets.map { $0["final_rep_count"] as? Int }, [10, 8])
        // 契约没有热身字段，多发一个键后端会拒收
        XCTAssertEqual(Set(sets[0].keys), Set(sets[1].keys))
        XCTAssertFalse(sets[0].keys.contains { $0.contains("warm") })
    }

    func testNumberingSkipsWarmups() {
        XCTAssertEqual(
            SetNumbering.labels(isWarmup: [true, false, true, false]), ["热", "1", "热", "2"])
    }

    func testDraftWrittenBeforeWarmupExistedStillLoads() throws {
        let live = LiveWorkout(
            startedAt: start,
            planned: [DraftSet(exerciseID: "bench_press", reps: 8, weightGrams: 60_000)])
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(live), encoding: .utf8))
        XCTAssertFalse(json.contains("warmup"), "没标过热身的草稿应与旧版格式一致")
        let decoded = try JSONDecoder().decode(LiveWorkout.self, from: Data(json.utf8))
        XCTAssertFalse(decoded.exercises[0].sets[0].isWarmup)
    }

    // MARK: 备注与主观强度

    func testNotesStayLocalWithoutNewRevision() throws {
        let workout = try create(daysAgo: 0, [set(8, 45)])
        workout.confirmedRevision = workout.revision
        for task in try container.mainContext.fetch(FetchDescriptor<UploadTask>()) {
            container.mainContext.delete(task)
        }
        try store.updateNotes(of: workout, note: " 状态不错\n", effort: 8)

        let reloaded = try XCTUnwrap(
            WorkoutStore(context: ModelContext(container), userID: userID).workouts().first)
        XCTAssertEqual(reloaded.note, "状态不错")
        XCTAssertEqual(reloaded.effort, 8)
        XCTAssertTrue(reloaded.isSynced)
        XCTAssertTrue(try container.mainContext.fetch(FetchDescriptor<UploadTask>()).isEmpty)

        try store.updateNotes(of: workout, note: "  ", effort: nil)
        XCTAssertNil(workout.note)
        XCTAssertNil(workout.effort)
    }
}
