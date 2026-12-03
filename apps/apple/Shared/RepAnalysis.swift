import Foundation

struct RepMetric: Codable, Equatable, Identifiable {
    let index: Int
    let liftSeconds: Double
    let lowerSeconds: Double
    let amplitudeDegrees: Double

    var id: Int { index }
    var duration: Double { liftSeconds + lowerSeconds }

    enum CodingKeys: String, CodingKey {
        case index
        case liftSeconds = "lift_seconds"
        case lowerSeconds = "lower_seconds"
        case amplitudeDegrees = "amplitude_degrees"
    }

    var isValid: Bool {
        [liftSeconds, lowerSeconds, amplitudeDegrees, duration].allSatisfy { $0.isFinite && $0 > 0 }
    }
}

extension CurlRepCounter {
    var metrics: [RepMetric] {
        reps.enumerated().map { index, rep in
            RepMetric(
                index: index + 1, liftSeconds: rep.peakAt - rep.startedAt,
                lowerSeconds: rep.endedAt - rep.peakAt, amplitudeDegrees: rep.amplitudeDegrees)
        }
    }
}

struct RepAnalysis {
    let tempoVariation: Double
    let amplitudeChange: Double
    let durationChange: Double
    let comparedReps: Int

    private static let threshold = 0.15

    init?(metrics: [RepMetric]) {
        guard metrics.count >= 3, metrics.allSatisfy(\.isValid) else { return nil }
        let durations = metrics.map(\.duration)
        let averageDuration = Self.mean(durations)
        let variation = durations.map { pow($0 / averageDuration - 1, 2) }
        tempoVariation = Self.mean(variation).squareRoot()
        let third = metrics.count / 3
        comparedReps = third
        let firstAmplitude = Self.mean(metrics.prefix(third).map(\.amplitudeDegrees))
        let lastAmplitude = Self.mean(metrics.suffix(third).map(\.amplitudeDegrees))
        amplitudeChange = lastAmplitude / firstAmplitude - 1
        durationChange =
            Self.mean(Array(durations.suffix(third))) / Self.mean(Array(durations.prefix(third)))
            - 1
    }

    var hint: String {
        let amplitudeDrop = -amplitudeChange
        if amplitudeDrop > Self.threshold && amplitudeDrop >= durationChange {
            return
                "后 \(comparedReps) 次幅度下降 \(amplitudeDrop.formatted(.percent.precision(.fractionLength(0))))"
        }
        if durationChange > Self.threshold {
            return
                "后 \(comparedReps) 次用时增加 \(durationChange.formatted(.percent.precision(.fractionLength(0))))"
        }
        return tempoVariation > Self.threshold ? "本组节奏有波动" : "节奏稳定"
    }

    private static func mean(_ values: [Double]) -> Double {
        values.reduce(0) { $0 + $1 / Double(values.count) }
    }
}
