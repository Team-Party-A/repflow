import SwiftUI

struct RepAmplitudeBars: View {
    let metrics: [RepMetric]
    let height: CGFloat
    let tint: Color

    var body: some View {
        let maximum = metrics.map(\.amplitudeDegrees).max() ?? 1
        ScrollView(.horizontal) {
            HStack(alignment: .bottom, spacing: 4) {
                ForEach(metrics) { rep in
                    RoundedRectangle(cornerRadius: 2)
                        .fill(tint)
                        .frame(width: 9, height: max(2, height * rep.amplitudeDegrees / maximum))
                        .accessibilityLabel(
                            "第 \(rep.index) 次，幅度 \(rep.amplitudeDegrees.formatted(.number.precision(.fractionLength(0)))) 度"
                        )
                }
            }
            .frame(height: height, alignment: .bottom)
        }
        .accessibilityLabel("逐次幅度")
    }
}
