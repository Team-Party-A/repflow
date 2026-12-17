import Foundation

/// 本地模板里合并要用到的几个时刻，和 SwiftData 对象脱钩，便于单测
struct TemplateSnapshot {
    let templateID: UUID
    let updatedAt: Date
    let syncedAt: Date?
    let deletedAt: Date?

    var needsUpload: Bool {
        TemplateMerge.needsUpload(updatedAt: updatedAt, syncedAt: syncedAt, deletedAt: deletedAt)
    }

    init(_ template: TrainingTemplate) {
        templateID = template.templateID
        updatedAt = template.updatedAt
        syncedAt = template.syncedAt
        deletedAt = template.deletedAt
    }

    init(templateID: UUID, updatedAt: Date, syncedAt: Date?, deletedAt: Date? = nil) {
        self.templateID = templateID
        self.updatedAt = updatedAt
        self.syncedAt = syncedAt
        self.deletedAt = deletedAt
    }
}

/// 合并算出的、要在本地执行的动作
enum TemplateAction: Equatable {
    /// 云端有、本地没有：新建，syncedAt 和 updatedAt 都取云端值
    case insert(CloudTemplate)
    /// 云端更新：覆盖本地名称和目标，updatedAt 与 syncedAt 都取云端值
    case overwrite(CloudTemplate)
    /// 本地真删
    case remove(UUID)
    /// 只记下已和云端对齐到哪个时刻
    case markSynced(UUID, at: Date)
}

/// 推送失败的处理方式
enum TemplatePushFailure: Equatable {
    /// 网络不通或服务端出错：本轮到此为止，下次触发再试
    case stopRound
    /// token 失效：让它失效并停止
    case authExpired
    /// 409 TEMPLATE_DELETED：云端已删，本地跟着真删
    case deletedRemotely
    /// 422：这份内容云端不收，重发结果不会变
    case invalid
    /// 其他 4xx：这个模板这轮不再试，继续下一个
    case skip
}

/// 云端和本地的合并规则，全是纯函数
enum TemplateMerge {
    /// 待上传：已在本机删除、从没同步过，或同步之后又改过
    static func needsUpload(updatedAt: Date, syncedAt: Date?, deletedAt: Date?) -> Bool {
        guard deletedAt == nil, let syncedAt else { return true }
        return updatedAt > syncedAt
    }

    /// PUT 成功后的处理。比较的是「现在」的本地 updatedAt 而不是提交值：
    /// 请求在途时用户可能又改了，新改动不能被云端返回的旧内容盖掉
    static func resolvePut(localUpdatedAt: Date, returned: CloudTemplate) -> TemplateAction {
        returned.updatedAt > localUpdatedAt
            ? .overwrite(returned) : .markSynced(returned.templateID, at: returned.updatedAt)
    }

    /// 拉取阶段（推送之后）：对照云端列表，算出本地要做的动作
    static func pullActions(local: [TemplateSnapshot], cloud: [CloudTemplate]) -> [TemplateAction] {
        let byID = Dictionary(
            local.map { ($0.templateID, $0) }, uniquingKeysWith: { first, _ in first })
        var actions: [TemplateAction] = []
        for remote in cloud {
            guard let mine = byID[remote.templateID] else {
                actions.append(.insert(remote))
                continue
            }
            // 本地等着删：推送没成功时云端还是旧版本，不能让它复活
            if mine.deletedAt != nil { continue }
            // 不论本地是否待上传，都是谁的 updatedAt 晚用谁；相同则保持不动
            if remote.updatedAt > mine.updatedAt { actions.append(.overwrite(remote)) }
        }
        let cloudIDs = Set(cloud.map(\.templateID))
        // 同步过、没改动、云端却没有：在别处删掉了。从没同步过的是本机新建的，不能删
        for mine in local where !cloudIDs.contains(mine.templateID) && !mine.needsUpload {
            actions.append(.remove(mine.templateID))
        }
        return actions
    }

    static func classify(_ error: Error) -> TemplatePushFailure {
        switch error {
        case APIError.server(401, _, _), APIError.badResponse(401):
            return .authExpired
        case APIError.server(409, "TEMPLATE_DELETED", _):
            return .deletedRemotely
        case APIError.server(422, _, _):
            return .invalid
        case APIError.server(let status, _, _) where (400..<500).contains(status):
            return .skip
        case APIError.badResponse(let status) where (400..<500).contains(status):
            return .skip
        default:
            // 网络错误、5xx、响应格式不对，以及意料之外的错误
            return .stopRound
        }
    }
}
