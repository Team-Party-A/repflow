import Foundation

/// 心率为整数 bpm，曲线以训练开始后的秒数为横轴。
struct HeartPoint: Codable, Equatable {
    let second: Int
    let bpm: Int
}

struct WorkoutVitals: Codable, Equatable {
    var average: Int?
    var maximum: Int?
    var kcal: Int?
    var points: [HeartPoint] = []

    var fields: [String: Any] {
        var result: [String: Any] = [:]
        result["avg_heart_rate_bpm"] = average
        result["max_heart_rate_bpm"] = maximum
        result["active_energy_kcal"] = kcal
        if !points.isEmpty { result["heart_rate_series"] = points.map { [$0.second, $0.bpm] } }
        return result
    }
}
