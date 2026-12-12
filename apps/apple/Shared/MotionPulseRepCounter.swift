import Foundation

enum AutomaticRepExercise: String, CaseIterable {
    case curl = "dumbbell_curl"
    case shoulderPress = "dumbbell_shoulder_press"
    case squat = "dumbbell_squat"
    case lateralRaise = "dumbbell_lateral_raise"
    case row = "dumbbell_row"
    case lunge = "dumbbell_lunge"
    case tricepsExtension = "dumbbell_overhead_triceps_extension"
    case benchPress = "bench_press"
    case barbellOverheadPress = "barbell_overhead_press"
    case barbellRow = "barbell_row"
    case reverseFly = "dumbbell_reverse_fly"
    case yRaise = "dumbbell_y_raise"
    case facePull = "cable_face_pull"
    case latPulldown = "lat_pulldown"
    case reverseLatPulldown = "reverse_lat_pulldown"
    case seatedMachineRow = "seated_machine_row"
    case seatedCableRow = "seated_cable_row"
    case hammerCurl = "dumbbell_hammer_curl"
    case inclineBenchPress = "incline_barbell_bench_press"
    case pecDeckFly = "pec_deck_fly"
    case tricepsPushdown = "cable_triceps_pushdown"

    var isTrial: Bool { pulseProfile != nil }

    var usesRelatedExerciseData: Bool {
        switch self {
        case .reverseFly, .yRaise, .facePull, .latPulldown, .reverseLatPulldown,
            .seatedMachineRow, .seatedCableRow, .hammerCurl, .inclineBenchPress,
            .pecDeckFly, .tricepsPushdown:
            true
        default:
            false
        }
    }

    var pulseProfile: MotionPulseRepCounter.Profile? {
        switch self {
        case .curl, .shoulderPress: nil
        case .squat:
            .init(signal: .accelerationMagnitude, threshold: 0.09, minimumInterval: 1.08)
        case .lateralRaise:
            .init(
                signal: .accelerationMagnitude, polarity: -1, threshold: 0.135,
                minimumInterval: 1.08)
        case .row:
            .init(
                signal: .accelerationMagnitude, baselineTime: 0.75, polarity: -1, threshold: 0.18,
                minimumInterval: 0.93)
        case .lunge:
            .init(signal: .accelerationMagnitude, threshold: 0.135, minimumInterval: 1.08)
        case .tricepsExtension:
            .init(
                signal: .forearmInclination, smoothingTime: 0.075, baselineTime: 0.75, polarity: -1,
                threshold: 0.15, minimumInterval: 1.08)
        case .benchPress:
            .init(
                signal: .accelerationMagnitude, baselineTime: 1.50, threshold: 0.09,
                minimumInterval: 0.90)
        case .barbellOverheadPress:
            .init(
                signal: .accelerationMagnitude, baselineTime: 1.50, polarity: -1, threshold: 0.125,
                minimumInterval: 1.08)
        case .barbellRow:
            .init(
                signal: .accelerationMagnitude, baselineTime: 1.50, polarity: -1, threshold: 0.09,
                minimumInterval: 0.75)
        case .reverseFly, .pecDeckFly:
            .init(
                signal: .accelerationMagnitude, smoothingTime: 0.12, baselineTime: 0.80,
                polarity: -1,
                threshold: 0.09, minimumInterval: 1.25)
        case .yRaise:
            Self.lateralRaise.pulseProfile
        case .facePull, .seatedMachineRow, .seatedCableRow:
            Self.barbellRow.pulseProfile
        case .latPulldown, .reverseLatPulldown:
            .init(
                signal: .accelerationMagnitude, baselineTime: 1.50, threshold: 0.065,
                minimumInterval: 1.25)
        case .hammerCurl:
            .init(
                signal: .relativeInclination, smoothingTime: 0.06, baselineTime: 0.80, polarity: -1,
                threshold: 0.14, minimumInterval: 0.48)
        case .inclineBenchPress:
            Self.benchPress.pulseProfile
        case .tricepsPushdown:
            .init(
                signal: .accelerationMagnitude, smoothingTime: 0.12, baselineTime: 1.50,
                threshold: 0.03, minimumInterval: 1.25)
        }
    }
}

/// Counts motion pulses for the exercise selected for this set. Filters use elapsed seconds
/// so the same profile can be applied to timestamped recordings and live samples.
struct MotionPulseRepCounter {
    struct Profile {
        enum Signal { case accelerationMagnitude, forearmInclination, relativeInclination }

        let signal: Signal
        var smoothingTime: Double = 0.20
        var baselineTime: Double = 1.45
        var polarity: Double = 1
        let threshold: Double
        let minimumInterval: Double
    }

    private struct FilterState {
        var smoothed: Double
        var baseline: Double
        var gravityEstimate: SIMD3<Double>
        let initialDirection: SIMD3<Double>
    }

    let profile: Profile
    private(set) var count = 0
    private(set) var gapCount = 0
    private var previousTime: Double?
    private var pulseStart: Double?
    private var lastCountedPulseStart: Double?
    private var filter: FilterState?
    private var finished = false

    mutating func append(_ sample: CurlRepCounter.Sample) {
        append(at: sample.timestamp, totalAccelerationG: sample.userAccelerationG + sample.gravityG)
    }

    /// RecoFit already includes gravity in its raw accelerometer channel.
    mutating func append(at time: Double, totalAccelerationG acceleration: SIMD3<Double>) {
        guard !finished, time.isFinite, time >= 0,
            acceleration.x.isFinite, acceleration.y.isFinite, acceleration.z.isFinite
        else { return }
        let interval = previousTime.map { time - $0 } ?? 0
        guard previousTime == nil || interval > 0 else { return }
        previousTime = time

        if interval > 0.20 {
            gapCount += 1
            filter = nil
            pulseStart = nil
        }

        guard var state = filter else {
            let direction = acceleration / max(magnitude(acceleration), 0.25)
            let value = signal(acceleration, initialDirection: direction)
            filter = FilterState(
                smoothed: value, baseline: value, gravityEstimate: acceleration,
                initialDirection: direction)
            return
        }

        let value: Double
        switch profile.signal {
        case .accelerationMagnitude:
            value = magnitude(acceleration)
        case .forearmInclination, .relativeInclination:
            let timeConstant = profile.signal == .relativeInclination ? 0.28 : 0.18
            state.gravityEstimate +=
                (acceleration - state.gravityEstimate) * smoothing(interval, time: timeConstant)
            value = signal(state.gravityEstimate, initialDirection: state.initialDirection)
        }
        state.smoothed +=
            (value - state.smoothed) * smoothing(interval, time: profile.smoothingTime)
        state.baseline +=
            (state.smoothed - state.baseline) * smoothing(interval, time: profile.baselineTime)
        filter = state
        let deviation = (state.smoothed - state.baseline) * profile.polarity

        if let start = pulseStart {
            guard deviation < profile.threshold * 0.22 else { return }
            pulseStart = nil
            if time - start <= 1.60,
                lastCountedPulseStart.map({ start - $0 >= profile.minimumInterval }) ?? true
            {
                count += 1
                lastCountedPulseStart = start
            }
        } else if deviation > profile.threshold {
            pulseStart = time
        }
    }

    mutating func finish() -> Int {
        finished = true
        return count
    }

    private func signal(
        _ acceleration: SIMD3<Double>, initialDirection: SIMD3<Double>
    ) -> Double {
        let length = magnitude(acceleration)
        switch profile.signal {
        case .accelerationMagnitude:
            return length
        case .forearmInclination:
            return abs(acceleration.x) / max(length, 0.25)
        case .relativeInclination:
            let projection = acceleration * initialDirection
            return (projection.x + projection.y + projection.z) / max(length, 0.25)
        }
    }

    private func magnitude(_ vector: SIMD3<Double>) -> Double {
        let squared = vector * vector
        return (squared.x + squared.y + squared.z).squareRoot()
    }

    private func smoothing(_ interval: Double, time: Double) -> Double {
        1 - exp(-interval / time)
    }
}
