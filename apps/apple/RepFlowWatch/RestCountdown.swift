import SwiftUI
import WatchKit

struct RestCountdown: Codable, Equatable {
    let start: Date
    var duration = 90
    var warned = false
    var deadline: Date { start.addingTimeInterval(Double(duration)) }
    func remaining(at now: Date) -> Int {
        min(duration, max(0, Int(ceil(deadline.timeIntervalSince(now)))))
    }
    mutating func adjust(_ seconds: Int, at now: Date = Date()) {
        let previousDuration = duration
        duration = min(300, max(15, duration + seconds))
        if duration > previousDuration && remaining(at: now) > 10 { warned = false }
    }
}

struct RestView: View {
    let rest: RestCountdown
    let bpm: Int?
    let adjust: (Int) -> Void
    let skip: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = rest.remaining(at: context.date)
            VStack {
                Text("组间休息").font(.headline)
                ZStack {
                    Circle().stroke(.secondary.opacity(0.3), lineWidth: 6)
                    Circle().trim(from: 0, to: Double(remaining) / Double(rest.duration))
                        .stroke(Color("volt"), style: StrokeStyle(lineWidth: 6, lineCap: .round))
                        .rotationEffect(.degrees(-90))
                    Text("\(remaining) 秒").font(.title2.bold()).monospacedDigit()
                }.frame(width: 82, height: 82)
                if let bpm { Label("\(bpm) bpm", systemImage: "heart.fill").foregroundStyle(.pink) }
                HStack {
                    Button("−15 秒") { adjust(-15) }.disabled(rest.duration <= 15)
                    Button("+15 秒") { adjust(15) }.disabled(rest.duration >= 300)
                }
                Button("跳过休息", action: skip)
            }
        }
    }
}
