/// Core Motion timestamps are seconds since boot. Subtracting two rounded timestamps
/// can put an exact boundary on either side of the limit, especially after long uptime.
enum RepTiming {
    static func tolerance(at timestamp: Double) -> Double {
        min(1e-6, 2 * max(1, timestamp).ulp)
    }

    static func isGap(_ interval: Double, at timestamp: Double) -> Bool {
        interval > 0.20 + tolerance(at: timestamp)
    }
}

struct CurlRepCounter {
    struct Sample {
        let timestamp: Double
        let userAccelerationG: SIMD3<Double>
        let rotationRateRadS: SIMD3<Double>
        let gravityG: SIMD3<Double>
    }

    struct Rep {
        let startedAt: Double
        let peakAt: Double
        let endedAt: Double
        let amplitudeDegrees: Double
    }

    private enum Phase {
        case waitingForQuiet
        case ready
        case moving
    }

    private static let windowSeconds = 0.20
    private static let minimumInterval = 0.90
    private static let quietRate = 0.20
    private static let minimumPeakRate = 1.50
    private static let minimumLift = 0.45
    private static let returnFraction = 0.85
    private static let assistedReturnFraction = 0.70
    private static let minimumGravityCosine = 0.90
    private static let minimumTurnReturn = 0.50

    private(set) var reps: [Rep] = []
    var count: Int { reps.count }
    private(set) var gapCount = 0
    private var isFinished = false
    private var phase = Phase.waitingForQuiet
    private var previousSample: Sample?
    private var lastCountTime: Double?
    private var window: [(timestamp: Double, rate: Double)] = []
    private var rateSum = 0.0
    private var startGravity: SIMD3<Double> = .zero
    private var angle = 0.0
    private var highestAngle = 0.0
    private var reachedPeak = false
    private var liftStartedAt = 0.0
    private var liftPeakAt = 0.0
    private var bottom: (angle: Double, sample: Sample, reachedPeak: Bool)?

    mutating func append(_ sample: Sample) {
        guard !isFinished, sample.timestamp.isFinite, sample.timestamp >= 0,
            Self.isFinite(sample.userAccelerationG), Self.isFinite(sample.rotationRateRadS),
            Self.isFinite(sample.gravityG)
        else { return }

        let previous = previousSample
        let interval = previous.map { sample.timestamp - $0.timestamp } ?? 0
        guard previous == nil || interval > 0 else { return }
        previousSample = sample
        if RepTiming.isGap(interval, at: sample.timestamp) {
            gapCount += 1
            phase = .waitingForQuiet
            window.removeAll(keepingCapacity: true)
            rateSum = 0
        }

        let rate = -sample.rotationRateRadS.y
        window.append((sample.timestamp, rate))
        rateSum += rate
        while let first = window.first, first.timestamp < sample.timestamp - Self.windowSeconds {
            rateSum -= window.removeFirst().rate
        }
        let smoothRate = rateSum / Double(window.count)
        switch phase {
        case .waitingForQuiet:
            if abs(smoothRate) <= Self.quietRate { phase = .ready }
            return
        case .ready:
            guard smoothRate > Self.quietRate, let previous else { return }
            startLift(from: previous)
        case .moving:
            break
        }

        angle += smoothRate * interval
        // A pause or a small bounce is not a new lift. Wait for both lift thresholds,
        // then split at the low point so the next rep keeps its full rise.
        if smoothRate >= Self.minimumPeakRate { bottom?.reachedPeak = true }
        if let bottom, bottom.reachedPeak, angle - bottom.angle >= Self.minimumLift {
            confirm(at: bottom.sample.timestamp)
            let rise = angle - bottom.angle
            startLift(from: bottom.sample)
            angle = rise
            reachedPeak = true
        }
        if angle > highestAngle {
            highestAngle = angle
            liftPeakAt = sample.timestamp
            bottom = nil
        }
        reachedPeak = reachedPeak || smoothRate >= Self.minimumPeakRate
        guard reachedPeak, highestAngle >= Self.minimumLift else {
            if angle <= 0 { phase = .ready }
            return
        }
        guard smoothRate < 0 else { return }

        // At the top the gyro is quiet too. Count only after a measured return.
        let returned = highestAngle - angle
        let gravityConfirmsReturn =
            returned >= Self.assistedReturnFraction * highestAngle
            && Self.hasReturnedToStart(sample.gravityG, startGravity)
        guard returned >= Self.returnFraction * highestAngle || gravityConfirmsReturn else {
            if returned >= Self.minimumLift, returned >= Self.minimumTurnReturn * highestAngle,
                angle < (bottom?.angle ?? highestAngle)
            {
                bottom = (angle, sample, false)
            }
            return
        }
        phase = .ready
        confirm(at: sample.timestamp)
    }

    private mutating func startLift(from sample: Sample) {
        startGravity = sample.gravityG
        liftStartedAt = sample.timestamp
        angle = 0
        highestAngle = 0
        reachedPeak = false
        bottom = nil
        phase = .moving
    }

    private mutating func confirm(at time: Double) {
        if let lastCountTime, time - lastCountTime < Self.minimumInterval { return }
        reps.append(
            Rep(
                startedAt: liftStartedAt, peakAt: liftPeakAt, endedAt: time,
                amplitudeDegrees: highestAngle * 180 / .pi))
        lastCountTime = time
    }

    mutating func finish() -> Int {
        isFinished = true
        return count
    }

    mutating func reset() {
        self = Self()
    }

    private static func isFinite(_ vector: SIMD3<Double>) -> Bool {
        vector.x.isFinite && vector.y.isFinite && vector.z.isFinite
    }

    private static func hasReturnedToStart(
        _ gravity: SIMD3<Double>, _ start: SIMD3<Double>
    ) -> Bool {
        let product = gravity * start
        let gravitySquared = gravity * gravity
        let startSquared = start * start
        let lengthProduct =
            (gravitySquared.x + gravitySquared.y + gravitySquared.z).squareRoot()
            * (startSquared.x + startSquared.y + startSquared.z).squareRoot()
        guard lengthProduct > 0, lengthProduct.isFinite else { return false }
        let cosine = (product.x + product.y + product.z) / lengthProduct
        return cosine >= minimumGravityCosine
    }
}
