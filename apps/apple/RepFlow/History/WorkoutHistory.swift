import Foundation

/// 单条训练在界面上的同步状态。来自训练本身，不看上传队列里有没有任务：
/// 已同步 = 当前 revision 被后端确认；其余看队列是否把它标成失败或被拒收。
enum SyncStatus {
    case pending
    case failed
    case synced
}

extension Workout {
    var syncStatus: SyncStatus {
        if isSynced { return .synced }
        return uploadState == .failed ? .failed : .pending
    }

    /// 按首次出现的顺序去重，详情页按动作分组、列表行拼动作名都用它
    var exerciseIDs: [String] {
        var seen = Set<String>()
        return orderedSets.map(\.exerciseID).filter { seen.insert($0).inserted }
    }

    var totalReps: Int {
        workingSets.reduce(0) { $0 + $1.finalRepCount }
    }
}

/// 同步失败横幅的说明。UI 规范 7.2：网络类失败提供重试；被后端拒收的按错误码说明原因，
/// 输入错误引导去修改。拒收后仍保留「重试」：后端修好或更新动作字典后，同一份快照可能被接受。
enum FailureHint {
    static func detail(state: UploadTaskState?, errorCode: String?) -> String {
        guard state == .rejected else { return "网络或服务器暂时不可用，可以点重试" }
        switch errorCode {
        case "VALIDATION_ERROR":
            return "内容不符合要求，后端没有接受。请修改有问题的组后重新保存"
        case "REVISION_CONFLICT":
            return "后端已有这次训练的其他版本，本机修改没有覆盖它"
        case "SET_ID_CONFLICT":
            return "有组和你的另一次训练重复，后端没有接受"
        case "WORKOUT_DELETED":
            return "这次训练已在后端删除，不能再恢复上传"
        default:
            return "后端没有接受这次训练，可以修改后重新保存"
        }
    }
}

/// 组号：热身组显示「热」，正式组跳过热身组从 1 连续编号
enum SetNumbering {
    static let warmup = "热"

    static func labels(isWarmup: [Bool]) -> [String] {
        var number = 0
        return isWarmup.map { warmup in
            if warmup { return Self.warmup }
            number += 1
            return "\(number)"
        }
    }

    /// 句子里的说法：「热身组」或「第 2 组」
    static func phrase(_ label: String) -> String {
        label == warmup ? "热身组" : "第 \(label) 组"
    }
}

enum ExerciseName {
    /// 清单里没有的动作键保留原样显示，不猜名称
    static func of(_ exerciseID: String) -> String {
        ExerciseCatalog.exercise(id: exerciseID)?.displayName ?? exerciseID
    }
}

/// 日期与时间文案，规则见 UI 规范 3.3。按设备当前时区显示。
enum HistoryFormat {
    private static let weekdays = ["日", "一", "二", "三", "四", "五", "六"]

    static func time(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.hour, .minute], from: date)
        return String(format: "%02d:%02d", parts.hour ?? 0, parts.minute ?? 0)
    }

    static func monthDay(_ date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.month, .day], from: date)
        return "\(parts.month ?? 0)月\(parts.day ?? 0)日"
    }

    /// 「今天」「昨天」，更早的返回 nil
    private static func relativeDay(_ date: Date, now: Date, calendar: Calendar) -> String? {
        let days =
            calendar.dateComponents(
                [.day], from: calendar.startOfDay(for: date), to: calendar.startOfDay(for: now)
            ).day ?? 0
        return days == 0 ? "今天" : days == 1 ? "昨天" : nil
    }

    /// 列表里按天分组的标题：今天、昨天、10月16日 周五
    static func dayHeader(_ date: Date, now: Date = Date(), calendar: Calendar = .current)
        -> String
    {
        if let relative = relativeDay(date, now: now, calendar: calendar) { return relative }
        let weekday = calendar.component(.weekday, from: date)
        return "\(monthDay(date, calendar: calendar)) 周\(weekdays[weekday - 1])"
    }

    /// 列表行副标题；手表训练在时间后标「手表」
    static func rowSubtitle(of workout: Workout, calendar: Calendar = .current) -> String {
        let source = workout.origin == .watch ? " · 手表" : ""
        return
            "\(time(workout.startedAt, calendar: calendar))\(source) · \(workout.exerciseIDs.count) 个动作 · \(workout.workingSets.count) 组"
    }

    /// 详情页副标题：有结束时间给完整时间段，否则只有开始时间；末尾标来源
    static func timeSpan(of workout: Workout, calendar: Calendar = .current) -> String {
        let start = time(workout.startedAt, calendar: calendar)
        var span = start
        if let endedAt = workout.endedAt {
            let minutes = Int((endedAt.timeIntervalSince(workout.startedAt) / 60).rounded())
            if minutes > 0 {
                span = "\(start) – \(time(endedAt, calendar: calendar)) · \(minutes) 分钟"
            }
        }
        switch workout.origin {
        case .watch: return "\(span) · 手表记录"
        // 手动记录有结束时间时不加后缀，与原有显示一致
        case .phone: return span == start ? "\(start) · 手动记录" : span
        }
    }
}
