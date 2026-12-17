import Foundation

/// 契约 `docs/api/templates.yaml` 的 Template：云端的一份模板，ID 由客户端生成。
struct CloudTemplate: Equatable {
    struct Target: Codable, Equatable {
        var exerciseID: String
        var sets: Int
        var reps: Int
        var weightGrams: Int?

        enum CodingKeys: String, CodingKey {
            case exerciseID = "exercise_id"
            case sets, reps
            case weightGrams = "weight_grams"
        }

        /// 契约里 weight_grams 必填，未填写要显式写 null，不能省略（合成的实现会省掉 nil）
        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(exerciseID, forKey: .exerciseID)
            try container.encode(sets, forKey: .sets)
            try container.encode(reps, forKey: .reps)
            try container.encode(weightGrams, forKey: .weightGrams)
        }
    }

    var templateID: UUID
    var name: String
    var targets: [Target]
    var updatedAt: Date
}

extension CloudTemplate: Decodable {
    private enum CodingKeys: String, CodingKey {
        case templateID = "template_id"
        case name, targets
        case updatedAt = "updated_at"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        templateID = try container.decode(UUID.self, forKey: .templateID)
        name = try container.decode(String.self, forKey: .name)
        targets = try container.decode([Target].self, forKey: .targets)
        let raw = try container.decode(String.self, forKey: .updatedAt)
        guard let parsed = TemplateTime.parse(raw) else {
            throw DecodingError.dataCorruptedError(
                forKey: .updatedAt, in: container, debugDescription: "不是 UTC 时间：\(raw)")
        }
        updatedAt = parsed
    }
}

/// 契约 TemplateInput：不含 template_id，且不接受多余字段
private struct TemplateInput: Encodable {
    let name: String
    let targets: [CloudTemplate.Target]
    let updatedAt: String

    enum CodingKeys: String, CodingKey {
        case name, targets
        case updatedAt = "updated_at"
    }
}

private struct TemplateList: Decodable {
    let items: [CloudTemplate]
}

extension APIClient {
    func listTemplates(token: String) async throws -> [CloudTemplate] {
        let list: TemplateList = try decodeTemplates(
            await send("templates", method: "GET", token: token))
        return list.items
    }

    /// 返回后端当前的内容：updated_at 等于提交值说明已采用，更晚说明云端有更新的版本。
    /// 201 和 200 对客户端没有区别，不区分
    func putTemplate(_ template: CloudTemplate, token: String) async throws -> CloudTemplate {
        let input = TemplateInput(
            name: template.name, targets: template.targets,
            updatedAt: TemplateTime.format(template.updatedAt))
        let body = try JSONEncoder().encode(input)
        return try decodeTemplates(
            await send(
                Self.templatePath(template.templateID), method: "PUT", token: token, body: body)
        )
    }

    func deleteTemplate(_ templateID: UUID, deletedAt: Date, token: String) async throws {
        let query = [URLQueryItem(name: "deleted_at", value: TemplateTime.format(deletedAt))]
        _ = try await send(
            Self.templatePath(templateID), method: "DELETE", token: token, query: query)
    }

    private func decodeTemplates<T: Decodable>(_ data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            throw APIError.undecodable
        }
    }

    private static func templatePath(_ templateID: UUID) -> String {
        "templates/" + templateID.uuidString.lowercased()
    }
}

/// 契约 UtcTime 的读写：UTC、以 Z 结尾。本机写出固定毫秒；后端用 Python isoformat 输出，
/// 小数位可能是 0 到 6 位，所以读取时都要接受。
enum TemplateTime {
    /// 当前时刻，截到毫秒：存下的值和经后端往返回来的值才会相等
    static func now() -> Date { truncated(.now) }

    static func truncated(_ date: Date) -> Date {
        Date(timeIntervalSince1970: Double(milliseconds(of: date)) / 1000)
    }

    static func format(_ date: Date) -> String {
        let total = milliseconds(of: date)
        let whole = Date(timeIntervalSince1970: Double(total / 1000))
        let text = whole.formatted(Date.ISO8601FormatStyle())
        return String(text.dropLast()) + String(format: ".%03dZ", Int(total % 1000))
    }

    static func parse(_ text: String) -> Date? {
        guard
            let match = text.wholeMatch(
                of: /(\d{4})-(\d{2})-(\d{2})T(\d{2}):(\d{2}):(\d{2})(?:\.(\d{1,6}))?Z/)
        else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let components = DateComponents(
            year: Int(match.1), month: Int(match.2), day: Int(match.3), hour: Int(match.4),
            minute: Int(match.5), second: Int(match.6))
        guard let base = calendar.date(from: components) else { return nil }
        // 小数补齐到 6 位再按整数微秒算，避免浮点累加误差影响相等比较
        let fraction = (match.7.map(String.init) ?? "").padding(
            toLength: 6, withPad: "0", startingAt: 0)
        let micros = Int64(base.timeIntervalSince1970) * 1_000_000 + (Int64(fraction) ?? 0)
        return Date(timeIntervalSince1970: Double(micros) / 1_000_000)
    }

    /// 先按整数微秒取整，再向下取毫秒；直接乘 1000 取整会让 1.234 变成 1233
    private static func milliseconds(of date: Date) -> Int64 {
        let micros = Int64((date.timeIntervalSince1970 * 1_000_000).rounded())
        return Int64((Double(micros) / 1000).rounded(.down))
    }
}
