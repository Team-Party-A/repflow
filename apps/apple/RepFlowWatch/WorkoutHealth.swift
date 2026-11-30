import Combine
import HealthKit

struct HeartReadings {
    private var readings: [(date: Date, bpm: Double)] = []

    mutating func append(date: Date, bpm: Double) {
        guard bpm.isFinite, (1...1000).contains(bpm),
            readings.last.map({ date > $0.date }) ?? true
        else { return }
        readings.append((date, bpm))
    }

    func summary(from start: Date, through end: Date, includeCurve: Bool = false) -> WorkoutVitals {
        let samples = readings.filter { $0.date >= start && $0.date <= end }
        guard !samples.isEmpty else { return WorkoutVitals() }
        var result = WorkoutVitals(
            average: Int((samples.reduce(0) { $0 + $1.bpm } / Double(samples.count)).rounded()),
            maximum: samples.map { Int($0.bpm.rounded()) }.max())
        if includeCurve {
            // 为 1000 个组 ID 留出空间；超长训练仍覆盖完整横轴。
            let interval = max(5, Int(ceil(end.timeIntervalSince(start) / 1000)))
            for sample in samples {
                let second = Int(sample.date.timeIntervalSince(start))
                if let last = result.points.last, second - last.second < interval { continue }
                result.points.append(HeartPoint(second: second, bpm: Int(sample.bpm.rounded())))
            }
        }
        return result
    }
}

final class WorkoutHealth: NSObject, ObservableObject, HKWorkoutSessionDelegate,
    HKLiveWorkoutBuilderDelegate
{
    @Published private(set) var bpm: Int?
    @Published private(set) var kcal: Int?
    @Published private(set) var notice: String?
    private(set) var readings = HeartReadings()
    private let store = HKHealthStore()
    private let heart = HKQuantityType(.heartRate)
    private let energy = HKQuantityType(.activeEnergyBurned)
    private let beats = HKUnit.count().unitDivided(by: .minute())
    private var session: HKWorkoutSession?
    private var builder: HKLiveWorkoutBuilder?
    private var displayTimer: Timer?
    private var workoutID: UUID?
    /// 直到收到 stopped 才结束采集。独立持有旧会话，允许用户返回首页。
    private var finishingSessions: [HKWorkoutSession: Date] = [:]

    func start(_ workout: ManualWorkout) {
        guard workoutID != workout.id else { return }
        discard()
        workoutID = workout.id
        notice = nil
        guard HKHealthStore.isHealthDataAvailable() else { return }
        store.requestAuthorization(toShare: [HKObjectType.workoutType()], read: [heart, energy]) {
            _, error in
            DispatchQueue.main.async {
                guard self.workoutID == workout.id else { return }
                if let error {
                    self.notice = error.localizedDescription
                    return
                }
                guard self.store.authorizationStatus(for: .workoutType()) == .sharingAuthorized
                else { return }
                do {
                    let config = HKWorkoutConfiguration()
                    config.activityType = .traditionalStrengthTraining
                    config.locationType = .indoor
                    let session = try HKWorkoutSession(
                        healthStore: self.store, configuration: config)
                    let builder = session.associatedWorkoutBuilder()
                    self.session = session
                    self.builder = builder
                    session.delegate = self
                    builder.delegate = self
                    builder.dataSource = HKLiveWorkoutDataSource(
                        healthStore: self.store, workoutConfiguration: config)
                    session.startActivity(with: workout.startedAt)
                    builder.beginCollection(withStart: workout.startedAt) { success, error in
                        DispatchQueue.main.async {
                            guard self.builder === builder else { return }
                            guard success else {
                                self.notice = error?.localizedDescription ?? "健康数据采集未启动"
                                self.discard()
                                return
                            }
                            self.displayTimer = Timer.scheduledTimer(
                                withTimeInterval: 1, repeats: true
                            ) { [weak self] _ in
                                self?.refreshDisplay()
                            }
                        }
                    }
                } catch { self.notice = error.localizedDescription }
            }
        }
    }

    func workoutBuilder(
        _ workoutBuilder: HKLiveWorkoutBuilder, didCollectDataOf types: Set<HKSampleType>
    ) {
        DispatchQueue.main.async {
            guard self.builder === workoutBuilder else { return }
            // 按测量时间去重，曲线和组内汇总不随界面刷新频率重复计数。
            if types.contains(self.heart), let stats = workoutBuilder.statistics(for: self.heart),
                let quantity = stats.mostRecentQuantity(),
                let time = stats.mostRecentQuantityDateInterval()?.end
            {
                self.readings.append(date: time, bpm: quantity.doubleValue(for: self.beats))
            }
        }
    }

    private func refreshDisplay() {
        guard let builder else { return }
        if let quantity = builder.statistics(for: heart)?.mostRecentQuantity() {
            let value = quantity.doubleValue(for: beats)
            if value.isFinite, (1...1000).contains(value) { bpm = Int(value.rounded()) }
        }
        if let sum = builder.statistics(for: energy)?.sumQuantity() {
            kcal = Int(sum.doubleValue(for: .kilocalorie()).rounded())
        }
    }

    func summary(from start: Date, through end: Date) -> WorkoutVitals {
        var result = readings.summary(from: start, through: end, includeCurve: true)
        // HealthKit 的整次统计也覆盖合并送达的采样批次。
        if let statistics = builder?.statistics(for: heart) {
            if let average = statistics.averageQuantity() {
                result.average = Int(average.doubleValue(for: beats).rounded())
            }
            if let maximum = statistics.maximumQuantity() {
                result.maximum = Int(maximum.doubleValue(for: beats).rounded())
            }
        }
        guard result.average != nil else { return result }
        refreshDisplay()
        result.kcal = kcal
        return result
    }

    func finish(at end: Date) {
        guard let session else {
            discard()
            return
        }
        displayTimer?.invalidate()
        displayTimer = nil
        self.builder = nil
        self.session = nil
        workoutID = nil
        finishingSessions[session] = end
        session.stopActivity(with: end)
    }

    private func saveStoppedSession(_ session: HKWorkoutSession, end: Date) {
        let builder = session.associatedWorkoutBuilder()
        builder.endCollection(withEnd: end) { success, error in
            guard success else {
                builder.discardWorkout()
                session.end()
                DispatchQueue.main.async {
                    self.notice = "健康 App 写入失败：\(error?.localizedDescription ?? "无法结束采集")"
                }
                return
            }
            builder.finishWorkout { workout, error in
                session.end()
                if workout == nil {
                    DispatchQueue.main.async {
                        self.notice = "健康 App 写入失败：\(error?.localizedDescription ?? "未生成训练")"
                    }
                }
            }
        }
    }

    func discard() {
        displayTimer?.invalidate()
        displayTimer = nil
        workoutID = nil
        let previous = session
        session = nil
        previous?.end()
        builder?.discardWorkout()
        builder = nil
        readings = HeartReadings()
        bpm = nil
        kcal = nil
    }

    func workoutBuilderDidCollectEvent(_ workoutBuilder: HKLiveWorkoutBuilder) {}
    func workoutSession(
        _ workoutSession: HKWorkoutSession, didChangeTo toState: HKWorkoutSessionState,
        from fromState: HKWorkoutSessionState, date: Date
    ) {
        guard toState == .stopped else { return }
        DispatchQueue.main.async {
            if let end = self.finishingSessions.removeValue(forKey: workoutSession) {
                self.saveStoppedSession(workoutSession, end: end)
            }
        }
    }

    func workoutSession(_ workoutSession: HKWorkoutSession, didFailWithError error: Error) {
        DispatchQueue.main.async {
            if self.finishingSessions.removeValue(forKey: workoutSession) != nil {
                workoutSession.associatedWorkoutBuilder().discardWorkout()
                workoutSession.end()
                self.notice = "健康 App 写入失败：\(error.localizedDescription)"
                return
            }
            guard self.session === workoutSession else { return }
            self.notice = "健康数据采集已中断：\(error.localizedDescription)"
            self.discard()
        }
    }
}
