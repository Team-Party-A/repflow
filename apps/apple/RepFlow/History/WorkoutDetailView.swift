import SwiftData
import SwiftUI
import os

private let logger = Logger(subsystem: "repflow", category: "history")

/// 训练详情：摘要、按动作分组的组记录，以及修改、添加、删除。
/// 数据按 ID 查询而不是直接持有 Workout：删除后模型实例失效，继续读它的属性会崩溃。
struct WorkoutDetailView: View {
    let userID: UUID

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var inbox: WatchInbox
    @EnvironmentObject private var uploads: UploadQueue
    @Query private var workouts: [Workout]
    let workoutID: UUID
    /// 一条训练最多一个待发任务，失败原因从这里取
    @Query private var tasks: [UploadTask]
    @State private var savingTemplate = false
    @State private var sheet: SetSheet?
    @State private var isConfirmingDelete = false
    @State private var errorMessage: String?

    private enum SetSheet: Identifiable {
        case add
        case notes
        case edit(setID: UUID)

        var id: String {
            switch self {
            case .add: "add"
            case .notes: "notes"
            case .edit(let setID): setID.uuidString
            }
        }
    }

    init(userID: UUID, workoutID: UUID) {
        self.userID = userID
        self.workoutID = workoutID
        _workouts = Query(filter: WorkoutStore.owned(by: userID))
        _tasks = Query(
            filter: #Predicate<UploadTask> { $0.workoutID == workoutID && $0.userID == userID })
    }

    var body: some View {
        Group {
            if let workout = workouts.first(where: { $0.workoutID == workoutID }) {
                content(of: workout)
            }
        }
        .pageBackground()
        .navigationBarTitleDisplayMode(.inline)
        .alert(
            "保存失败",
            isPresented: Binding(
                get: { errorMessage != nil }, set: { if !$0 { errorMessage = nil } })
        ) {
            Button("好") {}
        } message: {
            Text(errorMessage ?? "")
        }
    }

    private func content(of workout: Workout) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(WorkoutCardSummary.title(for: workout))
                        .font(.system(size: 28, weight: .bold))
                        .foregroundStyle(Palette.text)
                    Text(HistoryFormat.timeSpan(of: workout))
                        .foregroundStyle(Palette.text2)
                }
                statusBanner(workout.syncStatus)
                WorkoutCardStats(workout: workout).padding(14).card()
                ForEach(
                    WorkoutCardSummary.records(for: workouts, userID: userID)[workoutID] ?? [],
                    id: \.key
                ) { record in
                    Label("个人纪录 · \(record.title)", systemImage: "trophy")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Palette.text)
                }
                WorkoutNotesCard(note: workout.note, effort: workout.effort) { sheet = .notes }
                WorkoutHeartSection(workout: workout)
                if !workout.sets.isEmpty {
                    BodyMuscleMap(workouts: [workout])
                    muscleNames(of: workout)
                }
                Button("另存为模板") { savingTemplate = true }
                    .buttonStyle(SecondaryButtonStyle())
                    .opacity(workout.workingSets.isEmpty ? 0.35 : 1)
                    .disabled(workout.workingSets.isEmpty)
                    .sheet(isPresented: $savingTemplate) {
                        // 模板没有热身标记，带上热身组会变成正式的计划组
                        let rows = workout.workingSets.map {
                            DraftSet(
                                exerciseID: $0.exerciseID, reps: $0.finalRepCount,
                                weightGrams: $0.weightGrams)
                        }
                        TemplateEditor(userID: userID, starting: TemplateTarget.from(rows))
                    }
                ForEach(workout.exerciseIDs, id: \.self) { exerciseID in
                    group(exerciseID, of: workout)
                }
                Button {
                    sheet = .add
                } label: {
                    Label("添加一组", systemImage: "plus")
                }
                .buttonStyle(SecondaryButtonStyle())
                Button(role: .destructive) {
                    isConfirmingDelete = true
                } label: {
                    Label("删除训练", systemImage: "trash")
                        .foregroundStyle(Palette.red)
                        .frame(maxWidth: .infinity, minHeight: 46)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 16)
        }
        .sheet(item: $sheet) { kind in
            setForm(kind, workout: workout)
        }
        .alert("删除这次训练？", isPresented: $isConfirmingDelete) {
            Button("取消", role: .cancel) {}
            Button("删除训练", role: .destructive) {
                if perform({ try $0.delete(workout) }) { finishDeletion() }
            }
        } message: {
            Text(deletionExplanation(for: workout))
        }
    }

    private func muscleNames(of workout: Workout) -> some View {
        let groups = TrainingStats.muscleGroups(of: workout.workingSets.map(\.exerciseID))
        let names = { (muscles: [MuscleGroup]) in
            muscles.isEmpty ? "—" : muscles.map(\.displayName).joined(separator: "、")
        }
        return VStack(alignment: .leading, spacing: 8) {
            muscleRow("主要肌群", names(groups.primary))
            muscleRow("次要肌群", names(groups.secondary))
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }

    private func muscleRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(label).font(.subheadline).foregroundStyle(Palette.text2)
            Spacer(minLength: 12)
            Text(value).font(.subheadline.weight(.semibold)).foregroundStyle(Palette.text)
                .multilineTextAlignment(.trailing)
        }
        .accessibilityElement(children: .combine)
    }

    // MARK: 同步状态

    @ViewBuilder
    private func statusBanner(_ status: SyncStatus) -> some View {
        let style = status.style
        let (title, detail) =
            switch status {
            case .pending: ("已保存到手机 · 待同步", "联网后自动上传，可以继续查看和修改")
            case .failed:
                (
                    "同步失败 · 本地记录已保留",
                    FailureHint.detail(
                        state: tasks.first?.state, errorCode: tasks.first?.lastErrorCode)
                )
            case .synced: ("已同步", "后端已保存这次训练的当前版本")
            }
        HStack(spacing: 10) {
            Image(systemName: style.icon)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold))
                Text(detail).font(.footnote)
            }
            Spacer(minLength: 0)
            if status == .failed {
                Button {
                    Task { await uploads.retry(userID: userID) }
                } label: {
                    Label("重试", systemImage: "arrow.clockwise")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Palette.text)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 36)
                        .background(Capsule().fill(Palette.surface))
                }
            }
        }
        .foregroundStyle(style.tint)
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 16).fill(style.fill))
    }

    // MARK: 摘要与组

    private func group(_ exerciseID: String, of workout: Workout) -> some View {
        let sets = workout.orderedSets.filter { $0.exerciseID == exerciseID }
        let labels = SetNumbering.labels(isWarmup: sets.map(\.isWarmup))
        return VStack(alignment: .leading, spacing: 8) {
            Text(ExerciseName.of(exerciseID))
                .font(.headline)
                .foregroundStyle(Palette.text)
                .padding(.top, 6)
            ForEach(Array(sets.enumerated()), id: \.element.setID) { index, set in
                SetRecordRow(label: labels[index], set: set) { sheet = .edit(setID: set.setID) }
                if set.recordSource == .automatic, let metrics = set.repMetrics, !metrics.isEmpty {
                    WorkoutRepDetails(metrics: metrics)
                }
            }
        }
    }

    // MARK: 编辑

    @ViewBuilder
    private func setForm(_ kind: SetSheet, workout: Workout) -> some View {
        switch kind {
        case .add:
            // 和手动记录一致：新的一组沿用最后一组的动作和重量
            let last = workout.orderedSets.last.map {
                DraftSet(exerciseID: $0.exerciseID, reps: 0, weightGrams: $0.weightGrams)
            }
            SetFormView(title: "添加一组", initial: last, blankReps: true) { draft in
                perform { try $0.addSet(draft, to: workout) }
            }
        case .notes:
            WorkoutNotesForm(note: workout.note ?? "", effort: workout.effort) { note, effort in
                perform { try $0.updateNotes(of: workout, note: note, effort: effort) }
            }
        case .edit(let setID):
            if let set = workout.sets.first(where: { $0.setID == setID }) {
                let siblings = workout.orderedSets.filter { $0.exerciseID == set.exerciseID }
                let label = SetNumbering.labels(isWarmup: siblings.map(\.isWarmup))[
                    siblings.firstIndex { $0.setID == setID } ?? 0]
                let isLast = workout.sets.count == 1
                SetFormView(
                    title: "修正\(SetNumbering.phrase(label))",
                    initial: DraftSet(
                        id: set.setID, exerciseID: set.exerciseID, reps: set.finalRepCount,
                        weightGrams: set.weightGrams),
                    blankReps: false,
                    onDelete: {
                        // 删最后一组等于删整次训练，详情页随之退出
                        if perform({ try $0.deleteSet(set, of: workout) }), isLast {
                            finishDeletion()
                        }
                    },
                    deleteConfirmation: isLast
                        ? .init(
                            title: "删除最后一组？",
                            message: deletionExplanation(for: workout),
                            action: "删除训练")
                        : .init(
                            title: "删除这一组？", message: "本次训练的总组数和动作总次数会随之更新，其他组不变。",
                            action: "删除"),
                    onSave: { draft in
                        perform { try $0.updateSet(set, in: workout, to: draft) }
                    })
            }
        }
    }

    private func deletionExplanation(for workout: Workout) -> String {
        workout.origin == .watch
            ? "整次训练将从手机和后端删除，手表连接后也会删除。"
            : "整次训练将从手机和后端删除。"
    }

    private func finishDeletion() {
        inbox.sendPendingDeletions()
        dismiss()
    }

    /// 写入成功后马上触发上传；失败时给提示，改动已由 store 回滚
    @discardableResult
    private func perform(_ change: (WorkoutStore) throws -> Void) -> Bool {
        do {
            try change(WorkoutStore(context: modelContext, userID: userID))
            uploads.sync(userID: userID)
            return true
        } catch {
            logger.error("edit workout failed: user=\(userID), error=\(error)")
            errorMessage = "修改没有保存，请重试。（\(error.localizedDescription)）"
            return false
        }
    }
}

/// 组记录行：序号圆点、34 pt 次数、重量、来源与组时间、修正按钮（UI 规范第 4 节）
private struct SetRecordRow: View {
    let label: String
    let set: WorkoutSet
    let onEdit: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Text(label)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(set.isWarmup ? Palette.amber : Palette.text2)
                .frame(width: 28, height: 28)
                .background(Circle().fill(Palette.raised))
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text("\(set.finalRepCount)").font(.dataNumber).monospacedDigit()
                Text("次").font(.subheadline).foregroundStyle(Palette.text2)
            }
            .foregroundStyle(Palette.text)
            VStack(alignment: .leading, spacing: 2) {
                Text(set.weightGrams.map { "\(SetInput.weightText(grams: $0)) kg" } ?? "重量未填写")
                    .foregroundStyle(set.weightGrams == nil ? Palette.text2 : Palette.text)
                if let bpm = set.averageHeartRate { Text("本组平均心率 \(bpm) bpm").font(.footnote) }
                Text(source).font(.footnote).foregroundStyle(Palette.text2)
                if let span = timeSpan {
                    Text(span).font(.footnote).foregroundStyle(Palette.text2)
                }
            }
            Spacer(minLength: 0)
            Button(action: onEdit) {
                Image(systemName: "pencil")
                    .font(.body.weight(.semibold))
                    .foregroundStyle(Palette.text2)
                    .frame(width: 44, height: 44)
            }
            .accessibilityLabel("修正\(ExerciseName.of(set.exerciseID))\(SetNumbering.phrase(label))")
        }
        .padding(.leading, 16)
        .padding(.trailing, 6)
        .padding(.vertical, 10)
        .card()
    }

    private var source: String {
        switch set.recordSource {
        case .manual: "手动"
        case .automatic:
            set.estimatedRepCount.map { $0 != set.finalRepCount } == true
                ? "自动计次（已修正）· 估计 \(set.estimatedRepCount ?? 0) 次" : "自动计次"
        }
    }

    /// 组时间只存手机，手动记录的组没有
    private var timeSpan: String? {
        guard let start = set.setStartedAt else { return nil }
        guard let end = set.setEndedAt else { return HistoryFormat.time(start) }
        return "\(HistoryFormat.time(start)) – \(HistoryFormat.time(end))"
    }
}
