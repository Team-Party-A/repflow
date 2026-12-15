import Foundation
import SwiftData
import os

private let logger = Logger(subsystem: "repflow", category: "workout-pull")

/// 契约 `docs/api/openapi.yaml` 的 WorkoutSet 响应项
struct CloudWorkoutSet: Decodable, Equatable {
    let setID: UUID
    let exerciseID: String
    let finalRepCount: Int
    let estimatedRepCount: Int?
    let recordSource: SetRecordSource
    let weightGrams: Int?

    enum CodingKeys: String, CodingKey {
        case setID = "set_id"
        case exerciseID = "exercise_id"
        case finalRepCount = "final_rep_count"
        case estimatedRepCount = "estimated_rep_count"
        case recordSource = "record_source"
        case weightGrams = "weight_grams"
    }
}

/// 契约 `docs/api/openapi.yaml` 的 Workout 响应项
struct CloudWorkout: Equatable {
    let workoutID: UUID
    let revision: Int32
    let recordKind: String
    let startedAt: Date
    let endedAt: Date?
    let timeZone: String
    let sets: [CloudWorkoutSet]

    var inferredOrigin: WorkoutOrigin {
        sets.contains { $0.recordSource == .automatic } ? .watch : .phone
    }
}

extension CloudWorkout: Decodable {
    private enum CodingKeys: String, CodingKey {
        case workoutID = "workout_id"
        case revision
        case recordKind = "record_kind"
        case startedAt = "started_at"
        case endedAt = "ended_at"
        case timeZone = "time_zone"
        case sets
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        workoutID = try container.decode(UUID.self, forKey: .workoutID)
        let decodedRevision = try container.decode(Int32.self, forKey: .revision)
        guard decodedRevision >= 1 else {
            throw DecodingError.dataCorruptedError(
                forKey: .revision, in: container,
                debugDescription: "无效 revision：\(decodedRevision)")
        }
        revision = decodedRevision
        recordKind = try container.decode(String.self, forKey: .recordKind)
        let startedRaw = try container.decode(String.self, forKey: .startedAt)
        guard let parsedStart = TemplateTime.parse(startedRaw) else {
            throw DecodingError.dataCorruptedError(
                forKey: .startedAt, in: container, debugDescription: "不是 UTC 时间：\(startedRaw)")
        }
        startedAt = parsedStart
        if let endedRaw = try container.decodeIfPresent(String.self, forKey: .endedAt) {
            guard let parsedEnd = TemplateTime.parse(endedRaw) else {
                throw DecodingError.dataCorruptedError(
                    forKey: .endedAt, in: container, debugDescription: "不是 UTC 时间：\(endedRaw)")
            }
            endedAt = parsedEnd
        } else {
            endedAt = nil
        }
        timeZone = try container.decode(String.self, forKey: .timeZone)
        sets = try container.decode([CloudWorkoutSet].self, forKey: .sets)
    }
}

struct CloudWorkoutPage: Decodable, Equatable {
    let items: [CloudWorkout]
    let nextCursor: String?

    enum CodingKeys: String, CodingKey {
        case items
        case nextCursor = "next_cursor"
    }
}

extension APIClient {
    /// 拉取一页已同步训练；`limit` 上限为契约定义的 100
    func listWorkoutsPage(
        cursor: String? = nil, limit: Int = 100, token: String
    ) async throws -> CloudWorkoutPage {
        var query = [URLQueryItem(name: "limit", value: String(limit))]
        if let cursor { query.append(URLQueryItem(name: "cursor", value: cursor)) }
        let data = try await send("workouts", method: "GET", token: token, query: query)
        do {
            return try JSONDecoder().decode(CloudWorkoutPage.self, from: data)
        } catch {
            throw APIError.undecodable
        }
    }
}

/// 本机训练用于云端合并的轻量快照，和 SwiftData 脱钩便于单测
struct LocalWorkoutSnapshot: Equatable {
    let workoutID: UUID
    let revision: Int32
    let confirmedRevision: Int32?
    let hasPendingTask: Bool
    /// 本轮开始拉取前即已同步；用于避免把拉取期间刚上传的新记录误判为「他端已删」
    let wasSyncedBeforeFetch: Bool

    var isSynced: Bool {
        confirmedRevision == revision
    }
}

enum WorkoutPullAction: Equatable {
    /// 云端有、本机没有且未在本机删除：写入本地并直接标为已同步
    case insert(CloudWorkout)
    /// 本机已同步且无待上传修改，云端 revision 更高：更新内容并保留本机独有字段
    case update(CloudWorkout)
    /// 拉取前即已同步、无待上传修改、且完整云端列表已不包含它：视为他端已删，从本地移除
    case remove(UUID)
}

/// 云端训练与本机训练的纯函数合并规则
enum WorkoutMerge {
    static func pullActions(
        local: [LocalWorkoutSnapshot], deletedIDs: Set<UUID>, cloud: [CloudWorkout]
    ) -> [WorkoutPullAction] {
        let byID = Dictionary(
            local.map { ($0.workoutID, $0) }, uniquingKeysWith: { first, _ in first })
        var actions: [WorkoutPullAction] = []
        var cloudIDs = Set<UUID>()

        for remote in cloud {
            guard remote.recordKind == "actual", !remote.sets.isEmpty else { continue }
            cloudIDs.insert(remote.workoutID)
            // 本机已删（含 DELETE 仍在待发队列中）：绝不因拉取复活
            if deletedIDs.contains(remote.workoutID) { continue }
            guard let mine = byID[remote.workoutID] else {
                actions.append(.insert(remote))
                continue
            }
            // 本机有待上传修改或失败重试任务时，不覆盖本地内容
            if mine.hasPendingTask { continue }
            if remote.revision > mine.revision {
                actions.append(.update(remote))
            }
        }

        for mine in local
        where mine.wasSyncedBeforeFetch && mine.isSynced && !mine.hasPendingTask
            && !cloudIDs.contains(mine.workoutID)
        {
            actions.append(.remove(mine.workoutID))
        }
        return actions
    }
}

/// 从后端 `GET /api/v1/workouts` 拉取当前账号已同步训练并合并到本地 SwiftData。
/// 与 UploadQueue 分离，保证单向上传队列语义和既有单测不变；由调用方先推后拉。
@MainActor
final class WorkoutPull: ObservableObject {
    private let context: ModelContext
    private let api: APIClient?
    private let accounts: AccountStore
    private let pageLimit: Int
    private var isRunning = false
    private var queuedUserID: UUID?

    init(
        context: ModelContext, api: APIClient?, accounts: AccountStore, pageLimit: Int = 100
    ) {
        self.context = context
        self.api = api
        self.accounts = accounts
        self.pageLimit = pageLimit
    }

    func sync(userID: UUID) {
        Task { await run(userID: userID) }
    }

    func run(userID: UUID) async {
        queuedUserID = userID
        guard !isRunning else { return }
        isRunning = true
        defer { isRunning = false }
        while let next = queuedUserID {
            queuedUserID = nil
            await pullOnce(userID: next)
        }
    }

    private func pullOnce(userID: UUID) async {
        guard let api, activeToken(of: userID) != nil else { return }
        let syncedBeforeFetch = syncedWorkoutIDs(of: userID)
        guard let cloud = await fetchAllPages(userID: userID, api: api) else { return }
        // 全部页拉完后再次确认仍是同一账号，避免退出或切号后写入上一位账号的数据
        guard accounts.current?.userID == userID else { return }

        let pendingTaskIDs = pendingUploadIDs(of: userID)
        let deletedIDs = deletedWorkoutIDs(of: userID)
        let localSnapshots = workouts(of: userID).map { workout in
            LocalWorkoutSnapshot(
                workoutID: workout.workoutID,
                revision: workout.revision,
                confirmedRevision: workout.confirmedRevision,
                hasPendingTask: pendingTaskIDs.contains(workout.workoutID),
                wasSyncedBeforeFetch: syncedBeforeFetch.contains(workout.workoutID))
        }
        let actions = WorkoutMerge.pullActions(
            local: localSnapshots, deletedIDs: deletedIDs, cloud: cloud)
        guard !actions.isEmpty else { return }

        do {
            for action in actions {
                apply(action, userID: userID)
            }
            try context.save()
            logger.info("workout pull applied: user=\(userID), actions=\(actions.count)")
        } catch {
            context.rollback()
            logger.error("save pulled workouts failed: user=\(userID), error=\(error)")
        }
    }

    /// 完整分页拉取，遇到重复/空游标、鉴权失效或任一页失败即中止返回 nil，不做半截合并
    private func fetchAllPages(userID: UUID, api: APIClient) async -> [CloudWorkout]? {
        var byID: [UUID: CloudWorkout] = [:]
        var order: [UUID] = []
        var seenCursors = Set<String>()
        var cursor: String?

        repeat {
            guard let token = activeToken(of: userID) else { return nil }
            do {
                let page = try await api.listWorkoutsPage(
                    cursor: cursor, limit: pageLimit, token: token)
                for workout in page.items {
                    if let existing = byID[workout.workoutID] {
                        if workout.revision > existing.revision {
                            byID[workout.workoutID] = workout
                        }
                    } else {
                        byID[workout.workoutID] = workout
                        order.append(workout.workoutID)
                    }
                }
                if let next = page.nextCursor {
                    guard !next.isEmpty, seenCursors.insert(next).inserted else {
                        logger.error("workout pull got invalid cursor: user=\(userID)")
                        return nil
                    }
                    cursor = next
                } else {
                    cursor = nil
                }
            } catch APIError.server(401, _, _), APIError.badResponse(401) {
                logger.warning("workout pull unauthorized: user=\(userID)")
                accounts.expireToken(token, for: userID)
                return nil
            } catch {
                logger.error("workout pull failed: user=\(userID), error=\(error)")
                return nil
            }
        } while cursor != nil

        return order.compactMap { byID[$0] }
    }

    private func apply(_ action: WorkoutPullAction, userID: UUID) {
        switch action {
        case .insert(let remote):
            insert(remote, userID: userID)
        case .update(let remote):
            update(remote, userID: userID)
        case .remove(let workoutID):
            if let existing = workout(workoutID, of: userID) {
                context.delete(existing)
            }
        }
    }

    private func insert(_ remote: CloudWorkout, userID: UUID) {
        // 防御唯一键冲突：同一 workout_id、重复 set_id 或已被本机他账号占用的 set_id 跳过
        guard workoutGlobally(remote.workoutID) == nil,
            Set(remote.sets.map(\.setID)).count == remote.sets.count
        else {
            logger.error("skip pulled workout with colliding id: workout=\(remote.workoutID)")
            return
        }
        for remoteSet in remote.sets where setGlobally(remoteSet.setID) != nil {
            logger.error(
                "skip pulled insert set collision: w=\(remote.workoutID), s=\(remoteSet.setID)"
            )
            return
        }
        let workout = Workout(
            workoutID: remote.workoutID, userID: userID, startedAt: remote.startedAt,
            timeZone: remote.timeZone, origin: remote.inferredOrigin)
        workout.revision = remote.revision
        workout.confirmedRevision = remote.revision
        workout.uploadState = .pending
        workout.endedAt = remote.endedAt
        workout.endHandoffReceived = remote.endedAt != nil
        context.insert(workout)

        for (index, remoteSet) in remote.sets.enumerated() {
            let set = WorkoutSet(
                setID: remoteSet.setID, position: index + 1, exerciseID: remoteSet.exerciseID,
                finalRepCount: remoteSet.finalRepCount,
                estimatedRepCount: remoteSet.estimatedRepCount,
                recordSource: remoteSet.recordSource, weightGrams: remoteSet.weightGrams)
            context.insert(set)
            set.workout = workout
            if remoteSet.recordSource == .automatic && setIDRecord(remoteSet.setID) == nil {
                context.insert(SetIDRecord(setID: remoteSet.setID, workoutID: remote.workoutID))
            }
        }
    }

    private func update(_ remote: CloudWorkout, userID: UUID) {
        guard let workout = workout(remote.workoutID, of: userID),
            Set(remote.sets.map(\.setID)).count == remote.sets.count
        else { return }
        let existingByID = Dictionary(
            workout.sets.map { ($0.setID, $0) }, uniquingKeysWith: { first, _ in first })
        for remoteSet in remote.sets where existingByID[remoteSet.setID] == nil {
            if setGlobally(remoteSet.setID) != nil {
                logger.error(
                    "skip pulled update set collision: w=\(remote.workoutID), s=\(remoteSet.setID)"
                )
                return
            }
        }

        let targetIDs = Set(remote.sets.map(\.setID))
        let removedSets = workout.sets.filter { !targetIDs.contains($0.setID) }
        for existing in removedSets {
            workout.sets.removeAll { $0.setID == existing.setID }
            context.delete(existing)
        }

        for (index, remoteSet) in remote.sets.enumerated() {
            if let existing = existingByID[remoteSet.setID] {
                if existing.exerciseID != remoteSet.exerciseID { existing.repMetricsData = nil }
                existing.position = index + 1
                existing.exerciseID = remoteSet.exerciseID
                existing.finalRepCount = remoteSet.finalRepCount
                existing.estimatedRepCount = remoteSet.estimatedRepCount
                existing.recordSourceRaw = remoteSet.recordSource.rawValue
                existing.weightGrams = remoteSet.weightGrams
            } else {
                let set = WorkoutSet(
                    setID: remoteSet.setID, position: index + 1, exerciseID: remoteSet.exerciseID,
                    finalRepCount: remoteSet.finalRepCount,
                    estimatedRepCount: remoteSet.estimatedRepCount,
                    recordSource: remoteSet.recordSource, weightGrams: remoteSet.weightGrams)
                context.insert(set)
                set.workout = workout
                if remoteSet.recordSource == .automatic && setIDRecord(remoteSet.setID) == nil {
                    context.insert(SetIDRecord(setID: remoteSet.setID, workoutID: remote.workoutID))
                }
            }
        }

        workout.revision = remote.revision
        workout.confirmedRevision = remote.revision
        workout.uploadState = .pending
        workout.startedAt = remote.startedAt
        workout.endedAt = remote.endedAt
        if remote.endedAt != nil { workout.endHandoffReceived = true }
        workout.timeZone = remote.timeZone
    }

    private func activeToken(of userID: UUID) -> String? {
        accounts.current?.userID == userID ? accounts.token(for: userID) : nil
    }

    private func syncedWorkoutIDs(of userID: UUID) -> Set<UUID> {
        let pending = pendingUploadIDs(of: userID)
        return Set(
            workouts(of: userID)
                .filter { $0.isSynced && !pending.contains($0.workoutID) }
                .map(\.workoutID))
    }

    private func workouts(of userID: UUID) -> [Workout] {
        do {
            return try context.fetch(
                FetchDescriptor<Workout>(predicate: WorkoutStore.owned(by: userID)))
        } catch {
            logger.error("fetch workouts failed: user=\(userID), error=\(error)")
            return []
        }
    }

    private func pendingUploadIDs(of userID: UUID) -> Set<UUID> {
        do {
            let tasks = try context.fetch(
                FetchDescriptor<UploadTask>(predicate: WorkoutStore.uploadTasks(of: userID)))
            return Set(tasks.map(\.workoutID))
        } catch {
            logger.error("fetch upload tasks failed: user=\(userID), error=\(error)")
            return []
        }
    }

    private func deletedWorkoutIDs(of userID: UUID) -> Set<UUID> {
        do {
            let markers = try context.fetch(
                FetchDescriptor<DeletedWorkout>(predicate: #Predicate { $0.userID == userID }))
            return Set(markers.map(\.workoutID))
        } catch {
            logger.error("fetch deleted workouts failed: user=\(userID), error=\(error)")
            return []
        }
    }

    private func workout(_ workoutID: UUID, of userID: UUID) -> Workout? {
        do {
            return try context.fetch(
                FetchDescriptor<Workout>(
                    predicate: #Predicate { $0.workoutID == workoutID && $0.userID == userID })
            ).first
        } catch {
            logger.error("fetch workout failed: workout=\(workoutID), error=\(error)")
            return nil
        }
    }

    private func workoutGlobally(_ workoutID: UUID) -> Workout? {
        do {
            return try context.fetch(
                FetchDescriptor<Workout>(predicate: #Predicate { $0.workoutID == workoutID })
            ).first
        } catch {
            logger.error("fetch global workout failed: workout=\(workoutID), error=\(error)")
            return nil
        }
    }

    private func setGlobally(_ setID: UUID) -> WorkoutSet? {
        do {
            return try context.fetch(
                FetchDescriptor<WorkoutSet>(predicate: #Predicate { $0.setID == setID })
            ).first
        } catch {
            logger.error("fetch global set failed: set=\(setID), error=\(error)")
            return nil
        }
    }

    private func setIDRecord(_ setID: UUID) -> SetIDRecord? {
        do {
            return try context.fetch(
                FetchDescriptor<SetIDRecord>(predicate: #Predicate { $0.setID == setID })
            ).first
        } catch {
            logger.error("fetch set id record failed: set=\(setID), error=\(error)")
            return nil
        }
    }
}
