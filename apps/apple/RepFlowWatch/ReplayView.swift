import SwiftUI

/// 内置合成录制：50 Hz 的静止、屈举、回落和停顿，重复五次。
struct CurlReplaySource {
    let samples: [CurlRepCounter.Sample]
    init() {
        var frames: [CurlRepCounter.Sample] = []
        for _ in 0..<5 {
            for (rate, length) in [(0.0, 15), (2.0, 30), (-2.0, 30), (0.0, 15)] {
                for _ in 0..<length {
                    frames.append(
                        .init(
                            timestamp: Double(frames.count) / 50, userAccelerationG: .zero,
                            rotationRateRadS: .init(0, -rate, 0), gravityG: .init(0, 0, -1)))
                }
            }
        }
        samples = frames
    }

    @MainActor
    func play(waitUntil: (Double) async throws -> Void, consume: (CurlRepCounter.Sample) -> Void)
        async throws
    {
        for sample in samples {
            try await waitUntil(sample.timestamp)
            try Task.checkCancellation()
            consume(sample)
        }
    }
}

struct ReplayView: View {
    @StateObject private var sampling = CurlSampling()
    @State private var run: UUID?
    @State private var reviewed: Int?
    @State private var problem: String?
    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                Label("回放 · 哑铃弯举", systemImage: "play.rectangle")
                    .foregroundStyle(Color("volt"))
                if let count = reviewed {
                    Text("核对次数").font(.headline)
                    Text("\(count) 次").font(.largeTitle.bold()).monospacedDigit()
                    Text("原估计 \(sampling.count) 次").font(.footnote)
                    HStack {
                        Button("减 1") { reviewed = max(0, count - 1) }
                        Button("加 1") { reviewed = min(9999, count + 1) }
                    }
                    if !sampling.metrics.isEmpty { WatchRepAnalysis(metrics: sampling.metrics) }
                    Button("完成核对") { reviewed = nil }
                } else if run != nil {
                    Text("估计次数").font(.footnote)
                    Text("\(sampling.count) 次").font(.largeTitle.bold()).monospacedDigit()
                    Button("结束本组") { finish() }.disabled(!sampling.hasSample)
                    Button("退出回放") {
                        run = nil
                        sampling.cancel()
                    }
                } else {
                    Text("合成样例 · 5 次 · 9 秒")
                    Button("播放样例") { run = UUID() }
                }
                Text("仅在手表演示").font(.footnote)
                if let problem { Text(problem) }
            }
        }.navigationTitle("演示回放")
            .task(id: run) {
                guard let id = run else { return }
                sampling.reset(for: id)
                let clock = ContinuousClock()
                let start = clock.now
                do {
                    try await CurlReplaySource().play(
                        waitUntil: {
                            try await clock.sleep(until: start.advanced(by: .seconds($0)))
                        },
                        consume: { sampling.append($0, for: id) })
                    if run == id { finish() }
                } catch is CancellationError {
                    // 退出页面或提前结束时，SwiftUI 取消本次播放。
                } catch {
                    problem = error.localizedDescription
                    run = nil
                }
            }.onDisappear {
                run = nil
                sampling.cancel()
            }
    }

    private func finish() {
        sampling.stop()
        reviewed = sampling.count
        run = nil
    }
}
