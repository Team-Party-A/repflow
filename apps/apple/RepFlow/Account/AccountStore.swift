import Foundation
import SwiftData
import os

private let logger = Logger(subsystem: "repflow", category: "account")

/// 注册、登录、退出，以及「当前登录账号」的唯一来源。
@MainActor
final class AccountStore: ObservableObject {
    @Published private(set) var current: Account?
    /// 当前账号的 token 在上传时被后端判定失效（401），需要重新登录才能继续同步
    @Published private(set) var isSessionExpired = false

    /// nil 表示本机构建没配后端地址
    private let api: APIClient?
    private let context: ModelContext
    private let keychain: any TokenStore
    private let defaults: UserDefaults
    /// 最近一次登录的账号。退出不清：有 token 就是当前账号，没有就只用来预填用户名
    private static let lastUserKey = "lastUserID"

    init(
        api: APIClient?, context: ModelContext, keychain: any TokenStore = TokenKeychain(),
        defaults: UserDefaults = .standard
    ) {
        self.api = api
        self.context = context
        self.keychain = keychain
        self.defaults = defaults
        // 杀掉重开不用重新登录；token 不在了（退出、401 或被系统清掉）就当未登录
        if let last = lastAccount(), keychain.token(for: last.userID) != nil {
            current = last
        }
    }

    /// 登录页预填用户名用
    func lastAccount() -> Account? {
        guard let raw = defaults.string(forKey: Self.lastUserKey),
            let userID = UUID(uuidString: raw)
        else { return nil }
        return try? context.fetch(
            FetchDescriptor<Account>(predicate: #Predicate { $0.userID == userID })
        ).first
    }

    /// 单条输入规则的实时校验状态
    struct RuleCheck: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let isMet: Bool
    }

    static let usernameLengthRange = 3...32
    static let passwordLengthRange = 8...128

    func register(username: String, password: String) async throws {
        try signIn(
            with: await client().register(Credentials(username: username, password: password)))
    }

    func login(username: String, password: String) async throws {
        try signIn(with: await client().login(Credentials(username: username, password: password)))
    }

    /// 修改当前账号密码；旧密码错误保留当前登录态，token 失效时标记重新登录
    func changePassword(current currentPassword: String, new newPassword: String) async throws {
        guard let account = current, let token = keychain.token(for: account.userID) else {
            throw AccountError.sessionExpired
        }
        do {
            try await client().changePassword(
                current: currentPassword, new: newPassword, token: token)
            logger.info("password changed: user=\(account.userID)")
        } catch APIError.server(401, "AUTH_REQUIRED", _), APIError.badResponse(401) {
            expireToken(token, for: account.userID)
            throw AccountError.sessionExpired
        } catch APIError.server(401, "INVALID_CREDENTIALS", _) {
            throw AccountError.wrongCurrentPassword
        }
    }

    /// D-31：只清 token，本地训练和 Account 记录一条不删，同账号再登录还能看到并续传。
    /// 先在本地退出再通知后端，离线或请求失败也不拦住用户（契约允许，旧 token 可能有效至到期）。
    func logout() async {
        guard let account = current else { return }
        let token = keychain.token(for: account.userID)
        keychain.delete(for: account.userID)
        current = nil
        isSessionExpired = false
        logger.info("logged out locally: user=\(account.userID)")

        guard let api, let token else { return }
        do {
            try await api.logout(token: token)
        } catch {
            logger.warning(
                "revoke token failed, kept local logout: user=\(account.userID), error=\(error)")
        }
    }

    /// 上传只能用记录归属账号的 token，不能拿当前账号的去传别人的记录
    func token(for userID: UUID) -> String? {
        keychain.token(for: userID)
    }

    /// 上传收到 401 时调用：删掉失效的 token，免得后续请求反复带着它；记录和任务都不动，
    /// 同账号重新登录拿到新 token 后继续上传
    func expireToken(_ token: String, for userID: UUID) {
        // 请求在途时可能已经重新登录换了新 token，旧 token 的 401 不能把新的也删掉
        guard keychain.token(for: userID) == token else { return }
        keychain.delete(for: userID)
        if current?.userID == userID { isSessionExpired = true }
        logger.warning("token rejected by server, needs relogin: user=\(userID)")
    }

    /// 用户名实时规则：3–32 位，且仅含 ASCII 字母、数字和下划线
    static func usernameRules(for username: String) -> [RuleCheck] {
        let count = username.unicodeScalars.count
        let lengthMet = usernameLengthRange.contains(count)
        let charactersMet = !username.isEmpty && username.wholeMatch(of: /[A-Za-z0-9_]+/) != nil
        return [
            RuleCheck(id: "length", title: "长度 3–32 位（已输入 \(count)）", isMet: lengthMet),
            RuleCheck(id: "characters", title: "仅含英文字母、数字和下划线", isMet: charactersMet),
        ]
    }

    /// 密码实时规则：按 Unicode 码点计长 8–128 个字符，不去空格或截断
    static func passwordRules(for password: String) -> [RuleCheck] {
        let count = password.unicodeScalars.count
        return [
            RuleCheck(
                id: "length",
                title: "长度 8–128 个字符（已输入 \(count)）",
                isMet: passwordLengthRange.contains(count))
        ]
    }

    static func canRegister(username: String, password: String, confirmPassword: String) -> Bool {
        registrationInputError(
            username: username, password: password, confirmPassword: confirmPassword) == nil
    }

    static func registrationInputError(
        username: String, password: String, confirmPassword: String
    ) -> String? {
        if let message = inputError(username: username, password: password, isRegistering: true) {
            return message
        }
        if confirmPassword.isEmpty { return "请再次输入密码" }
        if confirmPassword != password { return "两次输入的密码不一致" }
        return nil
    }

    static func canChangePassword(current: String, new: String, confirm: String) -> Bool {
        changePasswordInputError(current: current, new: new, confirm: confirm) == nil
    }

    static func changePasswordInputError(
        current: String, new: String, confirm: String
    ) -> String? {
        if current.isEmpty { return "请输入旧密码" }
        if new.isEmpty { return "请输入新密码" }
        if !passwordLengthRange.contains(new.unicodeScalars.count) {
            return "新密码需 8–128 个字符"
        }
        if confirm.isEmpty { return "请再次输入新密码" }
        if confirm != new { return "两次输入的新密码不一致" }
        return nil
    }

    static func logoutConfirmationTitle(unsyncedCount: Int) -> String {
        unsyncedCount > 0 ? "还有 \(unsyncedCount) 条记录未上传，仍要退出登录吗？" : "退出登录？"
    }

    /// 账号页面统一错误映射：仅输出清晰中文，不暴露状态码或英文原文
    static func authErrorMessage(for error: Error, isChangingPassword: Bool = false) -> String {
        switch error {
        case let accountError as AccountError:
            return accountError.errorDescription ?? "操作失败，请稍后重试"
        case let keychainError as KeychainError:
            logger.error("keychain error: \(keychainError.localizedDescription)")
            return "保存登录状态失败，请重试"
        case APIError.unreachable:
            return "网络不可用，请检查网络连接后重试"
        case APIError.server(_, "USERNAME_TAKEN", _):
            return "用户名已被使用"
        case APIError.server(_, "INVALID_CREDENTIALS", _):
            return isChangingPassword ? "旧密码错误" : "用户名或密码错误"
        case APIError.server(_, "AUTH_REQUIRED", _):
            return "登录已失效，请重新登录"
        case APIError.server(_, "VALIDATION_ERROR", _):
            return isChangingPassword ? "新密码需 8–128 个字符" : "用户名或密码格式不正确，请检查后重试"
        case APIError.server(_, "INVALID_REQUEST", _):
            return "请求格式异常，请稍后重试"
        case APIError.server(_, "INTERNAL_ERROR", _), APIError.server(_, "SERVICE_UNAVAILABLE", _):
            return "服务器暂时不可用，请稍后重试"
        case APIError.server(let status, _, _) where status >= 500:
            return "服务器暂时不可用，请稍后重试"
        case APIError.badResponse(let status):
            return status >= 500 ? "服务器暂时不可用，请稍后重试" : "服务器响应异常，请稍后重试"
        case APIError.undecodable:
            return "服务器响应异常，请稍后重试"
        default:
            logger.error("unexpected auth error: \(error)")
            return "操作失败，请稍后重试"
        }
    }

    /// 注册时按契约先在本地拦下必然 422 的输入，提示更具体；登录只查非空，其余由后端判定
    static func inputError(username: String, password: String, isRegistering: Bool) -> String? {
        if username.isEmpty || password.isEmpty { return "请填写用户名和密码" }
        guard isRegistering else { return nil }
        if username.wholeMatch(of: /[A-Za-z0-9_]{3,32}/) == nil {
            return "用户名需 3–32 位，只能用字母、数字和下划线"
        }
        // 契约按 Unicode 码点计长，不能用 String.count（按字形簇）
        if !passwordLengthRange.contains(password.unicodeScalars.count) {
            return "密码需 8–128 个字符"
        }
        return nil
    }

    func nutrition(for userID: UUID) throws -> NutritionAPI {
        let endpoint = try client()
        return NutritionAPI(
            client: endpoint,
            token: { [weak self] in
                guard let self, self.current?.userID == userID, let token = self.token(for: userID)
                else {
                    throw NutritionError.signIn
                }
                return token
            }, expired: { [weak self] token in self?.expireToken(token, for: userID) })
    }

    private func client() throws -> APIClient {
        guard let api else { throw AccountError.serverNotConfigured }
        return api
    }

    private func signIn(with result: AuthResult) throws {
        try keychain.save(result.accessToken, for: result.userID)
        let userID = result.userID
        let account: Account
        if let existing = try context.fetch(
            FetchDescriptor<Account>(predicate: #Predicate { $0.userID == userID })
        ).first {
            account = existing
            account.username = result.username
        } else {
            account = Account(userID: userID, username: result.username)
            context.insert(account)
        }
        try context.save()
        defaults.set(userID.uuidString, forKey: Self.lastUserKey)
        current = account
        isSessionExpired = false
        logger.info("signed in: user=\(result.userID)")
    }
}

enum AccountError: Error, LocalizedError {
    case serverNotConfigured
    case sessionExpired
    case wrongCurrentPassword

    var errorDescription: String? {
        switch self {
        case .serverNotConfigured:
            return "尚未配置服务器地址，请联系管理员或检查应用配置"
        case .sessionExpired:
            return "登录已失效，请重新登录"
        case .wrongCurrentPassword:
            return "旧密码错误"
        }
    }
}
