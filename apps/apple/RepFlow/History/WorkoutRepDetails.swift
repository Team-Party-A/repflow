import SwiftUI

struct WorkoutRepDetails: View {
    let metrics: [RepMetric]

    var body: some View {
        DisclosureGroup("逐次分析") {
            VStack(alignment: .leading, spacing: 8) {
                Text("幅度 · 按自动计次").font(.caption).foregroundStyle(Palette.text2)
                RepAmplitudeBars(metrics: metrics, height: 46, tint: Palette.volt)
                    .padding(10)
                    .inkCard()
                if let analysis = RepAnalysis(metrics: metrics) {
                    Text(analysis.hint).font(.subheadline.weight(.semibold))
                }
                ForEach(metrics) { rep in
                    HStack {
                        Text("第 \(rep.index) 次")
                        Spacer()
                        Text("上举 \(seconds(rep.liftSeconds)) · 下放 \(seconds(rep.lowerSeconds))")
                            .monospacedDigit()
                    }
                    .font(.caption)
                    .accessibilityElement(children: .combine)
                }
            }
            .padding(.top, 8)
        }
        .foregroundStyle(Palette.text)
        .tint(Palette.text)
        .padding(14)
        .card()
    }

    private func seconds(_ duration: Double) -> String {
        "\(duration.formatted(.number.precision(.fractionLength(2)))) 秒"
    }
}
