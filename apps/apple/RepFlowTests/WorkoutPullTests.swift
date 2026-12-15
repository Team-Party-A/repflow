import SwiftData
import XCTest

@testable import RepFlow

private func date(_ text: String) -> Date { TemplateTime.parse(text)! }

private func cloudSet(
    id: UUID = UUID(), exerciseID: String = "dumbbell_curl", finalRepCount: Int = 12,
    estimatedRepCount: Int? = 11, recordSource: SetRecordSource = .automatic,
    weightGrams: Int? = 10000
) -> CloudWorkoutSet {
    CloudWorkoutSet(
        setID: id, exerciseID: exerciseID, finalRepCount: finalRepCount,
        estimatedRepCount: estimatedRepCount, recordSource: recordSource,
        weightGrams: weightGrams)
}

private func cloudWorkout(
    id: UUID = UUID(), revision: Int32 = 1, recordKind: String = "actual",
    startedAt: String = "2026-12-10T08:00:00Z", endedAt: String? = "2026-12-10T08:30:00Z",
    timeZone: String = "Asia/Shanghai", sets: [CloudWorkoutSet] = [cloudSet()]
) -> CloudWorkout {
    CloudWorkout(
        workoutID: id, revision: revision, recordKind: recordKind,
        startedAt: date(startedAt), endedAt: endedAt.map(date), timeZone: timeZone, sets: sets)
}

private func workoutJSON(
    id: UUID, revision: Int = 1, recordKind: String = "actual",
    startedAt: String = "2026-12-10T08:00:00Z", endedAt: String? = "2026-12-10T08:30:00Z",
    timeZone: String = "Asia/Shanghai", sets: [[String: Any]]
) -> [String: Any] {
    [
        "workout_id": id.uuidString.lowercased(),
        "revision": revision,
        "record_kind": recordKind,
        "started_at": startedAt,
        "ended_at": endedAt ?? NSNull(),
        "time_zone": timeZone,
        "sets": sets,
    ]
}

private func setJSON(
    id: UUID = UUID(), exerciseID: String = "dumbbell_curl", finalRepCount: Int = 12,
    estimatedRepCount: Int? = 11, recordSource: SetRecordSource = .automatic,
    weightGrams: Int? = 10000
) -> [String: Any] {
    [
        "set_id": id.uuidString.lowercased(),
        "exercise_id": exerciseID,
        "final_rep_count": finalRepCount,
        "estimated_rep_count": estimatedRepCount ?? NSNull(),
        "record_source": recordSource.rawValue,
        "weight_grams": weightGrams ?? NSNull(),
    ]
}

private func pageData(items: [[String: Any]], nextCursor: String? = nil) -> Data {
    let payload: [String: Any] = [
        "items": items,
        "next_cursor": nextCursor ?? NSNull(),
    ]
    return try! JSONSerialization.data(withJSONObject: payload)
}

final class WorkoutPullDecodingTests: XCTestCase {
    func testDecodesContractFieldsFractionalTimestampsAndInferredOrigin() throws {
        let watchWorkoutID = UUID()
        let phoneWorkoutID = UUID()
        let autoSetID = UUID()
        let manualSetID = UUID()
        let data = pageData(
            items: [
                workoutJSON(
                    id: watchWorkoutID, revision: 2,
                    startedAt: "2026-12-10T08:00:00.123456Z", endedAt: "2026-12-10T08:45:00Z",
                    sets: [
                        setJSON(
                            id: autoSetID, exerciseID: "dumbbell_curl", finalRepCount: 12,
                            estimatedRepCount: 11, recordSource: .automatic, weightGrams: 10000)
                    ]),
                workoutJSON(
                    id: phoneWorkoutID, revision: 1,
                    startedAt: "2026-12-11T09:00:00Z", endedAt: nil,
                    sets: [
                        setJSON(
                            id: manualSetID, exerciseID: "push_up", finalRepCount: 20,
                            estimatedRepCount: nil, recordSource: .manual, weightGrams: nil)
                    ]),
            ], nextCursor: "opaque-cursor")

        let page = try JSONDecoder().decode(CloudWorkoutPage.self, from: data)
        XCTAssertEqual(page.nextCursor, "opaque-cursor")
        XCTAssertEqual(page.items.count, 2)

        let first = page.items[0]
        XCTAssertEqual(first.workoutID, watchWorkoutID)
        XCTAssertEqual(first.revision, 2)
        XCTAssertEqual(first.startedAt, date("2026-12-10T08:00:00.123456Z"))
        XCTAssertEqual(first.endedAt, date("2026-12-10T08:45:00Z"))
        XCTAssertEqual(first.inferredOrigin, .watch)
        XCTAssertEqual(first.sets[0].setID, autoSetID)
        XCTAssertEqual(first.sets[0].weightGrams, 10000)

        let second = page.items[1]
        XCTAssertEqual(second.workoutID, phoneWorkoutID)
        XCTAssertNil(second.endedAt)
        XCTAssertEqual(second.inferredOrigin, .phone)
        XCTAssertNil(second.sets[0].estimatedRepCount)
        XCTAssertNil(second.sets[0].weightGrams)
    }

    func testRejectsInvalidRevisionAndNonUTCTimestamp() {
        let zeroRevision = try! JSONSerialization.data(
            withJSONObject: workoutJSON(id: UUID(), revision: 0, sets: [setJSON()]))
        XCTAssertThrowsError(try JSONDecoder().decode(CloudWorkout.self, from: zeroRevision))

        let offsetTimestamp = try! JSONSerialization.data(
            withJSONObject: workoutJSON(
                id: UUID(), startedAt: "2026-12-10T08:00:00+08:00", sets: [setJSON()]))
        XCTAssertThrowsError(try JSONDecoder().decode(CloudWorkout.self, from: offsetTimestamp))

        let offsetEndedAt = try! JSONSerialization.data(
            withJSONObject: workoutJSON(
                id: UUID(), endedAt: "2026-12-10T08:30:00+08:00", sets: [setJSON()]))
        XCTAssertThrowsError(try JSONDecoder().decode(CloudWorkout.self, from: offsetEndedAt))
    }
}

final class WorkoutMergeTests: XCTestCase {
    func testInsertsCloudOnlyAndSkipsNonActualOrEmptySets() {
        let valid = cloudWorkout()
        let planned = cloudWorkout(recordKind: "planned")
        let empty = cloudWorkout(sets: [])

        let actions = WorkoutMerge.pullActions(
            local: [], deletedIDs: [], cloud: [valid, planned, empty])
        XCTAssertEqual(actions, [.insert(valid)])
    }

    func testDoesNotResurrectLocallyDeletedWorkout() {
        let deletedID = UUID()
        let remote = cloudWorkout(id: deletedID, revision: 5)
        let actions = WorkoutMerge.pullActions(
            local: [], deletedIDs: [deletedID], cloud: [remote])
        XCTAssertEqual(actions, [])
    }

    func testSkipsWorkoutWithPendingUploadTaskEvenWhenCloudRevisionIsHigher() {
        let id = UUID()
        let local = LocalWorkoutSnapshot(
            workoutID: id, revision: 2, confirmedRevision: 1,
            hasPendingTask: true, wasSyncedBeforeFetch: false)
        let remote = cloudWorkout(id: id, revision: 3)
        XCTAssertEqual(
            WorkoutMerge.pullActions(local: [local], deletedIDs: [], cloud: [remote]), [])
    }

    func testUpdatesSyncedWorkoutOnlyWhenCloudRevisionIsHigher() {
        let id = UUID()
        let local = LocalWorkoutSnapshot(
            workoutID: id, revision: 2, confirmedRevision: 2,
            hasPendingTask: false, wasSyncedBeforeFetch: true)

        XCTAssertEqual(
            WorkoutMerge.pullActions(
                local: [local], deletedIDs: [], cloud: [cloudWorkout(id: id, revision: 1)]), [])
        XCTAssertEqual(
            WorkoutMerge.pullActions(
                local: [local], deletedIDs: [], cloud: [cloudWorkout(id: id, revision: 2)]), [])

        let newer = cloudWorkout(id: id, revision: 3)
        XCTAssertEqual(
            WorkoutMerge.pullActions(local: [local], deletedIDs: [], cloud: [newer]),
            [.update(newer)])
    }

    func testRemovesOnlyPreviouslySyncedCleanWorkoutMissingFromCloud() {
        let goneID = UUID()
        let concurrentID = UUID()
        let unsyncedID = UUID()
        let pendingEditID = UUID()

        let snapshots = [
            LocalWorkoutSnapshot(
                workoutID: goneID, revision: 1, confirmedRevision: 1,
                hasPendingTask: false, wasSyncedBeforeFetch: true),
            LocalWorkoutSnapshot(
                workoutID: concurrentID, revision: 1, confirmedRevision: 1,
                hasPendingTask: false, wasSyncedBeforeFetch: false),
            LocalWorkoutSnapshot(
                workoutID: unsyncedID, revision: 1, confirmedRevision: nil,
                hasPendingTask: false, wasSyncedBeforeFetch: false),
            LocalWorkoutSnapshot(
                workoutID: pendingEditID, revision: 2, confirmedRevision: 1,
                hasPendingTask: true, wasSyncedBeforeFetch: true),
        ]

        XCTAssertEqual(
            WorkoutMerge.pullActions(local: snapshots, deletedIDs: [], cloud: []),
            [.remove(goneID)])
    }
}

@MainActor
final class WorkoutPullTests: XCTestCase {
    private let userA = UUID()
    private let userB = UUID()
    private let keychain = InMemoryTokenStore()
    private var accounts: AccountStore!
    private var container: ModelContainer!
    private var context: ModelContext!
    private var queue: UploadQueue!
    private var pull: WorkoutPull!
    private var pendingLogout: Task<Void, Never>?

    override func setUp() async throws {
        let defaults = UserDefaults(suiteName: "WorkoutPullTests")!
        defaults.removePersistentDomain(forName: "WorkoutPullTests")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = APIClient(
            baseURL: URL(string: "https://api.example.invalid:8080")!,
            session: URLSession(configuration: configuration))
        container = try WorkoutStore.makeContainer(inMemory: true)
        context = ModelContext(container)
        accounts = AccountStore(api: api, context: context, keychain: keychain, defaults: defaults)
        queue = UploadQueue(
            context: context, api: api, accounts: accounts, retryDelays: [.zero, .zero])
        pull = WorkoutPull(context: context, api: api, accounts: accounts, pageLimit: 2)
        try await signIn(userA, username: "alice", token: "token-a")
    }

    override func tearDown() async throws {
        StubURLProtocol.handler = nil
        StubURLProtocol.requests = []
    }

    private func signIn(_ userID: UUID, username: String, token: String) async throws {
        let body = Data(
            """
            {"user_id":"\(userID.uuidString.lowercased())","username":"\(username)",
             "access_token":"\(token)","token_type":"Bearer","expires_at":"2027-11-06T10:00:00Z"}
            """.utf8)
        StubURLProtocol.handler = { _ in (200, body) }
        try await accounts.login(username: username, password: "correct horse battery")
        StubURLProtocol.requests = []
    }

    @discardableResult
    private func seedSyncedWorkout(
        id: UUID = UUID(), userID: UUID, revision: Int32 = 1, origin: WorkoutOrigin = .phone,
        sets: [WorkoutSet]? = nil
    ) throws -> Workout {
        let workout = Workout(
            workoutID: id, userID: userID, startedAt: date("2026-12-09T08:00:00Z"),
            timeZone: "Asia/Shanghai", origin: origin)
        workout.revision = revision
        workout.confirmedRevision = revision
        workout.endedAt = date("2026-12-09T08:30:00Z")
        workout.endHandoffReceived = true
        context.insert(workout)
        let targetSets =
            sets ?? [
                WorkoutSet(
                    position: 1, exerciseID: "bench_press", finalRepCount: 8,
                    recordSource: .manual, weightGrams: 60000)
            ]
        for (index, set) in targetSets.enumerated() {
            set.position = index + 1
            context.insert(set)
            set.workout = workout
        }
        try context.save()
        return workout
    }

    private func storedWorkouts(of userID: UUID? = nil) throws -> [Workout] {
        let reader = ModelContext(container)
        if let userID {
            return try reader.fetch(
                FetchDescriptor<Workout>(predicate: WorkoutStore.owned(by: userID)))
        }
        return try reader.fetch(FetchDescriptor<Workout>())
    }

    private func storedTasks() throws -> [UploadTask] {
        try ModelContext(container).fetch(FetchDescriptor<UploadTask>())
    }

    private func storedSetIDRecords() throws -> [SetIDRecord] {
        try ModelContext(container).fetch(FetchDescriptor<SetIDRecord>())
    }

    func testFreshLoginPullsMultiPageHistoryWithoutCreatingUploadTasks() async throws {
        let watchID = UUID()
        let overlapID = UUID()
        let phoneID = UUID()
        let autoSetID = UUID()
        let overlapSetID = UUID()
        let phoneSetID = UUID()

        StubURLProtocol.handler = { request in
            let query =
                URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let cursor = query.first { $0.name == "cursor" }?.value
            if cursor == nil {
                return (
                    200,
                    pageData(
                        items: [
                            workoutJSON(
                                id: watchID, revision: 1,
                                startedAt: "2026-12-10T08:00:00.250000Z",
                                endedAt: "2026-12-10T08:30:00Z",
                                sets: [
                                    setJSON(
                                        id: autoSetID, exerciseID: "dumbbell_curl",
                                        finalRepCount: 12, estimatedRepCount: 11,
                                        recordSource: .automatic, weightGrams: 10000)
                                ]),
                            workoutJSON(
                                id: overlapID, revision: 1,
                                startedAt: "2026-12-09T08:00:00Z", endedAt: nil,
                                sets: [
                                    setJSON(
                                        id: overlapSetID, exerciseID: "push_up", finalRepCount: 15,
                                        estimatedRepCount: nil, recordSource: .manual,
                                        weightGrams: 0)
                                ]),
                        ], nextCursor: "page-2")
                )
            }
            return (
                200,
                pageData(
                    items: [
                        // 跨页重复项，第二页 revision 更高，应保留更高版本
                        workoutJSON(
                            id: overlapID, revision: 2,
                            startedAt: "2026-12-09T08:00:00Z", endedAt: "2026-12-09T08:25:00Z",
                            sets: [
                                setJSON(
                                    id: overlapSetID, exerciseID: "push_up", finalRepCount: 20,
                                    estimatedRepCount: nil, recordSource: .manual, weightGrams: 0)
                            ]),
                        workoutJSON(
                            id: phoneID, revision: 1,
                            startedAt: "2026-12-08T08:00:00Z", endedAt: nil,
                            sets: [
                                setJSON(
                                    id: phoneSetID, exerciseID: "bench_press", finalRepCount: 8,
                                    estimatedRepCount: nil, recordSource: .manual,
                                    weightGrams: 60000)
                            ]),
                    ], nextCursor: nil)
            )
        }

        await pull.run(userID: userA)

        XCTAssertEqual(StubURLProtocol.requests.count, 2)
        XCTAssertEqual(
            StubURLProtocol.requests[0].value(forHTTPHeaderField: "Authorization"),
            "Bearer token-a")
        let firstQuery =
            URLComponents(
                url: StubURLProtocol.requests[0].url!, resolvingAgainstBaseURL: false)?.queryItems
            ?? []
        XCTAssertEqual(firstQuery.first { $0.name == "limit" }?.value, "2")
        XCTAssertNil(firstQuery.first { $0.name == "cursor" })
        let secondQuery =
            URLComponents(
                url: StubURLProtocol.requests[1].url!, resolvingAgainstBaseURL: false)?.queryItems
            ?? []
        XCTAssertEqual(secondQuery.first { $0.name == "cursor" }?.value, "page-2")

        let workouts = try storedWorkouts(of: userA)
        XCTAssertEqual(Set(workouts.map(\.workoutID)), [watchID, overlapID, phoneID])
        XCTAssertTrue(workouts.allSatisfy(\.isSynced))
        XCTAssertTrue(try storedTasks().isEmpty)

        let watchWorkout = try XCTUnwrap(workouts.first { $0.workoutID == watchID })
        XCTAssertEqual(watchWorkout.origin, .watch)
        XCTAssertEqual(watchWorkout.startedAt, date("2026-12-10T08:00:00.250000Z"))
        XCTAssertEqual(watchWorkout.endedAt, date("2026-12-10T08:30:00Z"))
        XCTAssertTrue(watchWorkout.endHandoffReceived)
        XCTAssertEqual(watchWorkout.orderedSets.map(\.setID), [autoSetID])

        let overlapWorkout = try XCTUnwrap(workouts.first { $0.workoutID == overlapID })
        XCTAssertEqual(overlapWorkout.revision, 2)
        XCTAssertEqual(overlapWorkout.confirmedRevision, 2)
        XCTAssertEqual(overlapWorkout.orderedSets.first?.finalRepCount, 20)
        XCTAssertEqual(overlapWorkout.endedAt, date("2026-12-09T08:25:00Z"))

        let phoneWorkout = try XCTUnwrap(workouts.first { $0.workoutID == phoneID })
        XCTAssertEqual(phoneWorkout.origin, .phone)
        XCTAssertNil(phoneWorkout.endedAt)
        XCTAssertFalse(phoneWorkout.endHandoffReceived)

        // 只为 automatic 组补建 SetIDRecord，防止手表重发同 set_id 冲突
        XCTAssertEqual(try storedSetIDRecords().map(\.setID), [autoSetID])
    }

    func testHigherCloudRevisionUpdatesSetsWhilePreservingLocalWatchMetadata() async throws {
        let workoutID = UUID()
        let keepSetID = UUID()
        let changedExerciseSetID = UUID()
        let removedSetID = UUID()
        let addedAutoSetID = UUID()
        let metricsData = Data("[{\"repIndex\":1}]".utf8)
        let hrSeries = Data("[120,130]".utf8)

        let setA = WorkoutSet(
            setID: keepSetID, position: 1, exerciseID: "dumbbell_curl", finalRepCount: 10,
            estimatedRepCount: 10, recordSource: .automatic, weightGrams: 8000)
        setA.watchSetIndex = 1
        setA.repMetricsData = metricsData

        let setB = WorkoutSet(
            setID: changedExerciseSetID, position: 2, exerciseID: "push_up", finalRepCount: 15,
            estimatedRepCount: 14, recordSource: .automatic, weightGrams: nil)
        setB.repMetricsData = metricsData

        let setC = WorkoutSet(
            setID: removedSetID, position: 3, exerciseID: "pull_up", finalRepCount: 8,
            recordSource: .manual, weightGrams: nil)

        let local = try seedSyncedWorkout(
            id: workoutID, userID: userA, revision: 1, origin: .watch, sets: [setA, setB, setC])
        local.averageHeartRate = 132
        local.maximumHeartRate = 165
        local.activeEnergyKcal = 240
        local.heartRateSeries = hrSeries
        local.endedAt = nil
        local.endHandoffReceived = false
        try context.save()

        StubURLProtocol.handler = { _ in
            (
                200,
                pageData(items: [
                    workoutJSON(
                        id: workoutID, revision: 2,
                        startedAt: "2026-12-09T08:00:00Z", endedAt: "2026-12-09T08:40:00Z",
                        sets: [
                            setJSON(
                                id: keepSetID, exerciseID: "dumbbell_curl", finalRepCount: 12,
                                estimatedRepCount: 10, recordSource: .automatic,
                                weightGrams: 10000),
                            setJSON(
                                id: changedExerciseSetID, exerciseID: "bench_press",
                                finalRepCount: 8, estimatedRepCount: 14, recordSource: .automatic,
                                weightGrams: 60000),
                            setJSON(
                                id: addedAutoSetID, exerciseID: "barbell_squat", finalRepCount: 5,
                                estimatedRepCount: 5, recordSource: .automatic, weightGrams: 80000),
                        ])
                ])
            )
        }

        await pull.run(userID: userA)

        let updated = try XCTUnwrap(storedWorkouts(of: userA).first)
        XCTAssertEqual(updated.revision, 2)
        XCTAssertEqual(updated.confirmedRevision, 2)
        XCTAssertTrue(updated.isSynced)
        XCTAssertEqual(updated.origin, .watch)
        XCTAssertEqual(updated.averageHeartRate, 132)
        XCTAssertEqual(updated.maximumHeartRate, 165)
        XCTAssertEqual(updated.activeEnergyKcal, 240)
        XCTAssertEqual(updated.heartRateSeries, hrSeries)
        XCTAssertEqual(updated.endedAt, date("2026-12-09T08:40:00Z"))
        XCTAssertTrue(updated.endHandoffReceived)

        let sets = updated.orderedSets
        XCTAssertEqual(sets.map(\.setID), [keepSetID, changedExerciseSetID, addedAutoSetID])
        XCTAssertEqual(sets.map(\.position), [1, 2, 3])
        XCTAssertEqual(sets[0].finalRepCount, 12)
        XCTAssertEqual(sets[0].weightGrams, 10000)
        XCTAssertEqual(sets[0].watchSetIndex, 1)
        XCTAssertEqual(sets[0].repMetricsData, metricsData)
        // 动作改了之后，旧动作的逐次曲线失效必须清空
        XCTAssertEqual(sets[1].exerciseID, "bench_press")
        XCTAssertNil(sets[1].repMetricsData)
        XCTAssertEqual(sets[2].exerciseID, "barbell_squat")
        XCTAssertEqual(try storedSetIDRecords().map(\.setID), [addedAutoSetID])
        XCTAssertTrue(try storedTasks().isEmpty)
    }

    func testLocalOfflineWorkoutAndDeletedTombstoneSurvivePull() async throws {
        let store = WorkoutStore(context: context, userID: userA)
        let offline = try store.create(
            startedAt: date("2026-12-10T10:00:00Z"), timeZone: "Asia/Shanghai", origin: .phone,
            sets: [
                WorkoutSet(
                    position: 1, exerciseID: "push_up", finalRepCount: 15, recordSource: .manual)
            ])
        let toDelete = try seedSyncedWorkout(userID: userA, revision: 1)
        let deletedID = toDelete.workoutID
        try store.delete(toDelete)

        let cloudOnlyID = UUID()
        StubURLProtocol.handler = { _ in
            (
                200,
                pageData(items: [
                    workoutJSON(id: deletedID, revision: 1, sets: [setJSON()]),
                    workoutJSON(id: cloudOnlyID, revision: 1, sets: [setJSON()]),
                ])
            )
        }

        await pull.run(userID: userA)

        let ids = Set(try storedWorkouts(of: userA).map(\.workoutID))
        XCTAssertEqual(ids, [offline.workoutID, cloudOnlyID])
        XCTAssertFalse(ids.contains(deletedID))
    }

    func testRemoteDeletionRemovesPreviouslySyncedWorkoutButKeepsConcurrentlyUploadedOne()
        async throws
    {
        let gone = try seedSyncedWorkout(userID: userA, revision: 1)
        let goneID = gone.workoutID
        let concurrentID = UUID()

        StubURLProtocol.handler = { _ in
            DispatchQueue.main.sync {
                MainActor.assumeIsolated {
                    _ = try! self.seedSyncedWorkout(id: concurrentID, userID: self.userA)
                }
            }
            return (200, pageData(items: []))
        }

        await pull.run(userID: userA)

        let remaining = try storedWorkouts(of: userA)
        XCTAssertEqual(remaining.map(\.workoutID), [concurrentID])
        XCTAssertFalse(remaining.contains { $0.workoutID == goneID })
        XCTAssertTrue(try storedTasks().isEmpty)
    }

    func testPartialPageFailureAndInvalidOrDuplicateCursorDoNotMutateLocalStore() async throws {
        let synced = try seedSyncedWorkout(userID: userA, revision: 1)
        let syncedID = synced.workoutID
        let pageOneCloudID = UUID()

        // 1. 第二页返回 503：第一页内容不能半截入库，本地已同步记录也不能被误删
        StubURLProtocol.handler = { request in
            let hasCursor =
                URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems?
                .contains { $0.name == "cursor" } == true
            if !hasCursor {
                return (
                    200,
                    pageData(
                        items: [workoutJSON(id: pageOneCloudID, sets: [setJSON()])],
                        nextCursor: "page-2")
                )
            }
            return (503, Data())
        }
        await pull.run(userID: userA)
        XCTAssertEqual(try storedWorkouts(of: userA).map(\.workoutID), [syncedID])

        // 2. 空字符串游标：中止，不改本地
        StubURLProtocol.handler = { _ in
            (
                200,
                pageData(
                    items: [workoutJSON(id: pageOneCloudID, sets: [setJSON()])], nextCursor: "")
            )
        }
        await pull.run(userID: userA)
        XCTAssertEqual(try storedWorkouts(of: userA).map(\.workoutID), [syncedID])

        // 3. 重复游标：防止死循环并中止，不改本地
        StubURLProtocol.requests = []
        StubURLProtocol.handler = { _ in
            (
                200,
                pageData(
                    items: [workoutJSON(id: pageOneCloudID, sets: [setJSON()])],
                    nextCursor: "loop-cursor")
            )
        }
        await pull.run(userID: userA)
        XCTAssertEqual(StubURLProtocol.requests.count, 2)
        XCTAssertEqual(try storedWorkouts(of: userA).map(\.workoutID), [syncedID])
    }

    func testUnauthorizedExpiresTokenAndStopsPagination() async throws {
        let existing = try seedSyncedWorkout(userID: userA, revision: 1)
        StubURLProtocol.handler = { _ in
            (
                401,
                Data(#"{"error":{"code":"AUTH_REQUIRED","message":"expired","fields":[]}}"#.utf8)
            )
        }

        await pull.run(userID: userA)

        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        XCTAssertNil(accounts.token(for: userA))
        XCTAssertTrue(accounts.isSessionExpired)
        XCTAssertEqual(try storedWorkouts(of: userA).map(\.workoutID), [existing.workoutID])
    }

    func testAccountIsolationAndMidFlightLogoutDiscardOldPages() async throws {
        let otherWorkout = try seedSyncedWorkout(userID: userB, revision: 1)
        StubURLProtocol.handler = { _ in (200, pageData(items: [])) }
        await pull.run(userID: userA)
        XCTAssertEqual(try storedWorkouts(of: userB).map(\.workoutID), [otherWorkout.workoutID])

        // 拉取在途时退出登录，已拉回的旧账号数据不能写进本地
        let staleCloudID = UUID()
        let localLogoutDone = DispatchSemaphore(value: 0)
        StubURLProtocol.handler = { request in
            if request.url?.lastPathComponent == "logout" {
                return (204, Data())
            }
            Task { @MainActor in
                // logout() 在首个 await 前会同步清空本地 current 与 token
                self.pendingLogout = Task { await self.accounts.logout() }
                while self.accounts.current != nil {
                    await Task.yield()
                }
                localLogoutDone.signal()
            }
            localLogoutDone.wait()
            return (200, pageData(items: [workoutJSON(id: staleCloudID, sets: [setJSON()])]))
        }
        await pull.run(userID: userA)
        await pendingLogout?.value
        pendingLogout = nil
        XCTAssertTrue(try storedWorkouts(of: userA).isEmpty)
        XCTAssertEqual(try storedWorkouts(of: userB).map(\.workoutID), [otherWorkout.workoutID])
    }

    func testPushThenPullUploadsLocalBeforeFetchingCloud() async throws {
        let local = try WorkoutStore(context: context, userID: userA).create(
            startedAt: date("2026-12-10T11:00:00Z"), timeZone: "Asia/Shanghai", origin: .phone,
            sets: [
                WorkoutSet(
                    position: 1, exerciseID: "dumbbell_curl", finalRepCount: 12,
                    recordSource: .manual, weightGrams: 12000)
            ])
        let otherDeviceID = UUID()
        var uploadedItems: [[String: Any]] = []

        StubURLProtocol.handler = { request in
            if request.httpMethod == "PUT" {
                var body =
                    try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                body["workout_id"] = request.url!.lastPathComponent
                uploadedItems.append(body)
                let receipt: [String: Any] = [
                    "workout_id": request.url!.lastPathComponent,
                    "accepted_revision": body["revision"] as! Int,
                    "deleted": false,
                ]
                return (200, try! JSONSerialization.data(withJSONObject: receipt))
            }
            let cloudItems =
                uploadedItems + [workoutJSON(id: otherDeviceID, revision: 1, sets: [setJSON()])]
            return (200, pageData(items: cloudItems))
        }

        await queue.run(userID: userA)
        await pull.run(userID: userA)

        XCTAssertEqual(StubURLProtocol.requests.map(\.httpMethod), ["PUT", "GET"])
        let all = try storedWorkouts(of: userA)
        XCTAssertEqual(Set(all.map(\.workoutID)), [local.workoutID, otherDeviceID])
        XCTAssertTrue(all.allSatisfy(\.isSynced))
        XCTAssertTrue(try storedTasks().isEmpty)
    }
}
