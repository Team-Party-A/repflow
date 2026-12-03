import Combine
import CoreMotion

/// 计次只依赖运动样本；训练级健康授权独立处理。
final class CurlSampling: NSObject, ObservableObject {
    enum Phase: Equatable {
        case idle, preparing, counting
        case stopped(Date)
        case interrupted(String, Date)
    }

    @Published private(set) var phase = Phase.idle
    @Published private(set) var count = 0
    private(set) var hasSample = false
    private(set) var setID: UUID?
    private var counter = CurlRepCounter()
    var metrics: [RepMetric] { counter.metrics }
    private let motion = CMMotionManager()
    private var watchdog: Timer?
    private var lastSampleAt: TimeInterval = 0

    func start(_ id: UUID) {
        reset(for: id)
        guard motion.isDeviceMotionAvailable else {
            interrupt("当前设备无法读取运动样本，请在 Apple Watch 上重新开组。")
            return
        }
        beginMotion(id)
        monitorSamples()
    }

    func reset(for id: UUID) {
        cancel()
        counter.reset()
        setID = id
        count = 0
        hasSample = false
        phase = .preparing
    }

    private func monitorSamples() {
        lastSampleAt = ProcessInfo.processInfo.systemUptime
        watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            let limit: TimeInterval = self.hasSample ? 2 : 10
            if ProcessInfo.processInfo.systemUptime - self.lastSampleAt >= limit {
                self.interrupt(self.hasSample ? "运动样本已中断，请核对已记录的次数。" : "未收到运动样本，请检查权限后重新开组。")
            }
        }
    }

    private func beginMotion(_ id: UUID) {
        motion.deviceMotionUpdateInterval = 1.0 / 50
        motion.startDeviceMotionUpdates(using: .xArbitraryZVertical, to: .main) {
            [weak self] value, error in
            guard let self, self.setID == id else { return }
            if let error {
                self.interrupt(error.localizedDescription)
                return
            }
            guard let value else { return }
            let a = value.userAcceleration
            let r = value.rotationRate
            let g = value.gravity
            self.append(
                .init(
                    timestamp: value.timestamp, userAccelerationG: .init(a.x, a.y, a.z),
                    rotationRateRadS: .init(r.x, r.y, r.z), gravityG: .init(g.x, g.y, g.z)), for: id
            )
        }
    }

    func append(_ sample: CurlRepCounter.Sample, for id: UUID) {
        guard setID == id, phase == .preparing || phase == .counting else { return }
        let previousGaps = counter.gapCount
        counter.append(sample)
        if counter.gapCount != previousGaps {
            interrupt("运动样本出现间断，本组已停止计次。")
            return
        }
        hasSample = true
        lastSampleAt = ProcessInfo.processInfo.systemUptime
        if phase != .counting { phase = .counting }
        if count != counter.count { count = counter.count }
    }

    func stop() {
        guard phase == .counting else { return }
        phase = .stopped(Date())
        count = counter.finish()
        stopSensors()
    }

    func interrupt(_ reason: String) {
        guard phase == .preparing || phase == .counting else { return }
        phase = .interrupted(reason, Date())
        count = counter.finish()
        stopSensors()
    }

    func cancel() {
        setID = nil
        phase = .idle
        stopSensors()
    }

    private func stopSensors() {
        watchdog?.invalidate()
        watchdog = nil
        motion.stopDeviceMotionUpdates()
    }
}
