import Combine
import Foundation
import WatchKit

/// 历史手动组没有训练消息，读取旧快照时保持本地记录。
struct ManualTrainingSet: Codable, Identifiable {
    var id = UUID()
    let exerciseID: String
    let startedAt: Date
    var endedAt: Date?
    var message: TrainingMessage?
    // Keep the persisted key for records created before automatic shoulder press support.
    var automaticCurl: Bool?
    var frozenEstimate: Int?
    var interruption: String?
    var repMetrics: [RepMetric]?
    var vitals: WorkoutVitals?
    var weightGrams: Int?
    var reps = 0
}

struct ManualWorkout: Codable, Identifiable {
    var id = UUID()
    let startedAt: Date
    let timeZone: String
    var endedAt: Date?
    var sets: [ManualTrainingSet] = []
    var candidate: ManualTrainingSet?

    var rest: RestCountdown?
    var vitals: WorkoutVitals?
    var endMessage: TrainingMessage?

    var readyMessages: [TrainingMessage] {
        let groups = sets.compactMap(\.message).filter { $0.delivery != .delivered }
        if groups.isEmpty, let endMessage, endMessage.delivery != .delivered { return [endMessage] }
        return groups
    }

    var totalReps: Int { sets.reduce(0) { $0 + $1.reps } }
}

struct ManualTrainingSnapshot: Codable {
    var version = 1
    var workouts: [ManualWorkout] = []
    var currentID: UUID?
    /// 只保留已执行删除的 ID。另一块配对手表不能替原表确认一个未知 ID。
    var deletedWorkoutIDs: Set<UUID>?
}

final class ManualTraining: ObservableObject {
    enum Phase { case choose, active, review, rest, summary }

    @Published private(set) var snapshot = ManualTrainingSnapshot()
    @Published private(set) var errorMessage = ""
    @Published private(set) var storageReady = false
    var outboxChanged: (() -> Void)?
    private let playRestAlert: ((WKHapticType) -> Void)?
    private var restWakeup: DispatchWorkItem?
    private var secondRestTap: DispatchWorkItem?
    private let fileURL: URL
    private let write: (Data, URL) throws -> Void

    static var defaultFileURL: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("manual-training.json")
    }

    init(
        fileURL: URL = ManualTraining.defaultFileURL,
        playRestAlert: ((WKHapticType) -> Void)? = nil,
        write: @escaping (Data, URL) throws -> Void = { data, url in
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: .atomic)
        }
    ) {
        self.playRestAlert = playRestAlert
        self.fileURL = fileURL
        self.write = write
        reload()
    }

    var current: ManualWorkout? { snapshot.workouts.first { $0.id == snapshot.currentID } }
    var currentSetNumber: Int { (current?.sets.count ?? 0) + 1 }

    var phase: Phase {
        guard let current else { return .choose }
        if current.endedAt != nil { return .summary }
        if let candidate = current.candidate {
            return candidate.endedAt == nil ? .active : .review
        }
        return .rest
    }

    func reload() {
        do {
            let loaded: ManualTrainingSnapshot
            do {
                loaded = try JSONDecoder().decode(
                    ManualTrainingSnapshot.self, from: Data(contentsOf: fileURL))
            } catch CocoaError.fileReadNoSuchFile {
                loaded = ManualTrainingSnapshot()
            }
            guard loaded.version == 1,
                loaded.currentID == nil
                    || loaded.workouts.contains(where: { $0.id == loaded.currentID })
            else { throw CocoaError(.fileReadCorruptFile) }
            for workout in loaded.workouts {
                guard
                    workout.sets.allSatisfy({ (1...9999).contains($0.reps) && $0.endedAt != nil }),
                    workout.candidate.map({ (0...9999).contains($0.reps) }) ?? true,
                    workout.endedAt == nil || workout.candidate == nil
                else { throw CocoaError(.fileReadCorruptFile) }
            }
            snapshot = loaded
            storageReady = true
            scheduleRestAlert()
            errorMessage = ""
            outboxChanged?()
        } catch {
            restWakeup?.cancel()
            storageReady = false
            errorMessage = "读取手表训练记录失败，原文件已保留。请重试：\(error.localizedDescription)"
        }
    }

    func startSet(
        exerciseID: String, automaticCurl: Bool? = nil, weightGrams: Int? = nil,
        at date: Date = Date()
    ) {
        guard storageReady, phase == .choose || phase == .rest,
            ExerciseCatalog.exercise(id: exerciseID) != nil
        else { return }
        guard weightGrams.map({ (0...SetInput.maxWeightGrams).contains($0) }) ?? true else {
            return
        }
        guard automaticCurl != true || RepSampling.Mode(rawValue: exerciseID) != nil else {
            return
        }
        if let automaticCurl, let first = current?.sets.first,
            (first.message != nil) != automaticCurl
        {
            errorMessage = "请先结束本次训练，再切换记录方式。"
            return
        }
        var next = snapshot
        if current == nil {
            let workout = ManualWorkout(startedAt: date, timeZone: TimeZone.current.identifier)
            next.workouts.append(workout)
            next.currentID = workout.id
        }
        guard let index = next.workouts.firstIndex(where: { $0.id == next.currentID }) else {
            return
        }
        next.workouts[index].rest = nil
        next.workouts[index].candidate = ManualTrainingSet(
            exerciseID: exerciseID, startedAt: date,
            automaticCurl: automaticCurl == true ? true : nil, weightGrams: weightGrams)
        persist(next)
    }

    func endSet(at date: Date = Date()) {
        guard phase == .active, let candidate = current?.candidate, candidate.automaticCurl != true
        else { return }
        guard date >= candidate.startedAt else {
            clockError()
            return
        }
        updateCurrent { $0.candidate?.endedAt = date }
    }

    func freezeAutomaticCount(
        setID: UUID, estimate: Int, at end: Date, interruption: String? = nil,
        metrics: [RepMetric] = []
    ) {
        guard phase == .active, let candidate = current?.candidate, candidate.id == setID,
            candidate.automaticCurl == true, (0...Int(Int32.max)).contains(estimate)
        else { return }
        guard end >= candidate.startedAt else {
            clockError()
            return
        }
        updateCurrent {
            $0.candidate?.endedAt = end
            $0.candidate?.frozenEstimate = estimate
            $0.candidate?.interruption = interruption
            $0.candidate?.repMetrics = metrics.isEmpty ? nil : metrics
            $0.candidate?.reps = min(estimate, 9999)
        }
    }

    func adjustReps(by delta: Int) {
        guard let candidate = current?.candidate,
            phase == .review || (phase == .active && candidate.automaticCurl != true),
            delta == -1 || delta == 1, (0...9999).contains(candidate.reps + delta)
        else { return }
        updateCurrent { $0.candidate?.reps += delta }
    }

    func saveSet(
        estimatedRepCount: Int? = nil, vitals: WorkoutVitals? = nil, at date: Date = Date()
    ) {
        guard phase == .review, let current, var candidate = current.candidate else { return }
        guard (1...9999).contains(candidate.reps) else {
            errorMessage = "0 次不能保存，请增加次数或放弃本组。"
            return
        }
        let estimate = candidate.frozenEstimate ?? estimatedRepCount
        guard candidate.automaticCurl != true || candidate.frozenEstimate != nil else { return }
        // v1 的结束清单必须包含全部组。同次训练不能混合手动组和自动组。
        if let first = current.sets.first, (first.message == nil) != (estimate == nil) {
            errorMessage = "请结束本次训练，再切换记录方式。"
            return
        }
        candidate.vitals = vitals
        if let estimate {
            do {
                guard current.sets.count < 1000 else { throw MessageError.limit }
                candidate.message = try TrainingMessage.saved(
                    candidate, in: current, estimate: estimate)
            } catch {
                errorMessage = error.localizedDescription
                return
            }
        }
        updateCurrent {
            $0.sets.append(candidate)
            $0.rest = RestCountdown(start: date)
            $0.candidate = nil
        }
    }

    func adjustRest(by seconds: Int) {
        guard current?.rest != nil else { return }
        updateCurrent { $0.rest?.adjust(seconds) }
    }

    func clearRest() { updateCurrent { $0.rest = nil } }

    // 由持有整次训练的模型调度，落腕或页面重建时沿用已保存的截止时间。
    private func scheduleRestAlert(minimumDelay: TimeInterval = 0) {
        restWakeup?.cancel()
        guard playRestAlert != nil, let rest = current?.rest else { return }
        let target = rest.warned ? rest.deadline : rest.deadline.addingTimeInterval(-10)
        let work = DispatchWorkItem { [weak self] in self?.deliverRestAlert(for: rest, at: Date()) }
        restWakeup = work
        DispatchQueue.main.asyncAfter(
            deadline: .now() + max(minimumDelay, target.timeIntervalSinceNow), execute: work)
    }

    func deliverRestAlert(for rest: RestCountdown, at now: Date) {
        guard storageReady, current?.rest == rest else { return }
        let remaining = rest.remaining(at: now)
        let saved: Bool
        if remaining == 0 {
            saved = updateCurrent { $0.rest = nil }
        } else if remaining <= 10 && !rest.warned {
            saved = updateCurrent { $0.rest?.warned = true }
        } else {
            scheduleRestAlert()
            return
        }
        guard saved else {
            scheduleRestAlert(minimumDelay: 1)
            return
        }
        if remaining == 0 {
            playRestAlert?(.notification)
        } else if let playRestAlert {
            secondRestTap?.cancel()
            playRestAlert(.click)
            // 加时仍是同一段休息，让已经开始的双击播完；跳过或归零则停止。
            let tap = DispatchWorkItem { [weak self] in
                guard let self, self.storageReady, let active = self.current?.rest,
                    active.start == rest.start, active.deadline > Date()
                else { return }
                playRestAlert(.click)
            }
            secondRestTap = tap
            DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(800), execute: tap)
        }
    }

    /// 调用方先展示破坏性操作确认；此处只丢弃候选，已确认组不变。
    func discardSet() {
        guard phase == .review || phase == .active else { return }
        updateCurrent { $0.candidate = nil }
    }

    func finishWorkout(
        discardCandidate: Bool = false, at date: Date = Date(), vitals: WorkoutVitals? = nil
    ) {
        guard let current, current.endedAt == nil else { return }
        guard current.candidate == nil || discardCandidate else {
            errorMessage = "请先结束本组并核对，或确认放弃本组后再结束训练。"
            return
        }
        guard date >= current.startedAt,
            current.sets.allSatisfy({ date >= ($0.endedAt ?? $0.startedAt) })
        else {
            clockError()
            return
        }
        let endMessage: TrainingMessage?
        do {
            endMessage =
                current.sets.first?.message == nil
                ? nil : try TrainingMessage.ended(current, at: date, vitals: vitals)
        } catch {
            errorMessage = error.localizedDescription
            return
        }
        // 结束消息和结束状态同时落盘，是否可投递由组 ack 推导。
        updateCurrent {
            $0.candidate = nil
            $0.endedAt = date
            $0.endMessage = endMessage
            $0.vitals = vitals
            $0.rest = nil
        }
    }

    func prepareNewWorkout() {
        guard phase == .summary else { return }
        var next = snapshot
        next.currentID = nil
        persist(next)
    }

    func applyDeletion(_ id: UUID) -> Bool {
        guard storageReady else { return false }
        if snapshot.deletedWorkoutIDs?.contains(id) == true { return true }
        guard let index = snapshot.workouts.firstIndex(where: { $0.id == id }) else { return false }
        var next = snapshot
        next.workouts.remove(at: index)
        if next.currentID == id { next.currentID = nil }
        if next.deletedWorkoutIDs == nil { next.deletedWorkoutIDs = [] }
        next.deletedWorkoutIDs?.insert(id)
        return persist(next)
    }

    func updateDelivery(workoutID: UUID, setID: UUID?, to status: TrainingMessage.Delivery) {
        var next = snapshot
        guard let w = next.workouts.firstIndex(where: { $0.id == workoutID }) else { return }
        if let setID {
            guard let i = next.workouts[w].sets.firstIndex(where: { $0.id == setID }),
                let message = next.workouts[w].sets[i].message,
                message.delivery != .delivered, message.delivery != status
            else { return }
            next.workouts[w].sets[i].message?.delivery = status
        } else {
            guard let message = next.workouts[w].endMessage,
                message.delivery != .delivered, message.delivery != status,
                next.workouts[w].sets.allSatisfy({ $0.message?.delivery == .delivered })
            else { return }
            next.workouts[w].endMessage?.delivery = status
        }
        persist(next)
    }

    func reportInvalidMessage(_ error: Error) { errorMessage = error.localizedDescription }

    @discardableResult
    private func updateCurrent(_ change: (inout ManualWorkout) -> Void) -> Bool {
        guard let index = snapshot.workouts.firstIndex(where: { $0.id == snapshot.currentID })
        else {
            return false
        }
        var next = snapshot
        change(&next.workouts[index])
        return persist(next)
    }

    @discardableResult
    private func persist(_ next: ManualTrainingSnapshot) -> Bool {
        guard storageReady else { return false }
        do {
            try write(JSONEncoder().encode(next), fileURL)
            let previousRest = current?.rest
            snapshot = next
            if current?.rest != previousRest { scheduleRestAlert() }
            errorMessage = ""
            outboxChanged?()
            return true
        } catch {
            errorMessage = "保存失败，当前内容已保留。请重试刚才的操作：\(error.localizedDescription)"
            return false
        }
    }

    private func clockError() {
        errorMessage = "系统时间早于本组或训练开始时间，请检查手表时间后重试。"
    }
}
