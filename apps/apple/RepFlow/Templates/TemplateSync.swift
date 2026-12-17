import Foundation
import SwiftData
import os

private let logger = Logger(subsystem: "repflow", category: "template-sync")

/// 模板和云端的同步：先把本地待上传的推上去，再拉云端列表合并回来。
/// 只处理当前登录账号的模板，用它自己的 token。同一时刻只跑一轮，跑的时候再触发就在这一轮结束后补一轮。
@MainActor
final class TemplateSync: ObservableObject {
    private let context: ModelContext
    private let api: APIClient?
    private let accounts: AccountStore
    private var isRunning = false
    private var queuedUserID: UUID?

    init(context: ModelContext, api: APIClient?, accounts: AccountStore) {
        self.context = context
        self.api = api
        self.accounts = accounts
    }

    /// 保存、删除后、回到前台、登录成功时调用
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
            await syncOnce(userID: next)
        }
    }

    private func syncOnce(userID: UUID) async {
        guard let api, activeToken(of: userID) != nil else { return }
        stampLegacyTemplates(of: userID)
        guard await push(userID: userID, api: api) else { return }
        await pull(userID: userID, api: api)
    }

    /// 返回 false 表示本轮不再继续（网络不通、token 失效或退出了登录）
    private func push(userID: UUID, api: APIClient) async -> Bool {
        let ids = templates(of: userID).filter(\.needsUpload).map(\.templateID)
        for id in ids {
            // 每个请求前都重新检查：途中可能已退出登录，模板也可能已被改动或删掉
            guard let token = activeToken(of: userID) else { return false }
            guard let template = template(id, of: userID), template.needsUpload else { continue }
            do {
                if let deletedAt = template.deletedAt {
                    try await deleteRemote(id, deletedAt: deletedAt, api: api, token: token)
                    remove(id, of: userID)
                } else {
                    try await put(CloudTemplate(template), userID: userID, api: api, token: token)
                }
            } catch {
                switch TemplateMerge.classify(error) {
                case .stopRound:
                    logger.error("template push failed, stop round: id=\(id), error=\(error)")
                    return false
                case .authExpired:
                    logger.warning("template sync unauthorized: user=\(userID), id=\(id)")
                    accounts.expireToken(token, for: userID)
                    return false
                case .deletedRemotely:
                    remove(id, of: userID)
                case .invalid:
                    // 不标成已同步：那样下一次拉取会因为云端没有它而把本地这份删掉。
                    // 留着待上传，每次触发只多试一次
                    logger.error("template rejected by server: id=\(id), error=\(error)")
                case .skip:
                    logger.error("template push skipped: id=\(id), error=\(error)")
                }
            }
        }
        return true
    }

    /// 云端对删除幂等，模板不存在也返回 204；404 只在属于他人时出现，同样当作云端没有它
    private func deleteRemote(
        _ id: UUID, deletedAt: Date, api: APIClient, token: String
    ) async throws {
        do {
            try await api.deleteTemplate(id, deletedAt: deletedAt, token: token)
        } catch APIError.server(404, _, _), APIError.badResponse(404) {
            logger.info("template delete got 404, removed locally: id=\(id)")
        }
    }

    private func put(
        _ body: CloudTemplate, userID: UUID, api: APIClient, token: String
    ) async throws {
        let returned = try await api.putTemplate(body, token: token)
        guard returned.templateID == body.templateID else {
            logger.error("template put returned another id: sent=\(body.templateID)")
            throw APIError.undecodable
        }
        guard let current = template(body.templateID, of: userID) else {
            // 请求在途时用户删掉了这个从没同步过的模板：云端刚收下它，补一个删除，
            // 免得下一次拉取又把它拉回来
            do {
                try await api.deleteTemplate(body.templateID, deletedAt: .now, token: token)
            } catch {
                logger.error(
                    "cleanup deleted template failed: id=\(body.templateID), error=\(error)")
            }
            return
        }
        apply(
            TemplateMerge.resolvePut(localUpdatedAt: current.updatedAt, returned: returned),
            userID: userID)
        save()
    }

    private func pull(userID: UUID, api: APIClient) async {
        guard let token = activeToken(of: userID) else { return }
        do {
            let cloud = try await api.listTemplates(token: token)
            // await 之后再取本地快照，推送和用户操作带来的变化都已落盘
            let snapshots = templates(of: userID).map(TemplateSnapshot.init)
            for action in TemplateMerge.pullActions(local: snapshots, cloud: cloud) {
                apply(action, userID: userID)
            }
            save()
        } catch {
            if TemplateMerge.classify(error) == .authExpired {
                logger.warning("template sync unauthorized: user=\(userID)")
                accounts.expireToken(token, for: userID)
            } else {
                logger.error("template pull failed: user=\(userID), error=\(error)")
            }
        }
    }

    private func apply(_ action: TemplateAction, userID: UUID) {
        switch action {
        case .insert(let remote):
            let template = TrainingTemplate(
                userID: userID, name: remote.name, templateID: remote.templateID,
                updatedAt: remote.updatedAt)
            template.syncedAt = remote.updatedAt
            context.insert(template)
            template.replaceTargets(with: remote.targets.map(TemplateTarget.init), in: context)
        case .overwrite(let remote):
            guard let template = template(remote.templateID, of: userID) else { return }
            template.name = remote.name
            template.replaceTargets(with: remote.targets.map(TemplateTarget.init), in: context)
            template.updatedAt = remote.updatedAt
            template.syncedAt = remote.updatedAt
        case .remove(let id):
            remove(id, of: userID)
        case .markSynced(let id, let date):
            template(id, of: userID)?.syncedAt = date
        }
    }

    /// 升级前的老模板 updatedAt 是哨兵值，上传前改成当前时刻，云端才有一个像样的修改时刻
    private func stampLegacyTemplates(of userID: UUID) {
        let legacy = templates(of: userID).filter {
            $0.updatedAt <= TrainingTemplate.legacyTimestamp
        }
        guard !legacy.isEmpty else { return }
        let now = TemplateTime.now()
        for template in legacy { template.updatedAt = now }
        save()
    }

    private func activeToken(of userID: UUID) -> String? {
        accounts.current?.userID == userID ? accounts.token(for: userID) : nil
    }

    private func templates(of userID: UUID) -> [TrainingTemplate] {
        do {
            return try context.fetch(
                FetchDescriptor(predicate: TrainingTemplate.syncScope(of: userID)))
        } catch {
            logger.error("fetch templates failed: user=\(userID), error=\(error)")
            return []
        }
    }

    private func template(_ id: UUID, of userID: UUID) -> TrainingTemplate? {
        do {
            return try context.fetch(
                FetchDescriptor<TrainingTemplate>(
                    predicate: #Predicate { $0.templateID == id && $0.userID == userID })
            ).first
        } catch {
            logger.error("fetch template failed: id=\(id), error=\(error)")
            return nil
        }
    }

    private func remove(_ id: UUID, of userID: UUID) {
        if let template = template(id, of: userID) { context.delete(template) }
        save()
    }

    private func save() {
        do {
            try context.save()
        } catch {
            logger.error("save templates failed: error=\(error)")
        }
    }
}

extension CloudTemplate {
    init(_ template: TrainingTemplate) {
        self.init(
            templateID: template.templateID, name: template.name,
            targets: template.orderedTargets.map(Target.init), updatedAt: template.updatedAt)
    }
}

extension CloudTemplate.Target {
    init(_ target: TemplateTarget) {
        self.init(
            exerciseID: target.exerciseID, sets: target.sets, reps: target.reps,
            weightGrams: target.weightGrams)
    }
}

extension TemplateTarget {
    init(_ target: CloudTemplate.Target) {
        self.init(
            exerciseID: target.exerciseID, sets: target.sets, reps: target.reps,
            weightGrams: target.weightGrams)
    }
}
