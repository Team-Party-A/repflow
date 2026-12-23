import Foundation

/// Counts a push to the top from consecutive Core Motion samples.
struct ShoulderPressRepCounter {
    private struct Braking {
        var peak: Double
        var timestamp: Double
        var verticalForearm: Double
        var pushAt: Double?
        var maximumRotation: Double
    }

    private(set) var count = 0
    private(set) var gapCount = 0
    private var isFinished = false
    private var lastSampleAt: Double?
    private var lastPushAt: Double?
    private var lastRepAt: Double?
    private var verticalAcceleration = 0.0
    private var braking: Braking?

    mutating func append(_ sample: CurlRepCounter.Sample) {
        let time = sample.timestamp
        let acceleration = sample.userAccelerationG
        let gravity = sample.gravityG
        let rotation = sample.rotationRateRadS
        guard !isFinished, time.isFinite, time >= 0,
            Self.finite(acceleration), Self.finite(gravity), Self.finite(rotation)
        else { return }
        let gravityLength = Self.length(gravity)
        guard (0.75...1.25).contains(gravityLength) else { return }
        let interval = lastSampleAt.map { time - $0 } ?? 0.02
        guard interval > 0 else { return }
        lastSampleAt = time
        if RepTiming.isGap(interval, at: time) {
            gapCount += 1
            braking = nil
            lastPushAt = nil
            verticalAcceleration = 0
            return
        }

        // Project onto world up so wrist roll does not change the acceleration sign.
        let product = acceleration * gravity
        let upward = -(product.x + product.y + product.z) / gravityLength
        verticalAcceleration += (1 - exp(-interval / 0.065)) * (upward - verticalAcceleration)
        if verticalAcceleration >= 0.12 { lastPushAt = time }

        // A push accelerates upwards, then brakes near the top. Confirm as braking subsides.
        if verticalAcceleration < -0.06 {
            let angularSpeed = Self.length(rotation)
            if var candidate = braking, candidate.peak <= verticalAcceleration {
                candidate.maximumRotation = max(angularSpeed, candidate.maximumRotation)
                braking = candidate
            } else {
                braking = Braking(
                    peak: verticalAcceleration, timestamp: time,
                    verticalForearm: abs(gravity.x) / gravityLength, pushAt: lastPushAt,
                    maximumRotation: max(braking?.maximumRotation ?? 0, angularSpeed))
            }
            return
        }

        guard let candidate = braking else { return }
        braking = nil
        let tolerance = RepTiming.tolerance(at: candidate.timestamp)
        guard candidate.peak <= -0.18, candidate.verticalForearm >= 0.55,
            candidate.maximumRotation >= 0.70,
            let pushAt = candidate.pushAt, candidate.timestamp - pushAt <= 0.65 + tolerance,
            lastRepAt.map({ candidate.timestamp - $0 >= 0.60 - tolerance }) ?? true
        else { return }
        count += 1
        lastRepAt = candidate.timestamp
        if lastPushAt == pushAt { lastPushAt = nil }
    }

    mutating func finish() -> Int {
        isFinished = true
        return count
    }

    private static func finite(_ vector: SIMD3<Double>) -> Bool {
        vector.x.isFinite && vector.y.isFinite && vector.z.isFinite
    }

    private static func length(_ vector: SIMD3<Double>) -> Double {
        let square = vector * vector
        return (square.x + square.y + square.z).squareRoot()
    }
}
