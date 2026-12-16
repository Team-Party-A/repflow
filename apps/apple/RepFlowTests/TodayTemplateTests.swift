import Foundation
import SwiftData
import XCTest

@testable import RepFlow

@MainActor
final class TodayTemplateTests: XCTestCase {
    func testShelfIndicatorTracksViewportAndClampsBounce() {
        func position(_ width: CGFloat, _ x: CGFloat) -> TemplateScrollPosition? {
            TemplateScrollPosition(
                contentWidth: 600, viewport: CGRect(x: x, y: 0, width: width, height: 100))
        }
        XCTAssertNil(position(600, 0))
        XCTAssertNil(position(700, 0))
        XCTAssertNil(position(0, 0))
        XCTAssertEqual(position(300, -30)?.offset, 0)
        XCTAssertEqual(position(300, 150)?.width, 150)
        XCTAssertEqual(position(300, 150)?.offset, 75)
        XCTAssertEqual(position(300, 320)?.offset, 150)
        XCTAssertEqual(position(60, 540)?.width, 24)
        XCTAssertEqual(position(60, 540)?.offset, 36)
    }

    func testMondayBoundaryAndIncompleteWeek() throws {
        let utc = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = utc
        let now = try XCTUnwrap(
            calendar.date(from: DateComponents(year: 2026, month: 1, day: 5, hour: 12)))
        let monday = calendar.startOfDay(for: now)
        let sunday = monday.addingTimeInterval(-600)
        let priorSunday = sunday.addingTimeInterval(-7 * 86400)
        let sessions: [(start: Date, end: Date?)] = [
            (sunday, monday.addingTimeInterval(900)), (priorSunday, nil),
        ]
        let week = TrainingWeek(sessions: sessions, now: now, calendar: calendar)
        XCTAssertEqual(week.days.count, 7)
        XCTAssertEqual(week.days.first, monday)
        XCTAssertEqual(week.minutes, 15)
        XCTAssertEqual(week.streak, 2)
        let started = TrainingWeek(sessions: sessions + [(now, nil)], now: now, calendar: calendar)
        XCTAssertEqual(started.streak, 3)
        XCTAssertEqual(started.minutes, 15)
        let empty = TrainingWeek(sessions: [], now: now, calendar: calendar)
        XCTAssertEqual(empty.streak, 0)
        XCTAssertEqual(empty.minutes, 0)
    }

    // #186 真机走查：3.6 分钟的训练在详情、列表、趋势页按四舍五入显示 4，今天页不能显示 3
    func testWeeklyMinutesRoundLikeOtherDurationDisplays() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try XCTUnwrap(TimeZone(secondsFromGMT: 0))
        let now = try XCTUnwrap(
            calendar.date(from: DateComponents(year: 2026, month: 12, day: 13, hour: 20)))
        let session: (start: Date, end: Date?) = (now.addingTimeInterval(-216), now)
        let week = TrainingWeek(sessions: [session], now: now, calendar: calendar)
        XCTAssertEqual(week.minutes, 4)
    }

    func testTemplateOwnershipAndPrefillSnapshots() throws {
        let container = try WorkoutStore.makeContainer(inMemory: true)
        let context = container.mainContext
        let owner = UUID()
        let other = UUID()
        let sets = [
            DraftSet(exerciseID: "push_up", reps: 8, weightGrams: nil),
            DraftSet(exerciseID: "push_up", reps: 8, weightGrams: nil),
            DraftSet(exerciseID: "dumbbell_curl", reps: 6, weightGrams: 5000),
            DraftSet(exerciseID: "push_up", reps: 9, weightGrams: 0),
        ]
        let template = TrainingTemplate(userID: owner, name: "周末")
        context.insert(template)
        template.replaceTargets(with: TemplateTarget.from(sets), in: context)
        context.insert(TrainingTemplate(userID: other, name: "周末"))
        try context.save()
        let reader = ModelContext(container)
        let query = FetchDescriptor(predicate: TrainingTemplate.owned(by: owner))
        let mine = try reader.fetch(query)
        XCTAssertEqual(mine.map(\.templateID), [template.templateID])
        let reloaded = try XCTUnwrap(mine.first)
        let targets = reloaded.orderedTargets
        XCTAssertEqual(targets.map(\.sets), [2, 1, 1])
        let actual = TemplateTarget.prefill(targets)
        XCTAssertEqual(Set(actual.map(\.id)).count, 4)
        XCTAssertEqual(actual.map(\.exerciseID), sets.map(\.exerciseID))
        XCTAssertEqual(actual.map(\.weightGrams), [nil, nil, 5000, 0])
        reloaded.replaceTargets(with: TemplateTarget.from([sets[2]]), in: reader)
        try reader.save()
        let verifier = ModelContext(container)
        let edited = try XCTUnwrap(verifier.fetch(query).first)
        XCTAssertEqual(edited.orderedTargets.map(\.exerciseID), ["dumbbell_curl"])
        XCTAssertEqual(edited.orderedTargets.map(\.weightGrams), [5000])
        XCTAssertEqual(try verifier.fetchCount(FetchDescriptor<TrainingTarget>()), 1)
        verifier.delete(edited)
        try verifier.save()
        XCTAssertEqual(try verifier.fetchCount(FetchDescriptor<TrainingTarget>()), 0)
        XCTAssertEqual(actual.map(\.reps), [8, 8, 6, 9])
        XCTAssertEqual(
            try context.fetchCount(FetchDescriptor(predicate: TrainingTemplate.owned(by: other))), 1
        )
    }
}
