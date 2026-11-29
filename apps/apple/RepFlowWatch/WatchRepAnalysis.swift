import SwiftUI

struct WatchRepAnalysis: View {
    let metrics: [RepMetric]

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("幅度 · 按自动计次")
                .font(.caption2)
                .foregroundStyle(Color("text2"))
            RepAmplitudeBars(metrics: metrics, height: 34, tint: Color("volt"))
            if let analysis = RepAnalysis(metrics: metrics) {
                Text(analysis.hint).font(.footnote)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
