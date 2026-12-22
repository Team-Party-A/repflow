import Foundation

/// 跟练中的一组。输入框里的文字原样保存，勾选时才校验；从模板开练时 planned 是模板的计划值，
/// 输入框留空就按计划值算
struct LiveSet: Identifiable, Equatable, Codable {
    var id = UUID()
    var repsText = ""
    var weightText = ""
    var plannedReps: Int?
    var plannedWeightGrams: Int?
    /// 勾选时刻，写进 `WorkoutSet.setEndedAt`；nil 表示还没完成
    var doneAt: Date?
    /// 可选是为了兼容升级前写下的草稿：缺这个键时非可选属性会让整份草稿解码失败
    private var warmup: Bool?

    var isWarmup: Bool {
        get { warmup ?? false }
        set { warmup = newValue }
    }

    var isDone: Bool { doneAt != nil }

    /// 按输入框（为空时按计划值）解析出的一组；不合法时抛出原因，这一组不能勾选
    func parsed(exerciseID: String) throws(SetInput.ValidationError) -> DraftSet {
        let reps =
            repsText.trimmingCharacters(in: .whitespaces).isEmpty
            ? plannedReps.map(String.init) ?? "" : repsText
        let weight =
            weightText.trimmingCharacters(in: .whitespaces).isEmpty
            ? SetInput.weightText(grams: plannedWeightGrams) : weightText
        return DraftSet(
            exerciseID: exerciseID, reps: try SetInput.reps(from: reps),
            weightGrams: try SetInput.weightGrams(from: weight))
    }
}

struct LiveExercise: Identifiable, Equatable, Codable {
    var id = UUID()
    var exerciseID: String
    var sets: [LiveSet]

    var isFinished: Bool { !sets.isEmpty && sets.allSatisfy(\.isDone) }
}

/// 组间休息：只存结束时刻，App 被杀掉或切后台回来后按当前时间算剩余
struct RestTimer: Equatable, Codable {
    static let step: TimeInterval = 15
    var endsAt: Date

    func remaining(at now: Date) -> TimeInterval { max(0, endsAt.timeIntervalSince(now)) }

    /// 减到底就等于跳过，不会出现负的剩余时间
    mutating func adjust(by seconds: TimeInterval, now: Date) {
        endsAt = max(now, endsAt.addingTimeInterval(seconds))
    }
}

/// 一次进行中的训练，也是落盘的草稿：每次改动都整份写盘，重新打开 App 时据此恢复
struct LiveWorkout: Equatable, Codable {
    var startedAt: Date
    var exercises: [LiveExercise]
    var rest: RestTimer?

    enum UnfinishedChoice {
        case markAllDone
        case discardUnfinished
    }

    /// 已勾选但输入不合法的组；exerciseID 是卡片的 id，页面据此展开卡片并定位到该行
    struct InvalidSet: Error, Equatable {
        let exerciseID: UUID
        let setID: UUID
        let reason: SetInput.ValidationError
    }

    init(startedAt: Date = Date(), exercises: [LiveExercise] = []) {
        self.startedAt = startedAt
        self.exercises = exercises
    }

    /// 模板展开后的组按相邻同动作合成一张卡片，计划值显示成灰字，不直接算完成
    init(startedAt: Date = Date(), planned: [DraftSet]) {
        var exercises: [LiveExercise] = []
        for draft in planned {
            let set = LiveSet(plannedReps: draft.reps, plannedWeightGrams: draft.weightGrams)
            if let last = exercises.indices.last, exercises[last].exerciseID == draft.exerciseID {
                exercises[last].sets.append(set)
            } else {
                exercises.append(LiveExercise(exerciseID: draft.exerciseID, sets: [set]))
            }
        }
        self.init(startedAt: startedAt, exercises: exercises)
    }

    var allSets: [LiveSet] { exercises.flatMap(\.sets) }
    var doneCount: Int { allSets.filter(\.isDone).count }
    var totalCount: Int { allSets.count }
    var isEmpty: Bool { exercises.isEmpty }

    /// 当前要做的那一组：按顺序第一组没勾的
    var currentSetID: UUID? { allSets.first { !$0.isDone }?.id }

    /// 勾选或取消勾选。勾选前校验，不合法时抛出原因、不改状态；勾选成功返回 true，
    /// 调用方据此开始组间休息
    @discardableResult
    mutating func toggle(_ setID: UUID, at now: Date = Date()) throws(SetInput.ValidationError)
        -> Bool
    {
        guard let (e, s) = index(of: setID) else { return false }
        if exercises[e].sets[s].isDone {
            exercises[e].sets[s].doneAt = nil
            return false
        }
        _ = try exercises[e].sets[s].parsed(exerciseID: exercises[e].exerciseID)
        exercises[e].sets[s].doneAt = now
        return true
    }

    /// 新的一组复制上一组的重量和次数（没填就沿用计划值），不带完成状态和热身标记
    mutating func addSet(to exerciseID: UUID) {
        guard let e = exercises.firstIndex(where: { $0.id == exerciseID }) else { return }
        var set = exercises[e].sets.last ?? LiveSet()
        set.id = UUID()
        set.doneAt = nil
        set.isWarmup = false
        exercises[e].sets.append(set)
    }

    /// 删掉最后一组时整张卡片一起删，免得留下没有组的动作
    mutating func deleteSet(_ setID: UUID) {
        guard let (e, s) = index(of: setID) else { return }
        exercises[e].sets.remove(at: s)
        if exercises[e].sets.isEmpty { exercises.remove(at: e) }
    }

    mutating func deleteExercise(_ id: UUID) {
        exercises.removeAll { $0.id == id }
    }

    /// 新加的动作带一组空行，重量预填上次成绩的最后一组
    mutating func addExercises(_ exerciseIDs: [String], history: [Workout]) {
        for exerciseID in exerciseIDs {
            let weight = previousSets(of: exerciseID, in: history).last?.weightGrams
            exercises.append(
                LiveExercise(
                    exerciseID: exerciseID,
                    sets: [LiveSet(weightText: SetInput.weightText(grams: weight))]))
        }
    }

    /// 上次成绩：本次开始之前，最近一次练过这个动作的训练里的正式组，没有时为空。
    /// 草稿可能隔很久才恢复，期间别的训练不算「上次」
    func previousSets(of exerciseID: String, in history: [Workout]) -> [WorkoutSet] {
        history.filter { workout in
            workout.startedAt < startedAt
                && workout.sets.contains { $0.exerciseID == exerciseID && !$0.isWarmup }
        }
        .max { $0.startedAt < $1.startedAt }?
        .workingSets.filter { $0.exerciseID == exerciseID } ?? []
    }

    /// 上次成绩缓存的依据。只看动作列表不够：云端历史和手表补传可能在开练之后才到，
    /// 组的修改则体现在 revision 上
    struct PreviousKey: Equatable {
        let exerciseIDs: Set<String>
        let revisions: [UUID: Int32]
    }

    func previousKey(in history: [Workout]) -> PreviousKey {
        PreviousKey(
            exerciseIDs: Set(exercises.map(\.exerciseID)),
            revisions: Dictionary(
                history.map { ($0.workoutID, $0.revision) }, uniquingKeysWith: { first, _ in first }
            )
        )
    }

    /// 各动作的上次成绩文案，没有历史的动作不在里面。只用于展示，不改已填的重量
    func previousTexts(in history: [Workout]) -> [String: String] {
        var texts: [String: String] = [:]
        for id in Set(exercises.map(\.exerciseID)) {
            texts[id] = Self.previousText(previousSets(of: id, in: history))
        }
        return texts
    }

    /// 「上次 8×45 · 6×45 kg」；都没有重量时只写次数「上次 12 · 10 次」。没有历史返回 nil
    static func previousText(_ sets: [WorkoutSet]) -> String? {
        guard !sets.isEmpty else { return nil }
        guard sets.contains(where: { ($0.weightGrams ?? 0) > 0 }) else {
            return "上次 \(sets.map { "\($0.finalRepCount)" }.joined(separator: " · ")) 次"
        }
        let items = sets.map { set in
            "\(set.finalRepCount)×\(set.weightGrams.map { SetInput.weightText(grams: $0) } ?? "—")"
        }
        return "上次 \(items.joined(separator: " · ")) kg"
    }

    /// 点「完成训练」时还有没勾的组：全部标为完成（逐组校验，有不合法的就整体不改），
    /// 或者丢弃没勾的组
    mutating func resolveUnfinished(_ choice: UnfinishedChoice, at now: Date = Date())
        throws(SetInput.ValidationError)
    {
        switch choice {
        case .markAllDone:
            for exercise in exercises {
                for set in exercise.sets where !set.isDone {
                    _ = try set.parsed(exerciseID: exercise.exerciseID)
                }
            }
            for e in exercises.indices {
                for s in exercises[e].sets.indices where !exercises[e].sets[s].isDone {
                    exercises[e].sets[s].doneAt = now
                }
            }
        case .discardUnfinished:
            for e in exercises.indices { exercises[e].sets.removeAll { !$0.isDone } }
            exercises.removeAll { $0.sets.isEmpty }
        }
    }

    /// 只有勾选过的组会保存和上传，按卡片和组的顺序排。勾选后还能改输入框，
    /// 所以这里重新校验；有不合法的就抛出第一处，不能悄悄漏掉
    func completedSets() throws(InvalidSet) -> [WorkoutSet] {
        var completed: [WorkoutSet] = []
        for exercise in exercises {
            for set in exercise.sets {
                guard let doneAt = set.doneAt else { continue }
                let draft: DraftSet
                do throws(SetInput.ValidationError) {
                    draft = try set.parsed(exerciseID: exercise.exerciseID)
                } catch {
                    throw InvalidSet(exerciseID: exercise.id, setID: set.id, reason: error)
                }
                let saved = WorkoutSet(
                    position: 0, exerciseID: draft.exerciseID, finalRepCount: draft.reps,
                    recordSource: .manual, weightGrams: draft.weightGrams)
                saved.setEndedAt = doneAt
                saved.isWarmup = set.isWarmup
                completed.append(saved)
            }
        }
        return completed
    }

    mutating func startRest(seconds: Int, at now: Date = Date()) {
        rest = RestTimer(endsAt: now.addingTimeInterval(TimeInterval(seconds)))
    }

    private func index(of setID: UUID) -> (Int, Int)? {
        for (e, exercise) in exercises.enumerated() {
            if let s = exercise.sets.firstIndex(where: { $0.id == setID }) { return (e, s) }
        }
        return nil
    }
}

/// 未完成训练的草稿，一个账号一份，存成 Application Support 下的 JSON 文件。
/// 只存在手机上，完成或放弃训练时删除
struct LiveWorkoutDraftStore {
    let url: URL

    init(userID: UUID, directory: URL = .applicationSupportDirectory) {
        url = directory.appending(path: "live-workout-\(userID.uuidString).json")
    }

    func load() -> LiveWorkout? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(LiveWorkout.self, from: data)
    }

    func save(_ workout: LiveWorkout) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(workout).write(to: url, options: .atomic)
    }

    func clear() {
        try? FileManager.default.removeItem(at: url)
    }
}

/// 完成总结页的统计，只算已保存的组
struct LiveWorkoutSummary: Equatable {
    let duration: TimeInterval
    let volumeGrams: Int
    let exerciseCount: Int
    let setCount: Int
    let totalReps: Int
}

extension LiveWorkoutSummary {
    init(workout: Workout) {
        duration = TrainingStats.duration(of: workout) ?? 0
        volumeGrams = workout.workingSets.reduce(0) { $0 + TrainingStats.volumeGrams(of: $1) }
        exerciseCount = Set(workout.sets.map(\.exerciseID)).count
        setCount = workout.workingSets.count
        totalReps = workout.totalReps
    }
}
