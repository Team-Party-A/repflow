import Foundation
import SwiftData

struct TemplateTarget: Identifiable, Equatable {
    var id = UUID()
    var exerciseID: String
    var sets: Int
    var reps: Int
    var weightGrams: Int?

    static func from(_ rows: [DraftSet]) -> [Self] {
        var targets: [Self] = []
        for row in rows {
            if let last = targets.indices.last, targets[last].exerciseID == row.exerciseID,
                targets[last].reps == row.reps, targets[last].weightGrams == row.weightGrams
            {
                targets[last].sets += 1
            } else {
                targets.append(
                    Self(
                        exerciseID: row.exerciseID, sets: 1, reps: row.reps,
                        weightGrams: row.weightGrams))
            }
        }
        return targets
    }

    static func prefill(_ targets: [Self]) -> [DraftSet] {
        targets.flatMap { target in
            (0..<target.sets).map { _ in
                DraftSet(
                    exerciseID: target.exerciseID, reps: target.reps,
                    weightGrams: target.weightGrams)
            }
        }
    }
}

@Model
final class TrainingTemplate {
    @Attribute(.unique) var templateID: UUID
    var userID: UUID
    var name: String
    @Relationship(deleteRule: .cascade, inverse: \TrainingTarget.template)
    var targets: [TrainingTarget]
    /// 最后修改时刻，精度毫秒；云端以它判定谁的版本更新。新增属性必须在声明处给默认值，
    /// SwiftData 才能对升级前的本地库做轻量迁移；老模板拿到哨兵值，首次同步前改成当时的时刻。
    var updatedAt: Date = TrainingTemplate.legacyTimestamp
    /// 最近一次与云端对齐时的 updated_at；nil 表示从没同步过
    var syncedAt: Date?
    /// 非 nil 表示已在本机删除，等云端确认后再真正移除
    var deletedAt: Date?

    nonisolated static let legacyTimestamp = Date(timeIntervalSince1970: 0)

    init(
        userID: UUID, name: String, templateID: UUID = UUID(), updatedAt: Date = TemplateTime.now()
    ) {
        self.templateID = templateID
        self.userID = userID
        self.name = name
        self.updatedAt = updatedAt
        targets = []
    }

    var needsUpload: Bool {
        TemplateMerge.needsUpload(updatedAt: updatedAt, syncedAt: syncedAt, deletedAt: deletedAt)
    }

    func replaceTargets(with values: [TemplateTarget], in context: ModelContext) {
        for previous in targets { context.delete(previous) }
        for (position, value) in values.enumerated() {
            let target = TrainingTarget(position: position, target: value)
            context.insert(target)
            // iOS 17.2 需要在两个对象都插入后建立关系，才能持久化动作所属的模板。
            target.template = self
        }
    }

    var orderedTargets: [TemplateTarget] {
        targets.sorted { $0.position < $1.position }.map(\.value)
    }

    /// 界面上能看到的模板：待删除的不算
    static func owned(by userID: UUID) -> Predicate<TrainingTemplate> {
        #Predicate { $0.userID == userID && $0.deletedAt == nil }
    }

    /// 同步要处理的全部模板，包含等着上传删除的
    static func syncScope(of userID: UUID) -> Predicate<TrainingTemplate> {
        #Predicate { $0.userID == userID }
    }
}

@Model
final class TrainingTarget {
    var position: Int
    var exerciseID: String
    var sets: Int
    var reps: Int
    var weightGrams: Int?
    var template: TrainingTemplate?

    init(position: Int, target: TemplateTarget) {
        self.position = position
        exerciseID = target.exerciseID
        sets = target.sets
        reps = target.reps
        weightGrams = target.weightGrams
    }

    var value: TemplateTarget {
        TemplateTarget(exerciseID: exerciseID, sets: sets, reps: reps, weightGrams: weightGrams)
    }
}

struct TrainingWeek {
    let days: [Date]
    let trained: Set<Date>
    let streak: Int
    let minutes: Int

    init(sessions: [(start: Date, end: Date?)], now: Date, calendar input: Calendar) {
        var calendar = input
        calendar.firstWeekday = 2
        let today = calendar.startOfDay(for: now)
        let offset = (calendar.component(.weekday, from: today) + 5) % 7
        let monday = calendar.date(byAdding: .day, value: -offset, to: today)!
        days = (0..<7).map { calendar.date(byAdding: .day, value: $0, to: monday)! }
        let started = sessions.filter { $0.start <= now }
        trained = Set(started.map { calendar.startOfDay(for: $0.start) })
        let weeks = Set(
            trained.map { day in
                let offset = (calendar.component(.weekday, from: day) + 5) % 7
                return calendar.date(byAdding: .day, value: -offset, to: day)!
            })
        var week =
            weeks.contains(monday) ? monday : calendar.date(byAdding: .day, value: -7, to: monday)!
        var consecutive = 0
        while weeks.contains(week) {
            consecutive += 1
            week = calendar.date(byAdding: .day, value: -7, to: week)!
        }
        streak = consecutive
        // 跨周训练只取落在本周并且已经结束的那段。
        let seconds = started.reduce(0.0) { total, session in
            guard let end = session.end, end <= now else { return total }
            return total + max(0, end.timeIntervalSince(max(session.start, monday)))
        }
        // 和详情、训练列表、趋势页一样四舍五入，3.6 分钟四处都显示 4
        minutes = Int((seconds / 60).rounded())
    }
}
