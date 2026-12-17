import Foundation

/// 契约 `docs/api/openapi.yaml` 的 HTTP 客户端：账号接口，以及训练的 PUT / DELETE。
struct APIClient {
    /// 只含协议、主机和端口，`/api/v1` 前缀由这里拼
    let baseURL: URL
    var session: URLSession = .shared

    /// 从 Info.plist 读后端地址；值由不入库的 Local.xcconfig 注入。没配或不是 HTTPS 时返回 nil，
    /// 不加 ATS 例外，所以明文 HTTP 地址即使放行也连不上。
    static func configured(bundle: Bundle = .main) -> APIClient? {
        guard let raw = bundle.object(forInfoDictionaryKey: "RepFlowAPIBaseURL") as? String,
            let url = URL(string: raw), url.scheme == "https", url.host() != nil
        else { return nil }
        return APIClient(baseURL: url)
    }

    func register(_ credentials: Credentials) async throws -> AuthResult {
        try decode(await send("auth/register", body: try JSONEncoder().encode(credentials)))
    }

    func login(_ credentials: Credentials) async throws -> AuthResult {
        try decode(await send("auth/login", body: try JSONEncoder().encode(credentials)))
    }

    /// 只撤销当前这一个 token，其他设备的会话不受影响
    func logout(token: String) async throws {
        _ = try await send("auth/logout", token: token)
    }

    /// 修改当前账号密码；成功后保持当前 token 有效并撤销其他设备会话
    func changePassword(current: String, new: String, token: String) async throws {
        let payload = ChangePasswordPayload(currentPassword: current, newPassword: new)
        _ = try await send(
            "auth/password", token: token, body: try JSONEncoder().encode(payload))
    }

    /// 请求体原样用上传任务里存的快照，不在发送时重新序列化
    func putWorkout(_ workoutID: UUID, body: Data, token: String) async throws -> WriteReceipt {
        try decode(
            await send(Self.workoutPath(workoutID), method: "PUT", token: token, body: body))
    }

    /// 契约规定 revision 放查询参数，DELETE 不带请求体
    func deleteWorkout(
        _ workoutID: UUID, revision: Int32, token: String
    ) async throws -> WriteReceipt {
        let query = [URLQueryItem(name: "revision", value: String(revision))]
        return try decode(
            await send(Self.workoutPath(workoutID), method: "DELETE", token: token, query: query))
    }

    /// 发一个请求，2xx 返回正文，其余按契约错误体抛 `APIError`
    func send(
        _ path: String, method: String = "POST", token: String? = nil,
        query: [URLQueryItem] = [], body: Data? = nil,
        contentType: String = "application/json", idempotencyKey: UUID? = nil
    ) async throws -> Data {
        var url = baseURL.appending(path: "api/v1/" + path)
        if !query.isEmpty { url.append(queryItems: query) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let idempotencyKey {
            request.setValue(idempotencyKey.uuidString, forHTTPHeaderField: "Idempotency-Key")
        }
        if let body {
            request.httpBody = body
            request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError {
            throw APIError.unreachable(error.code)
        }
        guard let http = response as? HTTPURLResponse else {
            throw APIError.badResponse(status: 0)
        }
        guard (200..<300).contains(http.statusCode) else {
            guard let body = try? JSONDecoder().decode(ErrorBody.self, from: data) else {
                throw APIError.badResponse(status: http.statusCode)
            }
            throw APIError.server(
                status: http.statusCode, code: body.error.code, message: body.error.message)
        }
        return data
    }

    private func decode<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw APIError.undecodable
        }
    }

    private static func workoutPath(_ workoutID: UUID) -> String {
        "workouts/" + workoutID.uuidString.lowercased()
    }
}

struct Credentials: Encodable {
    let username: String
    let password: String
}

private struct ChangePasswordPayload: Encodable {
    let currentPassword: String
    let newPassword: String

    enum CodingKeys: String, CodingKey {
        case currentPassword = "current_password"
        case newPassword = "new_password"
    }
}

/// 契约 AuthResult。`token_type` 恒为 Bearer、`expires_at` 客户端不用（过期由 401 发现），不解码。
struct AuthResult: Decodable {
    let userID: UUID
    let username: String
    let accessToken: String

    enum CodingKeys: String, CodingKey {
        case userID = "user_id"
        case username
        case accessToken = "access_token"
    }
}

/// 契约 WriteReceipt：PUT 和 DELETE 成功时都返回
struct WriteReceipt: Decodable {
    let workoutID: UUID
    let acceptedRevision: Int32
    let deleted: Bool

    enum CodingKeys: String, CodingKey {
        case workoutID = "workout_id"
        case acceptedRevision = "accepted_revision"
        case deleted
    }
}

private struct ErrorBody: Decodable {
    struct Detail: Decodable {
        let code: String
        let message: String
    }
    let error: Detail
}

enum APIError: Error, LocalizedError {
    case unreachable(URLError.Code)
    /// 契约错误体；`code` 是 INVALID_CREDENTIALS 之类的枚举值
    case server(status: Int, code: String, message: String)
    case badResponse(status: Int)
    /// 2xx 但正文不符合契约；成功码有 200 也有 201，不报具体状态码
    case undecodable

    var errorDescription: String? {
        switch self {
        case .unreachable:
            return "网络不可用，请检查网络连接后重试"
        case .server(_, "INVALID_CREDENTIALS", _):
            return "用户名或密码错误"
        case .server(_, "USERNAME_TAKEN", _):
            return "用户名已被使用"
        case .server(_, "AUTH_REQUIRED", _):
            return "登录已失效，请重新登录"
        case .server(_, "INTERNAL_ERROR", _), .server(_, "SERVICE_UNAVAILABLE", _):
            return "服务器暂时不可用，请稍后重试"
        case .server(let status, _, _) where status >= 500:
            return "服务器暂时不可用，请稍后重试"
        case .server(_, _, let message):
            // 契约保证 message 是可读中文且不含凭证，其余错误码直接展示
            return message
        case .badResponse(let status):
            return status >= 500 ? "服务器暂时不可用，请稍后重试" : "服务器响应异常，请稍后重试"
        case .undecodable:
            return "服务器响应异常，请稍后重试"
        }
    }
}
