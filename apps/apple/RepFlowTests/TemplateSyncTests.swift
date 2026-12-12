import SwiftData
import XCTest

@testable import RepFlow

private func date(_ text: String) -> Date { TemplateTime.parse(text)! }

private func cloud(
    _ id: UUID, name: String = "推日", at updated: String,
    targets: [CloudTemplate.Target] = [
        .init(exerciseID: "bench_press", sets: 4, reps: 8, weightGrams: 60000)
    ]
) -> CloudTemplate {
    CloudTemplate(templateID: id, name: name, targets: targets, updatedAt: date(updated))
}

final class TemplateTimeTests: XCTestCase {
    func testParseAcceptsZeroToSixFractionDigits() throws {
        let base = try XCTUnwrap(TemplateTime.parse("2026-12-10T08:30:00Z"))
        XCTAssertEqual(base.timeIntervalSince1970, 1_796_891_400)
        let millis = try XCTUnwrap(TemplateTime.parse("2026-12-10T08:30:00.123Z"))
        XCTAssertEqual(millis.timeIntervalSince(base), 0.123, accuracy: 1e-6)
        let micros = try XCTUnwrap(TemplateTime.parse("2026-12-10T08:30:00.123456Z"))
        XCTAssertEqual(micros.timeIntervalSince(base), 0.123456, accuracy: 1e-6)
        // Python isoformat 补零的写法，和 .123Z 必须是同一时刻
        XCTAssertEqual(
            TemplateTime.parse("2026-12-10T08:30:00.123000Z"),
            TemplateTime.parse("2026-12-10T08:30:00.123Z"))
        XCTAssertNil(TemplateTime.parse("2026-12-10T08:30:00+08:00"))
        XCTAssertNil(TemplateTime.parse("2026-12-10T08:30:00.1234567Z"))
    }

    func testFormatIsUTCMillisecondsAndRoundTripsEqual() throws {
        let now = TemplateTime.now()
        let text = TemplateTime.format(now)
        XCTAssertNotNil(text.wholeMatch(of: /\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{3}Z/))
        XCTAssertEqual(TemplateTime.parse(text), now)
        XCTAssertEqual(
            TemplateTime.format(date("2026-12-10T08:30:00Z")), "2026-12-10T08:30:00.000Z")
        // 1.234 乘 1000 在浮点里是 1233.99…，不能因此少一毫秒
        XCTAssertEqual(
            TemplateTime.format(Date(timeIntervalSince1970: 1_796_891_401.234)),
            "2026-12-10T08:30:01.234Z")
        let sub = date("2026-12-10T08:30:00.123987Z")
        XCTAssertEqual(TemplateTime.truncated(sub), date("2026-12-10T08:30:00.123Z"))
    }

    func testCodableUsesContractFieldNames() throws {
        let template = cloud(
            UUID(), at: "2026-12-10T08:30:00.123Z",
            targets: [.init(exerciseID: "pull_up", sets: 3, reps: 10, weightGrams: nil)])
        let body = try JSONEncoder().encode(template.targets)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [[String: Any]])
        XCTAssertTrue(object[0]["weight_grams"] is NSNull)
        XCTAssertEqual(object[0]["exercise_id"] as? String, "pull_up")

        let json = Data(
            """
            {"template_id":"22222222-2222-4222-8222-222222222222","name":"推日",
             "updated_at":"2026-12-10T08:30:00.123000Z",
             "targets":[{"exercise_id":"bench_press","sets":4,"reps":8,"weight_grams":null}]}
            """.utf8)
        let decoded = try JSONDecoder().decode(CloudTemplate.self, from: json)
        XCTAssertEqual(decoded.updatedAt, date("2026-12-10T08:30:00.123Z"))
        XCTAssertNil(decoded.targets[0].weightGrams)
    }
}

final class TemplateMergeTests: XCTestCase {
    private let id = UUID()
    private let early = date("2026-12-10T08:00:00.000Z")
    private let late = date("2026-12-10T09:00:00.000Z")

    func testNeedsUpload() {
        XCTAssertTrue(TemplateMerge.needsUpload(updatedAt: early, syncedAt: nil, deletedAt: nil))
        XCTAssertTrue(TemplateMerge.needsUpload(updatedAt: late, syncedAt: early, deletedAt: nil))
        XCTAssertTrue(TemplateMerge.needsUpload(updatedAt: early, syncedAt: early, deletedAt: late))
        XCTAssertFalse(TemplateMerge.needsUpload(updatedAt: early, syncedAt: early, deletedAt: nil))
        XCTAssertFalse(TemplateMerge.needsUpload(updatedAt: early, syncedAt: late, deletedAt: nil))
    }

    func testPullInsertsCloudOnlyTemplate() {
        let remote = cloud(id, at: "2026-12-10T08:00:00.000Z")
        XCTAssertEqual(TemplateMerge.pullActions(local: [], cloud: [remote]), [.insert(remote)])
    }

    func testPullOverwritesWhenCloudIsNewerAndNotPending() {
        let mine = TemplateSnapshot(templateID: id, updatedAt: early, syncedAt: early)
        let remote = cloud(id, at: "2026-12-10T09:00:00.000Z")
        XCTAssertEqual(
            TemplateMerge.pullActions(local: [mine], cloud: [remote]), [.overwrite(remote)])
    }

    func testPullKeepsLocalWhenEqualOrOlderCloud() {
        let mine = TemplateSnapshot(templateID: id, updatedAt: late, syncedAt: late)
        let older = cloud(id, at: "2026-12-10T08:00:00.000Z")
        let same = cloud(id, at: "2026-12-10T09:00:00.000Z")
        XCTAssertEqual(TemplateMerge.pullActions(local: [mine], cloud: [older]), [])
        XCTAssertEqual(TemplateMerge.pullActions(local: [mine], cloud: [same]), [])
    }

    func testPullPendingLocalNewestWins() {
        let pending = TemplateSnapshot(templateID: id, updatedAt: late, syncedAt: early)
        let older = cloud(id, at: "2026-12-10T08:30:00.000Z")
        XCTAssertEqual(TemplateMerge.pullActions(local: [pending], cloud: [older]), [])
        let newer = cloud(id, at: "2026-12-10T09:30:00.000Z")
        XCTAssertEqual(
            TemplateMerge.pullActions(local: [pending], cloud: [newer]), [.overwrite(newer)])
    }

    func testPullDoesNotResurrectLocalPendingDeletion() {
        let deleting = TemplateSnapshot(
            templateID: id, updatedAt: early, syncedAt: early, deletedAt: late)
        let remote = cloud(id, at: "2026-12-10T10:00:00.000Z")
        XCTAssertEqual(TemplateMerge.pullActions(local: [deleting], cloud: [remote]), [])
    }

    func testPullRemovesSyncedTemplateMissingFromCloud() {
        let mine = TemplateSnapshot(templateID: id, updatedAt: early, syncedAt: early)
        XCTAssertEqual(TemplateMerge.pullActions(local: [mine], cloud: []), [.remove(id)])
    }

    func testPullNeverRemovesUnsyncedOrPendingTemplates() {
        let neverSynced = TemplateSnapshot(templateID: id, updatedAt: early, syncedAt: nil)
        let edited = TemplateSnapshot(templateID: UUID(), updatedAt: late, syncedAt: early)
        XCTAssertEqual(TemplateMerge.pullActions(local: [neverSynced, edited], cloud: []), [])
    }

    func testResolvePut() {
        let adopted = cloud(id, at: "2026-12-10T08:00:00.000Z")
        XCTAssertEqual(
            TemplateMerge.resolvePut(localUpdatedAt: early, returned: adopted),
            .markSynced(id, at: early))
        let newer = cloud(id, at: "2026-12-10T09:00:00.000Z")
        XCTAssertEqual(
            TemplateMerge.resolvePut(localUpdatedAt: early, returned: newer), .overwrite(newer))
        // 在途时本地又改了：不能被返回的旧内容盖掉，仍然待上传
        XCTAssertEqual(
            TemplateMerge.resolvePut(localUpdatedAt: late, returned: adopted),
            .markSynced(id, at: early))
    }

    func testClassify() {
        let urlError = APIError.unreachable(.notConnectedToInternet)
        XCTAssertEqual(TemplateMerge.classify(urlError), .stopRound)
        XCTAssertEqual(TemplateMerge.classify(APIError.badResponse(status: 503)), .stopRound)
        XCTAssertEqual(
            TemplateMerge.classify(
                APIError.server(status: 401, code: "AUTH_REQUIRED", message: "")),
            .authExpired)
        XCTAssertEqual(
            TemplateMerge.classify(
                APIError.server(status: 409, code: "TEMPLATE_DELETED", message: "")),
            .deletedRemotely)
        XCTAssertEqual(
            TemplateMerge.classify(
                APIError.server(status: 422, code: "VALIDATION_ERROR", message: "")), .invalid)
        XCTAssertEqual(
            TemplateMerge.classify(
                APIError.server(status: 400, code: "INVALID_REQUEST", message: "")),
            .skip)
    }
}

private final class AcceptedPuts {
    var items: [String] = []
}

@MainActor
final class TemplateSyncTests: XCTestCase {
    private let user = UUID()
    private let keychain = InMemoryTokenStore()
    private var accounts: AccountStore!
    private var container: ModelContainer!
    private var context: ModelContext!
    private var sync: TemplateSync!

    override func setUp() async throws {
        let defaults = UserDefaults(suiteName: "TemplateSyncTests")!
        defaults.removePersistentDomain(forName: "TemplateSyncTests")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = APIClient(
            baseURL: URL(string: "https://api.example.invalid:8080")!,
            session: URLSession(configuration: configuration))
        container = try WorkoutStore.makeContainer(inMemory: true)
        context = ModelContext(container)
        accounts = AccountStore(api: api, context: context, keychain: keychain, defaults: defaults)
        sync = TemplateSync(context: context, api: api, accounts: accounts)
        let body = Data(
            """
            {"user_id":"\(user.uuidString.lowercased())","username":"alice",
             "access_token":"token-a","token_type":"Bearer","expires_at":"2027-11-06T10:00:00Z"}
            """.utf8)
        StubURLProtocol.handler = { _ in (200, body) }
        try await accounts.login(username: "alice", password: "correct horse battery")
        StubURLProtocol.requests = []
    }

    override func tearDown() async throws {
        StubURLProtocol.handler = nil
        StubURLProtocol.requests = []
    }

    @discardableResult
    private func makeTemplate(
        name: String = "推日", updatedAt: Date, syncedAt: Date? = nil, deletedAt: Date? = nil
    ) throws -> TrainingTemplate {
        let template = TrainingTemplate(userID: user, name: name, updatedAt: updatedAt)
        context.insert(template)
        template.replaceTargets(
            with: [TemplateTarget(exerciseID: "bench_press", sets: 4, reps: 8, weightGrams: nil)],
            in: context)
        template.syncedAt = syncedAt
        template.deletedAt = deletedAt
        try context.save()
        return template
    }

    private func all() throws -> [TrainingTemplate] {
        try ModelContext(container).fetch(FetchDescriptor<TrainingTemplate>())
    }

    private func methods() -> [String] {
        StubURLProtocol.requests.map { "\($0.httpMethod ?? "") \($0.url!.lastPathComponent)" }
    }

    /// 后端按「最后写入为准」的简化版：PUT 原样采用提交内容，GET 返回给定列表
    private func serve(list: [String] = [], putStatus: Int = 201) {
        // 收下的 PUT 要出现在之后的列表里，和真后端一样
        let accepted = AcceptedPuts()
        StubURLProtocol.handler = { request in
            switch request.httpMethod {
            case "PUT":
                guard putStatus < 300 else { return (putStatus, Data(self.errorBody(putStatus))) }
                var object =
                    try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: Any]
                object["template_id"] = request.url!.lastPathComponent
                let data = try! JSONSerialization.data(withJSONObject: object)
                accepted.items.append(String(decoding: data, as: UTF8.self))
                return (putStatus, data)
            case "DELETE":
                return (204, Data())
            default:
                return (
                    200,
                    Data(#"{"items":[\#((list + accepted.items).joined(separator: ","))]}"#.utf8)
                )
            }
        }
    }

    private func errorBody(_ status: Int) -> Data {
        let code =
            status == 409
            ? "TEMPLATE_DELETED" : status == 422 ? "VALIDATION_ERROR" : "AUTH_REQUIRED"
        return Data(#"{"error":{"code":"\#(code)","message":"msg","fields":[]}}"#.utf8)
    }

    func testFirstSyncUploadsLegacyTemplateThenPullsCloudOnes() async throws {
        let legacy = try makeTemplate(updatedAt: TrainingTemplate.legacyTimestamp)
        let legacyID = legacy.templateID
        let mcpID = UUID()
        serve(list: [
            """
            {"template_id":"\(mcpID.uuidString.lowercased())","name":"MCP 腿日",
             "updated_at":"2026-12-10T08:30:00.123000Z",
             "targets":[{"exercise_id":"barbell_squat","sets":5,"reps":5,"weight_grams":80000},
                        {"exercise_id":"dips","sets":3,"reps":10,"weight_grams":null}]}
            """
        ])
        await sync.run(userID: user)

        XCTAssertEqual(methods(), ["PUT \(legacyID.uuidString.lowercased())", "GET templates"])
        let put = try XCTUnwrap(StubURLProtocol.requests.first)
        let sent = try XCTUnwrap(
            JSONSerialization.jsonObject(with: put.httpBody!) as? [String: Any])
        XCTAssertEqual(Set(sent.keys), ["name", "targets", "updated_at"])
        XCTAssertNotEqual(sent["updated_at"] as? String, "1970-01-01T00:00:00.000Z")
        XCTAssertEqual(put.value(forHTTPHeaderField: "Authorization"), "Bearer token-a")

        let stored = try all()
        XCTAssertEqual(Set(stored.map(\.templateID)), [legacyID, mcpID])
        let uploaded = try XCTUnwrap(stored.first { $0.templateID == legacyID })
        XCTAssertEqual(uploaded.syncedAt, uploaded.updatedAt)
        XCTAssertGreaterThan(uploaded.updatedAt, TrainingTemplate.legacyTimestamp)
        let pulled = try XCTUnwrap(stored.first { $0.templateID == mcpID })
        XCTAssertEqual(pulled.name, "MCP 腿日")
        XCTAssertEqual(pulled.syncedAt, date("2026-12-10T08:30:00.123Z"))
        XCTAssertEqual(pulled.orderedTargets.map(\.exerciseID), ["barbell_squat", "dips"])
        XCTAssertEqual(pulled.orderedTargets.map(\.weightGrams), [80000, nil])
        XCTAssertFalse(pulled.needsUpload)
    }

    func testSyncedTemplateMissingFromCloudIsRemovedButUnsyncedIsKept() async throws {
        let synced = date("2026-12-01T08:00:00.000Z")
        let gone = try makeTemplate(name: "别处删了", updatedAt: synced, syncedAt: synced)
        let goneID = gone.templateID
        // 云端拒收的新模板从没同步过，即使云端列表里没有它也不能被删
        serve(putStatus: 422)
        let fresh = try makeTemplate(name: "新建", updatedAt: TemplateTime.now())
        await sync.run(userID: user)
        let ids = try all().map(\.templateID)
        XCTAssertFalse(ids.contains(goneID))
        XCTAssertTrue(ids.contains(fresh.templateID))
    }

    func testPendingDeletionSendsDeleteWithTimestampThenRemoves() async throws {
        let synced = date("2026-12-01T08:00:00.000Z")
        let deletedAt = date("2026-12-10T08:00:00.500Z")
        let template = try makeTemplate(updatedAt: synced, syncedAt: synced, deletedAt: deletedAt)
        let id = template.templateID.uuidString.lowercased()
        serve()
        await sync.run(userID: user)
        XCTAssertEqual(methods(), ["DELETE \(id)", "GET templates"])
        let query = URLComponents(
            url: StubURLProtocol.requests[0].url!, resolvingAgainstBaseURL: false)!.queryItems!
        XCTAssertEqual(query.first?.name, "deleted_at")
        XCTAssertEqual(query.first?.value, "2026-12-10T08:00:00.500Z")
        XCTAssertTrue(try all().isEmpty)
    }

    func testDelete404StillRemovesLocally() async throws {
        let synced = date("2026-12-01T08:00:00.000Z")
        try makeTemplate(updatedAt: synced, syncedAt: synced, deletedAt: .now)
        StubURLProtocol.handler = { request in
            request.httpMethod == "DELETE"
                ? (404, Data(#"{"error":{"code":"NOT_FOUND","message":"m","fields":[]}}"#.utf8))
                : (200, Data(#"{"items":[]}"#.utf8))
        }
        await sync.run(userID: user)
        XCTAssertTrue(try all().isEmpty)
    }

    func testPutReturningNewerCloudVersionOverwritesLocal() async throws {
        let template = try makeTemplate(updatedAt: date("2026-12-10T08:00:00.000Z"))
        let id = template.templateID.uuidString.lowercased()
        let newer = """
            {"template_id":"\(id)","name":"云端新名字","updated_at":"2026-12-10T09:00:00Z",
             "targets":[{"exercise_id":"dips","sets":2,"reps":9,"weight_grams":null}]}
            """
        StubURLProtocol.handler = { request in
            request.httpMethod == "PUT"
                ? (200, Data(newer.utf8)) : (200, Data(#"{"items":[\#(newer)]}"#.utf8))
        }
        await sync.run(userID: user)
        let stored = try XCTUnwrap(all().first)
        XCTAssertEqual(stored.name, "云端新名字")
        XCTAssertEqual(stored.orderedTargets.map(\.exerciseID), ["dips"])
        XCTAssertEqual(stored.updatedAt, date("2026-12-10T09:00:00Z"))
        XCTAssertEqual(stored.syncedAt, stored.updatedAt)
        XCTAssertEqual(try all().count, 1)
    }

    func testNetworkErrorStopsRoundAndKeepsTemplatePending() async throws {
        let template = try makeTemplate(updatedAt: date("2026-12-10T08:00:00.000Z"))
        StubURLProtocol.handler = { _ in (-1, Data()) }
        await sync.run(userID: user)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        let stored = try XCTUnwrap(all().first)
        XCTAssertEqual(stored.templateID, template.templateID)
        XCTAssertNil(stored.syncedAt)
        XCTAssertTrue(stored.needsUpload)
    }

    func testConflictTemplateDeletedRemovesLocal() async throws {
        try makeTemplate(updatedAt: date("2026-12-10T08:00:00.000Z"))
        serve(putStatus: 409)
        await sync.run(userID: user)
        XCTAssertTrue(try all().isEmpty)
    }

    func testValidationErrorKeepsTemplateAndContinuesRound() async throws {
        let template = try makeTemplate(updatedAt: date("2026-12-10T08:00:00.000Z"))
        serve(putStatus: 422)
        await sync.run(userID: user)
        XCTAssertEqual(methods().last, "GET templates")
        let stored = try XCTUnwrap(all().first)
        XCTAssertEqual(stored.templateID, template.templateID)
        XCTAssertNil(stored.syncedAt)
    }

    func testUnauthorizedExpiresTokenAndStops() async throws {
        try makeTemplate(updatedAt: date("2026-12-10T08:00:00.000Z"))
        serve(putStatus: 401)
        await sync.run(userID: user)
        XCTAssertEqual(StubURLProtocol.requests.count, 1)
        XCTAssertNil(accounts.token(for: user))
        XCTAssertEqual(try all().count, 1)
    }

    func testOnlyCurrentAccountTemplatesAreSent() async throws {
        let other = TrainingTemplate(userID: UUID(), name: "别人的")
        context.insert(other)
        try context.save()
        serve()
        await sync.run(userID: user)
        XCTAssertEqual(methods(), ["GET templates"])
        XCTAssertEqual(try all().count, 1)
    }

    func testOwnedHidesPendingDeletionAndPulledTemplateIsUsable() throws {
        let hidden = try makeTemplate(updatedAt: .now, syncedAt: .now, deletedAt: .now)
        let shown = try makeTemplate(name: "可见", updatedAt: .now)
        let reader = ModelContext(container)
        let mine = try reader.fetch(FetchDescriptor(predicate: TrainingTemplate.owned(by: user)))
        XCTAssertEqual(mine.map(\.templateID), [shown.templateID])
        XCTAssertNotEqual(mine.first?.templateID, hidden.templateID)
        XCTAssertEqual(mine.first?.orderedTargets.count, 1)
    }
}
