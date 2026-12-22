import Foundation
import SwiftData

/// 某个登录账号看到的训练数据。切换账号就换一个 store；退出登录不删任何记录。
/// 所有改内容的写入都在这里生成上传任务，并和内容在同一次 save 里落盘。
@MainActor
struct WorkoutStore {
    let context: ModelContext
    let userID: UUID

    static func makeContainer(inMemory: Bool = false) throws -> ModelContainer {
        try ModelContainer(
            for: Workout.self, WorkoutSet.self, UploadTask.self, DeletedWorkout.self,
            SetIDRecord.self, Account.self, TrainingTemplate.self, TrainingTarget.self,
            configurations: ModelConfiguration(isStoredInMemoryOnly: inMemory))
    }

    /// 按账号过滤的唯一写法；各页面的 @Query 也用它，测试经 `workouts()` 覆盖到同一个谓词
    nonisolated static func owned(by userID: UUID) -> Predicate<Workout> {
        #Predicate { $0.userID == userID }
    }

    nonisolated static func uploadTasks(of userID: UUID) -> Predicate<UploadTask> {
        #Predicate { $0.userID == userID }
    }

    /// 历史列表的顺序：开始时间倒序；页面的 @Query 和 `workouts()` 共用
    nonisolated static func newestFirst() -> [SortDescriptor<Workout>] {
        [SortDescriptor(\.startedAt, order: .reverse)]
    }

    func workouts() throws -> [Workout] {
        let descriptor = FetchDescriptor<Workout>(
            predicate: Self.owned(by: userID), sortBy: Self.newestFirst())
        return try context.fetch(descriptor)
    }

    /// 新训练从 revision 1 开始，sets 按数组顺序编号
    @discardableResult
    func create(
        startedAt: Date, endedAt: Date? = nil, timeZone: String, origin: WorkoutOrigin,
        sets: [WorkoutSet]
    ) throws -> Workout {
        let workout = Workout(
            userID: userID, startedAt: startedAt, timeZone: timeZone, origin: origin)
        workout.endedAt = endedAt
        try commit {
            context.insert(workout)
            for (index, set) in sets.enumerated() {
                set.position = index + 1
                set.workout = workout
            }
            try enqueuePut(workout)
        }
        return workout
    }

    /// 改训练内容的唯一入口：内容、新 revision 和 PUT 任务在同一次 save 里落盘。
    /// 只在内容真正改动时调用，纯同步状态不走这里。
    func update(_ workout: Workout, edit: (Workout) -> Void) throws {
        precondition(workout.userID == userID, "workout \(workout.workoutID) 不属于当前账号")
        try commit {
            edit(workout)
            workout.revision += 1
            workout.uploadState = .pending
            try enqueuePut(workout)
        }
    }

    /// 删除整次训练：删内容、写删除标记、把任务换成 DELETE，在同一次 save 里完成。
    /// 从没上传过也要发 DELETE：后端先留下删除标记，才能挡住可能已经在途的 PUT。
    func delete(_ workout: Workout) throws {
        precondition(workout.userID == userID, "workout \(workout.workoutID) 不属于当前账号")
        try commit {
            let revision = workout.revision + 1
            let marker = DeletedWorkout(
                workoutID: workout.workoutID, userID: userID, revision: revision,
                endHandoffReceived: workout.endHandoffReceived)
            marker.pendingWatchDeletion = workout.origin == .watch
            context.insert(marker)
            try enqueue(.delete, workoutID: workout.workoutID, revision: revision, snapshot: nil)
            context.delete(workout)
        }
    }

    /// 修正一组的动作、次数或重量。三项都没变就什么都不写：revision 只在内容真正变化时加 1，
    /// 否则用户点开又保存会让后端多收一个版本
    func updateSet(_ set: WorkoutSet, in workout: Workout, to draft: DraftSet) throws {
        guard
            set.exerciseID != draft.exerciseID || set.finalRepCount != draft.reps
                || set.weightGrams != draft.weightGrams
        else { return }
        try update(workout) { _ in
            if set.exerciseID != draft.exerciseID { set.repMetricsData = nil }
            set.exerciseID = draft.exerciseID
            set.finalRepCount = draft.reps
            set.weightGrams = draft.weightGrams
        }
    }

    /// 备注和主观强度只存手机：不推进 revision，也不排上传任务
    func updateNotes(of workout: Workout, note: String, effort: Int?) throws {
        precondition(workout.userID == userID, "workout \(workout.workoutID) 不属于当前账号")
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        try commit {
            workout.note = trimmed.isEmpty ? nil : trimmed
            workout.effort = effort
        }
    }

    /// 在详情页补一组，排在最后；删组留下的空号不用补，展示按 position 排序
    func addSet(_ draft: DraftSet, to workout: Workout) throws {
        try update(workout) { edited in
            let set = WorkoutSet(
                position: (edited.sets.map(\.position).max() ?? 0) + 1,
                exerciseID: draft.exerciseID, finalRepCount: draft.reps, recordSource: .manual,
                weightGrams: draft.weightGrams)
            context.insert(set)
            set.workout = edited
        }
    }

    /// 删除一组。契约不允许空的 sets，删的是最后一组就改为删除整次训练
    func deleteSet(_ set: WorkoutSet, of workout: Workout) throws {
        guard workout.sets.count > 1 else { return try delete(workout) }
        try update(workout) { edited in
            edited.sets.removeAll { $0.setID == set.setID }
            context.delete(set)
        }
    }

    /// 手表发来的新组：SetIDRecord、组内容、新 revision 和 PUT 任务在同一次 save 里落盘。
    /// `existing` 为 nil 时按消息里的 workout_id 新建训练，归当前 store 的账号
    func receiveWatchSet(
        _ set: WorkoutSet, workoutID: UUID, startedAt: Date, timeZone: String,
        into existing: Workout?
    ) throws {
        try commit {
            context.insert(SetIDRecord(setID: set.setID, workoutID: workoutID))
            let workout: Workout
            if let existing {
                precondition(existing.userID == userID, "workout \(workoutID) 不属于当前账号")
                workout = existing
                workout.revision += 1
                workout.uploadState = .pending
            } else {
                workout = Workout(
                    workoutID: workoutID, userID: userID, startedAt: startedAt,
                    timeZone: timeZone, origin: .watch)
                context.insert(workout)
            }
            let ordered = workout.orderedSets
            // 补发可能乱序到达：排在最后一个序号更小的手表组之后，手机手动加的组位置不动
            let index = set.watchSetIndex ?? .max
            let insertAt =
                (ordered.lastIndex { ($0.watchSetIndex ?? .max) < index }).map { $0 + 1 } ?? 0
            context.insert(set)
            set.workout = workout
            var arranged = ordered
            arranged.insert(set, at: insertAt)
            for (offset, item) in arranged.enumerated() { item.position = offset + 1 }
            try enqueuePut(workout)
        }
    }

    /// 训练已在手机删除后才到的组：只登记 ID，不恢复训练
    func recordDeletedWatchSet(_ setID: UUID, workoutID: UUID) throws {
        try commit { context.insert(SetIDRecord(setID: setID, workoutID: workoutID)) }
    }

    /// 首次结束交接：写结束时间和交接标记，推进 revision 并排 PUT
    func receiveWatchEnd(_ workout: Workout, endedAt: Date, vitals: WorkoutVitals = WorkoutVitals())
        throws
    {
        let series = vitals.points.isEmpty ? nil : try JSONEncoder().encode(vitals.points)
        try update(workout) { edited in
            edited.endedAt = endedAt
            edited.endHandoffReceived = true
            edited.averageHeartRate = vitals.average
            edited.maximumHeartRate = vitals.maximum
            edited.activeEnergyKcal = vitals.kcal
            edited.heartRateSeries = series
        }
    }

    /// 训练已整体删除时收到结束消息：只记交接标记，之后的重复结束直接 ack
    func recordDeletedWatchEnd(_ marker: DeletedWorkout) throws {
        try commit { marker.endHandoffReceived = true }
    }

    /// 中途失败就整体回滚：context 是页面和上传队列共用的，留下半截改动会被别处的下一次
    /// save 带进库里，出现改了内容却没有任务的训练
    private func commit(_ changes: () throws -> Void) throws {
        do {
            try changes()
            try context.save()
        } catch {
            context.rollback()
            throw error
        }
    }

    private func enqueuePut(_ workout: Workout) throws {
        try enqueue(
            .put, workoutID: workout.workoutID, revision: workout.revision,
            snapshot: Self.requestBody(of: workout))
    }

    /// 已经在途的旧请求不受覆盖影响：上传队列按 revision 认领回执，旧回执不会删掉这个新任务
    private func enqueue(
        _ kind: UploadKind, workoutID: UUID, revision: Int32, snapshot: Data?
    ) throws {
        let existing = try context.fetch(
            FetchDescriptor<UploadTask>(predicate: #Predicate { $0.workoutID == workoutID })
        ).first
        let task = existing ?? UploadTask(workoutID: workoutID, userID: userID)
        if existing == nil { context.insert(task) }
        task.kind = kind
        task.revision = revision
        task.requestSnapshot = snapshot
        task.state = .waiting
        task.attemptCount = 0
        task.lastErrorCode = nil
    }

    /// 契约 WorkoutInput。可空字段在契约里也是必填，nil 要显式写成 null，不能省略
    private static func requestBody(of workout: Workout) throws -> Data {
        func orNull(_ value: Any?) -> Any { value ?? NSNull() }
        let utc = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
        let body: [String: Any] = [
            "revision": workout.revision,
            "record_kind": "actual",
            "started_at": workout.startedAt.formatted(utc),
            "ended_at": orNull(workout.endedAt?.formatted(utc)),
            "time_zone": workout.timeZone,
            "sets": workout.orderedSets.map { set -> [String: Any] in
                [
                    "set_id": set.setID.uuidString.lowercased(),
                    "exercise_id": set.exerciseID,
                    "final_rep_count": set.finalRepCount,
                    "estimated_rep_count": orNull(set.estimatedRepCount),
                    "record_source": set.recordSourceRaw,
                    "weight_grams": orNull(set.weightGrams),
                ]
            },
        ]
        return try JSONSerialization.data(
            withJSONObject: body, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}
