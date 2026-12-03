import XCTest

@testable import RepFlow

@MainActor
final class WorkoutCardSummaryTests: XCTestCase {
    private let userID = UUID()

    func testTitleUsesCalendarPeriodAndActionCount() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let date = calendar.date(from: DateComponents(year: 2026, month: 12, day: 2, hour: 19))!
        XCTAssertEqual(
            WorkoutCardSummary.title(
                startedAt: date, exercises: ["dumbbell_curl", "push_up"], calendar: calendar),
            "周三晚间 · 哑铃弯举等 2 个动作")
    }

    func testStrictRecordsRecomputeAfterEditsAndDeletions() {
        let first = workout(second: 1, reps: 8)
        let tied = workout(second: 2, reps: 8)
        let highest = workout(second: 3, reps: 9)
        let other = workout(second: 0, reps: 30, owner: UUID())
        let history = [highest, other, tied, first]

        let results = WorkoutCardSummary.records(for: history, userID: userID)
        XCTAssertEqual(results[first.workoutID], [])
        XCTAssertEqual(results[tied.workoutID], [])
        XCTAssertEqual(results[highest.workoutID]?.map(\.value), [9])
        XCTAssertNil(results[other.workoutID])

        first.sets[0].finalRepCount = 12
        XCTAssertEqual(
            WorkoutCardSummary.records(for: history, userID: userID)[highest.workoutID], [])
        XCTAssertEqual(
            WorkoutCardSummary.records(for: [highest, tied], userID: userID)[highest.workoutID]?
                .map(\.value), [9])
    }

    func testWeightedRecordComparesWeightRegardlessOfReps() {
        let first = workout(second: 1, reps: 12, weight: 8_000)
        let tied = workout(second: 2, reps: 20, weight: 8_000)
        let higher = workout(second: 3, reps: 6, weight: 9_000)
        let results = WorkoutCardSummary.records(for: [first, tied, higher], userID: userID)
        XCTAssertEqual(results[tied.workoutID], [])
        XCTAssertEqual(results[higher.workoutID]?.first?.kind, .weight)
        XCTAssertEqual(results[higher.workoutID]?.first?.value, 9_000)
    }

    func testExplicitZeroWeightComparesRepsWithUnweightedHistory() {
        let first = workout(second: 1, reps: 12)
        let higher = workout(second: 2, reps: 13, weight: 0)
        let record = WorkoutCardSummary.records(for: [first, higher], userID: userID)[
            higher.workoutID]?.first
        XCTAssertEqual(record?.kind, .reps)
        XCTAssertEqual(record?.value, 13)
    }

    private func workout(second: Double, reps: Int, weight: Int? = nil, owner: UUID? = nil)
        -> Workout
    {
        let workout = Workout(
            userID: owner ?? userID, startedAt: Date(timeIntervalSince1970: second),
            timeZone: "UTC",
            origin: .phone)
        workout.sets = [
            WorkoutSet(
                position: 1, exerciseID: "dumbbell_curl", finalRepCount: reps,
                recordSource: .manual, weightGrams: weight)
        ]
        return workout
    }
}
