import Charts
import SwiftUI

struct WorkoutHeartSection: View {
    let workout: Workout
    var body: some View {
        if workout.averageHeartRate != nil || workout.maximumHeartRate != nil
            || workout.heartRateSeries != nil
        {
            VStack(alignment: .leading, spacing: 10) {
                Label("训练心率", systemImage: "heart.fill").font(.headline)
                if let data = workout.heartRateSeries,
                    let points = try? JSONDecoder().decode([HeartPoint].self, from: data),
                    !points.isEmpty
                {
                    Chart(points, id: \.second) { point in
                        let date = workout.startedAt.addingTimeInterval(Double(point.second))
                        if points.count == 1 {
                            PointMark(x: .value("训练时间", date), y: .value("心率", point.bpm))
                        } else {
                            LineMark(x: .value("训练时间", date), y: .value("心率", point.bpm))
                        }
                    }.foregroundStyle(.pink).frame(height: 110)
                        .chartXAxis {
                            AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                                AxisTick()
                                AxisValueLabel(format: .dateTime.hour().minute())
                            }
                        }
                }
                if let avg = workout.averageHeartRate {
                    LabeledContent("平均心率", value: "\(avg) bpm")
                }
                if let max = workout.maximumHeartRate {
                    LabeledContent("最高心率", value: "\(max) bpm")
                }
                if let kcal = workout.activeEnergyKcal {
                    LabeledContent("活动消耗", value: "\(kcal) kcal")
                }
            }.padding().card()
        }
    }
}
