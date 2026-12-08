import SwiftData
import XCTest

@testable import RepFlow

/// 拦下 URLSession 的请求，按测试给的处理函数回响应，不连真实后端
final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) -> (Int, Data))?
    nonisolated(unsafe) static var requests: [URLRequest] = []

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        // URLSession 把 httpBody 转成了流，这里读回来方便断言
        var request = request
        if let stream = request.httpBodyStream {
            stream.open()
            var body = Data()
            var buffer = [UInt8](repeating: 0, count: 1024)
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                body.append(buffer, count: count)
            }
            stream.close()
            request.httpBody = body
        }
        Self.requests.append(request)
        let (status, data) = Self.handler?(request) ?? (500, Data())
        // 状态码给负数表示连不上服务器
        guard status >= 0 else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let response = HTTPURLResponse(
            url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

/// 内存里的 token 存储。用类，测试和 AccountStore 拿到的是同一份
final class InMemoryTokenStore: TokenStore {
    private var tokens: [UUID: String] = [:]

    func save(_ token: String, for userID: UUID) throws { tokens[userID] = token }
    func token(for userID: UUID) -> String? { tokens[userID] }
    func delete(for userID: UUID) { tokens[userID] = nil }
}

@MainActor
final class AccountStoreTests: XCTestCase {
    private let userA = UUID()
    private let userB = UUID()
    private let keychain = InMemoryTokenStore()
    private var defaults: UserDefaults!
    private var container: ModelContainer!
    private var store: AccountStore!

    override func setUp() async throws {
        defaults = UserDefaults(suiteName: "AccountStoreTests")
        defaults.removePersistentDomain(forName: "AccountStoreTests")
        StubURLProtocol.requests = []
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        let api = APIClient(
            baseURL: URL(string: "https://api.example.invalid:8080")!,
            session: URLSession(configuration: configuration))
        container = try WorkoutStore.makeContainer(inMemory: true)
        store = AccountStore(
            api: api, context: container.mainContext, keychain: keychain, defaults: defaults)
    }

    override func tearDown() async throws {
        StubURLProtocol.handler = nil
    }

    private static func authBody(_ userID: UUID, _ username: String, token: String) -> Data {
        Data(
            """
            {"user_id":"\(userID.uuidString.lowercased())","username":"\(username)",
             "access_token":"\(token)","token_type":"Bearer","expires_at":"2027-11-06T10:00:00Z"}
            """.utf8)
    }

    /// 按用户名决定登录成谁，退出一律 204
    private func stubServer() {
        StubURLProtocol.handler = { [userA, userB] request in
            if request.url!.path().hasSuffix("/auth/logout") { return (204, Data()) }
            let body =
                try! JSONSerialization.jsonObject(with: request.httpBody!) as! [String: String]
            return body["username"] == "alice"
                ? (200, Self.authBody(userA, "alice", token: "token-a"))
                : (200, Self.authBody(userB, "bob", token: "token-b"))
        }
    }

    func testLoginSavesTokenByUserIDAndNotPassword() async throws {
        stubServer()
        try await store.login(username: "alice", password: "correct horse battery")

        let request = try XCTUnwrap(StubURLProtocol.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(
            request.url?.absoluteString, "https://api.example.invalid:8080/api/v1/auth/login")
        let sent = try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: String]
        XCTAssertEqual(sent, ["username": "alice", "password": "correct horse battery"])

        XCTAssertEqual(store.current?.userID, userA)
        XCTAssertEqual(store.current?.username, "alice")
        XCTAssertEqual(keychain.token(for: userA), "token-a")
        XCTAssertNil(keychain.token(for: userB))
        // 杀掉重开仍是登录态
        let relaunched = AccountStore(
            api: nil, context: container.mainContext, keychain: keychain, defaults: defaults)
        XCTAssertEqual(relaunched.current?.userID, userA)
        // 密码不落盘
        let persisted = "\(defaults.dictionaryRepresentation())"
        XCTAssertFalse(persisted.contains("correct horse battery"))
    }

    func testWrongPasswordShowsMessageAndStaysLoggedOut() async {
        StubURLProtocol.handler = { _ in
            (
                401,
                Data(
                    #"{"error":{"code":"INVALID_CREDENTIALS","message":"server-msg","fields":[]}}"#
                        .utf8)
            )
        }
        do {
            try await store.login(username: "alice", password: "wrong password 12345")
            XCTFail("401 应抛错")
        } catch {
            XCTAssertEqual(error.localizedDescription, "用户名或密码错误")
        }
        XCTAssertNil(store.current)
        XCTAssertNil(keychain.token(for: userA))
    }

    func testRegisterRejectsTakenUsernameAndShortPassword() async {
        XCTAssertEqual(
            AccountStore.inputError(username: "alice", password: "1234567", isRegistering: true),
            "密码需 8–128 个字符")
        XCTAssertNil(
            AccountStore.inputError(username: "alice", password: "密码🙂a密码🙂a", isRegistering: true))
        XCTAssertEqual(
            AccountStore.inputError(
                username: "a b", password: String(repeating: "x", count: 8), isRegistering: true),
            "用户名需 3–32 位，只能用字母、数字和下划线")
        XCTAssertNil(AccountStore.inputError(username: "a", password: "b", isRegistering: false))

        StubURLProtocol.handler = { _ in
            (
                409,
                Data(
                    #"{"error":{"code":"USERNAME_TAKEN","message":"server-msg","fields":[]}}"#
                        .utf8)
            )
        }
        do {
            try await store.register(username: "alice", password: "correct horse battery")
            XCTFail("409 应抛错")
        } catch {
            XCTAssertEqual(error.localizedDescription, "用户名已被使用")
        }
        XCTAssertEqual(StubURLProtocol.requests.first?.url?.path(), "/api/v1/auth/register")
    }

    func testLogoutKeepsRecordsAndSwitchedAccountSeesOnlyItsOwn() async throws {
        stubServer()
        func workouts() throws -> [Workout] {
            let userID = try XCTUnwrap(store.current?.userID)
            return try WorkoutStore(context: ModelContext(container), userID: userID).workouts()
        }

        try await store.login(username: "alice", password: "correct horse battery")
        try WorkoutStore(context: ModelContext(container), userID: userA).create(
            startedAt: Date(), timeZone: "Asia/Shanghai", origin: .phone,
            sets: [
                WorkoutSet(
                    position: 0, exerciseID: "push_up", finalRepCount: 20, recordSource: .manual)
            ])
        XCTAssertEqual(try workouts().count, 1)

        await store.logout()
        let logout = try XCTUnwrap(StubURLProtocol.requests.last)
        XCTAssertEqual(logout.url?.path(), "/api/v1/auth/logout")
        XCTAssertEqual(logout.value(forHTTPHeaderField: "Authorization"), "Bearer token-a")
        XCTAssertNil(store.current)
        XCTAssertNil(keychain.token(for: userA))

        try await store.login(username: "bob", password: "another long passphrase")
        XCTAssertEqual(store.current?.userID, userB)
        XCTAssertTrue(try workouts().isEmpty)

        // D-31：退出不删记录，A 重新登录后记录还在
        await store.logout()
        try await store.login(username: "alice", password: "correct horse battery")
        XCTAssertEqual(try workouts().map(\.userID), [userA])
    }

    func testLogoutKeepsAccountRecordForPrefill() async throws {
        stubServer()
        try await store.login(username: "alice", password: "correct horse battery")
        await store.logout()
        try await store.login(username: "bob", password: "another long passphrase")
        await store.logout()

        // 数据库设计 §5：退出不删账号记录，同一账号多次登录也只有一条
        try await store.login(username: "alice", password: "correct horse battery")
        await store.logout()
        let accounts = try container.mainContext.fetch(FetchDescriptor<Account>())
        XCTAssertEqual(Set(accounts.map(\.username)), ["alice", "bob"])
        XCTAssertEqual(accounts.count, 2)

        // 重开 App：没有 token 不算登录，但登录页能预填上次的用户名
        let relaunched = AccountStore(
            api: nil, context: container.mainContext, keychain: keychain, defaults: defaults)
        XCTAssertNil(relaunched.current)
        XCTAssertEqual(relaunched.lastAccount()?.username, "alice")
    }

    func testLogoutCompletesLocallyWhenRevokeFails() async throws {
        stubServer()
        try await store.login(username: "alice", password: "correct horse battery")
        StubURLProtocol.handler = { _ in (503, Data()) }

        await store.logout()
        XCTAssertNil(store.current)
        XCTAssertNil(keychain.token(for: userA))
    }

    func testLiveValidationRulesAndConfirmPassword() {
        let shortUser = AccountStore.usernameRules(for: "ab")
        XCTAssertEqual(shortUser.map(\.isMet), [false, true])
        let badChars = AccountStore.usernameRules(for: "a b!")
        XCTAssertEqual(badChars.map(\.isMet), [true, false])
        let validUser = AccountStore.usernameRules(for: "User_01")
        XCTAssertEqual(validUser.map(\.isMet), [true, true])

        // 密码按 Unicode 码点计长：7 个码点不达标，8 个码点（含中文与 emoji）达标
        XCTAssertEqual(AccountStore.passwordRules(for: "密码🙂1234").map(\.isMet), [false])
        XCTAssertEqual(AccountStore.passwordRules(for: " 密码🙂1234").map(\.isMet), [true])
        XCTAssertEqual(
            AccountStore.passwordRules(for: String(repeating: "x", count: 129)).map(\.isMet),
            [false])

        XCTAssertFalse(
            AccountStore.canRegister(
                username: "alice", password: "password1", confirmPassword: "password2"))
        XCTAssertEqual(
            AccountStore.registrationInputError(
                username: "alice", password: "password1", confirmPassword: "password2"),
            "两次输入的密码不一致")
        XCTAssertTrue(
            AccountStore.canRegister(
                username: "alice", password: "password1", confirmPassword: "password1"))

        XCTAssertEqual(
            AccountStore.changePasswordInputError(
                current: "oldpass1", new: "short", confirm: "short"),
            "新密码需 8–128 个字符")
        XCTAssertEqual(
            AccountStore.changePasswordInputError(
                current: "oldpass1", new: "newpass1", confirm: "newpass2"),
            "两次输入的新密码不一致")
        XCTAssertTrue(
            AccountStore.canChangePassword(
                current: "old", new: "newpass1", confirm: "newpass1"))
        XCTAssertEqual(AccountStore.logoutConfirmationTitle(unsyncedCount: 0), "退出登录？")
        XCTAssertEqual(
            AccountStore.logoutConfirmationTitle(unsyncedCount: 3),
            "还有 3 条记录未上传，仍要退出登录吗？")
    }

    func testChangePasswordSuccessKeepsCurrentTokenAndSession() async throws {
        stubServer()
        try await store.login(username: "alice", password: "correct horse battery")
        StubURLProtocol.requests = []
        StubURLProtocol.handler = { _ in (204, Data()) }

        try await store.changePassword(current: "correct horse battery", new: "newpass1")
        let request = try XCTUnwrap(StubURLProtocol.requests.first)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.path(), "/api/v1/auth/password")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer token-a")
        let sent = try JSONSerialization.jsonObject(with: request.httpBody!) as? [String: String]
        XCTAssertEqual(
            sent, ["current_password": "correct horse battery", "new_password": "newpass1"])
        XCTAssertEqual(store.current?.userID, userA)
        XCTAssertEqual(keychain.token(for: userA), "token-a")
        XCTAssertFalse(store.isSessionExpired)
    }

    func testChangePasswordWrongOldPasswordKeepsSessionAlive() async throws {
        stubServer()
        try await store.login(username: "alice", password: "correct horse battery")
        StubURLProtocol.handler = { _ in
            (
                401,
                Data(
                    #"{"error":{"code":"INVALID_CREDENTIALS","message":"旧密码错误","fields":[]}}"#
                        .utf8)
            )
        }
        do {
            try await store.changePassword(current: "wrong", new: "newpass1")
            XCTFail("旧密码错误应抛错")
        } catch {
            XCTAssertEqual(
                AccountStore.authErrorMessage(for: error, isChangingPassword: true), "旧密码错误")
        }
        XCTAssertEqual(store.current?.userID, userA)
        XCTAssertEqual(keychain.token(for: userA), "token-a")
        XCTAssertFalse(store.isSessionExpired)
    }

    func testChangePasswordExpiredTokenMarksSessionExpired() async throws {
        stubServer()
        try await store.login(username: "alice", password: "correct horse battery")
        StubURLProtocol.handler = { _ in
            (
                401,
                Data(#"{"error":{"code":"AUTH_REQUIRED","message":"请重新登录","fields":[]}}"#.utf8)
            )
        }
        do {
            try await store.changePassword(current: "correct horse battery", new: "newpass1")
            XCTFail("token 失效应抛错")
        } catch {
            XCTAssertEqual(
                AccountStore.authErrorMessage(for: error, isChangingPassword: true),
                "登录已失效，请重新登录")
        }
        XCTAssertNil(keychain.token(for: userA))
        XCTAssertTrue(store.isSessionExpired)
    }

    func testAuthErrorMessagesContainNoHTTPStatusOrEnglish() {
        let samples: [Error] = [
            APIError.unreachable(.notConnectedToInternet),
            APIError.server(status: 409, code: "USERNAME_TAKEN", message: "taken"),
            APIError.server(status: 401, code: "INVALID_CREDENTIALS", message: "bad"),
            APIError.server(status: 503, code: "SERVICE_UNAVAILABLE", message: "down"),
            APIError.server(status: 500, code: "INTERNAL_ERROR", message: "boom"),
            APIError.server(status: 422, code: "VALIDATION_ERROR", message: "invalid"),
            APIError.badResponse(status: 502),
            APIError.badResponse(status: 400),
            APIError.undecodable,
            AccountError.serverNotConfigured,
            KeychainError(operation: "add", userID: userA, status: -34018),
        ]
        for sample in samples {
            let text = AccountStore.authErrorMessage(for: sample)
            XCTAssertFalse(text.isEmpty)
            XCTAssertNil(text.firstMatch(of: /[A-Za-z]/), "包含英文: \(text)")
            XCTAssertNil(text.firstMatch(of: /[0-9]{3}/), "包含状态码: \(text)")
        }
        XCTAssertNil(
            APIError.badResponse(status: 502).errorDescription?.firstMatch(of: /[A-Za-z0-9]/))
        XCTAssertEqual(
            AccountStore.authErrorMessage(for: APIError.unreachable(.notConnectedToInternet)),
            "网络不可用，请检查网络连接后重试")
        XCTAssertEqual(
            AccountStore.authErrorMessage(for: APIError.badResponse(status: 503)),
            "服务器暂时不可用，请稍后重试")
    }
}
