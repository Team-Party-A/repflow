import Foundation
import SwiftUI

struct WorkoutRecord: Hashable {
    let exerciseID: String
    let kind: Kind
    let value: Int

    enum Kind: Hashable {
        case weight, reps
    }

    var key: Key { Key(exerciseID: exerciseID, kind: kind) }

    struct Key: Hashable {
        let exerciseID: String
        let kind: Kind
    }

    var title: String {
        let amount = kind == .weight ? "\(SetInput.weightText(grams: value)) kg" : "\(value) 次"
        return "\(ExerciseName.of(exerciseID)) \(amount)"
    }
}

enum WorkoutCardSummary {
    static func title(startedAt: Date, exercises: [String], calendar: Calendar = .current) -> String
    {
        let hour = calendar.component(.hour, from: startedAt)
        // 00–05 凌晨，06–10 上午，11–13 中午，14–17 下午，18–23 晚间。
        let period =
            switch hour {
            case 0..<6: "凌晨"
            case 6..<11: "上午"
            case 11..<14: "中午"
            case 14..<18: "下午"
            default: "晚间"
            }
        let weekday = ["日", "一", "二", "三", "四", "五", "六"][
            calendar.component(.weekday, from: startedAt) - 1]
        let prefix = "周\(weekday)\(period)"
        guard let first = exercises.first else { return "\(prefix)训练" }
        let exercise = ExerciseName.of(first)
        return exercises.count == 1
            ? "\(prefix) · \(exercise)" : "\(prefix) · \(exercise)等 \(exercises.count) 个动作"
    }

    static func title(for workout: Workout) -> String {
        let counts = Dictionary(grouping: workout.workingSets, by: \.exerciseID).mapValues(\.count)
        let ranked = workout.exerciseIDs.enumerated().sorted {
            let leftCount = counts[$0.element, default: 0]
            let rightCount = counts[$1.element, default: 0]
            return leftCount == rightCount ? $0.offset < $1.offset : leftCount > rightCount
        }
        return title(startedAt: workout.startedAt, exercises: ranked.map(\.element))
    }

    static func records(for workouts: [Workout], userID: UUID) -> [UUID: [WorkoutRecord]] {
        let ordered = workouts.filter { $0.userID == userID }.sorted { $0.startedAt < $1.startedAt }
        var results: [UUID: [WorkoutRecord]] = [:]
        var priorBest: [WorkoutRecord.Key: Int] = [:]
        var start: Date?
        var simultaneousBest: [WorkoutRecord.Key: Int] = [:]
        for workout in ordered {
            if start != workout.startedAt {
                priorBest.merge(simultaneousBest, uniquingKeysWith: max)
                simultaneousBest.removeAll(keepingCapacity: true)
                start = workout.startedAt
            }
            let candidates = workout.workingSets.map { set in
                if let weight = set.weightGrams, weight > 0 {
                    return WorkoutRecord(exerciseID: set.exerciseID, kind: .weight, value: weight)
                }
                return WorkoutRecord(
                    exerciseID: set.exerciseID, kind: .reps, value: set.finalRepCount)
            }
            let strongest = Dictionary(grouping: candidates, by: \.key).compactMapValues {
                $0.max { $0.value < $1.value }
            }
            var emitted = Set<WorkoutRecord.Key>()
            results[workout.workoutID] = candidates.compactMap { candidate in
                let key = candidate.key
                guard emitted.insert(key).inserted, let best = strongest[key],
                    let previous = priorBest[key], best.value > previous
                else { return nil }
                return best
            }
            simultaneousBest.merge(strongest.mapValues(\.value), uniquingKeysWith: max)
        }
        return results
    }
}

struct WorkoutCardStats: View {
    let workout: Workout
    /// 历史卡片右边放了肌群图，三项竖排成「标签 数值」三行
    var stacked = false

    var body: some View {
        let sets = workout.workingSets
        let finished = workout.endedAt.map { max(0, $0.timeIntervalSince(workout.startedAt)) }
        let volume =
            sets.contains { $0.weightGrams != nil }
            ? "\(SetInput.weightText(grams: sets.reduce(0) { $0 + TrainingStats.volumeGrams(of: $1) })) kg"
            : "—"
        let items = [
            ("时长", finished.map { "\(Int(($0 / 60).rounded())) 分钟" } ?? "—"),
            ("总重量", volume),
            ("总次数", sets.isEmpty ? "—" : "\(workout.totalReps) 次"),
        ]
        let layout =
            stacked
            ? AnyLayout(VStackLayout(alignment: .leading, spacing: 4))
            : AnyLayout(HStackLayout(alignment: .top, spacing: 8))
        layout {
            ForEach(items, id: \.0) { label, value in
                stat(label, value)
            }
        }
        .accessibilityElement(children: .contain)
    }

    @ViewBuilder
    private func stat(_ label: String, _ value: String) -> some View {
        let valueText = Text(value).font(.subheadline.weight(.semibold)).monospacedDigit()
            .foregroundStyle(Palette.text)
        let labelText = Text(label).font(.caption).foregroundStyle(Palette.text2)
        Group {
            if stacked {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    labelText.frame(width: 40, alignment: .leading)
                    valueText
                }
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    valueText
                    labelText
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .accessibilityElement(children: .combine)
    }
}
