import SwiftData
import SwiftUI
import UserNotifications
import os

private let logger = Logger(subsystem: "repflow", category: "manual-workout")

/// 手机端实时跟练：按动作分卡记组，做一组勾一组，勾完自动开始组间休息，练完给出总结。
/// 只有勾选过的组会保存；进行中的训练每次改动都写成本机草稿，App 被杀掉也能接着练。
struct ManualWorkoutView: View {
    let userID: UUID

    @Environment(\.modelContext) private var modelContext
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var uploads: UploadQueue
    @Query private var history: [Workout]
    @AppStorage private var restSeconds: Int
    @State private var live: LiveWorkout
    @State private var expanded: Set<UUID> = []
    @State private var setErrors: [UUID: String] = [:]
    @State private var scrollTarget: UUID?
    /// 各动作的上次成绩。单独缓存，免得每敲一个字都重扫一遍历史
    @State private var previous: [String: String] = [:]
    @State private var isPickingExercises = false
    @State private var isConfirmingDiscard = false
    @State private var isResolvingUnfinished = false
    @State private var saveError: String?
    @State private var saved: Workout?
    @FocusState private var focus: CellID?
    private let draftStore: LiveWorkoutDraftStore

    private struct CellID: Hashable {
        let setID: UUID
        let isWeight: Bool
    }

    init(userID: UUID, workout: LiveWorkout) {
        self.userID = userID
        draftStore = LiveWorkoutDraftStore(userID: userID)
        _live = State(initialValue: workout)
        _history = Query(filter: WorkoutStore.owned(by: userID), sort: WorkoutStore.newestFirst())
        _restSeconds = RestSetting.storage(userID: userID)
    }

    var body: some View {
        NavigationStack {
            if let saved {
                LiveWorkoutSummaryView(
                    userID: userID, workout: saved,
                    drafts: saved.workingSets.map {
                        DraftSet(
                            exerciseID: $0.exerciseID, reps: $0.finalRepCount,
                            weightGrams: $0.weightGrams)
                    }
                ) {
                    dismiss()
                }
            } else {
                ScrollViewReader { proxy in
                    session.onChange(of: scrollTarget) { _, setID in
                        guard let setID else { return }
                        withAnimation { proxy.scrollTo(setID, anchor: .center) }
                        scrollTarget = nil
                    }
                }
            }
        }
        .interactiveDismissDisabled(saved == nil && !live.isEmpty)
    }

    private var session: some View {
        List {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                HStack {
                    Label("训练时长", systemImage: "stopwatch").foregroundStyle(Palette.text2)
                    Spacer()
                    Text(Self.clock(context.date.timeIntervalSince(live.startedAt)))
                        .font(.title3.weight(.semibold)).monospacedDigit()
                        .foregroundStyle(Palette.text)
                }
            }
            .listRowBackground(Palette.surface)

            if live.isEmpty {
                Text("还没有动作，点右下角「添加动作」开始")
                    .font(.subheadline).foregroundStyle(Palette.text2)
                    .frame(maxWidth: .infinity, minHeight: 60)
                    .listRowBackground(Palette.surface)
            }
            ForEach($live.exercises) { $exercise in
                exerciseCard($exercise)
            }
        }
        .listStyle(.insetGrouped)
        .scrollContentBackground(.hidden)
        .pageBackground()
        .safeAreaInset(edge: .bottom) { bottomBar }
        .navigationTitle(live.totalCount == 0 ? "训练" : "\(live.doneCount) / \(live.totalCount) 组")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("放弃") {
                    if live.isEmpty { abandon() } else { isConfirmingDiscard = true }
                }
            }
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("完成") { focus = nil }
            }
        }
        .sheet(isPresented: $isPickingExercises) {
            ExerciseLibraryView { live.addExercises($0, history: history) }
        }
        .confirmationDialog(
            "放弃这次记录？", isPresented: $isConfirmingDiscard, titleVisibility: .visible
        ) {
            Button("放弃", role: .destructive) { abandon() }
        } message: {
            Text("已添加的 \(live.totalCount) 组不会保存。")
        }
        // 用 alert 而不是 confirmationDialog：新系统把后者显示成气泡，会藏起「继续训练」
        .alert(
            "\(live.doneCount) / \(live.totalCount) 组已完成", isPresented: $isResolvingUnfinished
        ) {
            Button("全部标为完成") { finish(resolving: .markAllDone) }
            Button("丢弃未完成的组", role: .destructive) { finish(resolving: .discardUnfinished) }
            Button("继续训练", role: .cancel) {}
        }
        .alert(
            "保存失败",
            isPresented: Binding(get: { saveError != nil }, set: { if !$0 { saveError = nil } })
        ) {
            Button("好") {}
        } message: {
            Text(saveError ?? "")
        }
        .onChange(of: live) { _, workout in
            do {
                try draftStore.save(workout)
            } catch {
                logger.error("save live workout draft failed: error=\(error)")
            }
        }
        .onChange(of: Set(live.exercises.map(\.exerciseID)), initial: true) { _, exerciseIDs in
            for id in exerciseIDs {
                previous[id] = LiveWorkout.previousText(live.previousSets(of: id, in: history))
            }
        }
        .onAppear {
            // 刚建好的训练也先落一份草稿，进页面后马上被杀掉也能提示继续
            try? draftStore.save(live)
        }
    }

    // MARK: 动作卡片

    @ViewBuilder
    private func exerciseCard(_ exercise: Binding<LiveExercise>) -> some View {
        let value = exercise.wrappedValue
        let isCollapsed = value.isFinished && !expanded.contains(value.id)
        Section {
            if isCollapsed {
                Button {
                    expanded.insert(value.id)
                } label: {
                    HStack(spacing: 4) {
                        ForEach(value.sets) { _ in
                            Capsule().fill(Palette.volt).frame(width: 16, height: 4)
                        }
                        Spacer()
                        Text("\(value.sets.count) 组已完成").font(.footnote)
                            .foregroundStyle(Palette.text2)
                        Image(systemName: "chevron.down").foregroundStyle(Palette.text2)
                    }
                }
                .accessibilityLabel(
                    "\(ExerciseName.of(value.exerciseID))，\(value.sets.count) 组已完成，展开")
            } else {
                HStack {
                    Text("组").frame(width: 36)
                    Text("重量 kg").frame(maxWidth: .infinity)
                    Text("次数").frame(maxWidth: .infinity)
                    Image(systemName: "checkmark").frame(width: 44)
                }
                .font(.caption).foregroundStyle(Palette.text2)
                let labels = SetNumbering.labels(isWarmup: value.sets.map(\.isWarmup))
                ForEach(Array(exercise.sets.enumerated()), id: \.element.id) { index, set in
                    setRow(set, label: labels[index])
                        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                            Button("删除", role: .destructive) {
                                live.deleteSet(set.wrappedValue.id)
                            }
                        }
                }
                Button {
                    live.addSet(to: value.id)
                } label: {
                    Label("添加一组", systemImage: "plus").font(.subheadline)
                }
                .foregroundStyle(Palette.text)
            }
        } header: {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(ExerciseName.of(value.exerciseID)).font(.headline)
                        .foregroundStyle(Palette.text)
                    if ExerciseCatalog.exercise(id: value.exerciseID)?.automaticCounter != nil {
                        Image(systemName: "applewatch").foregroundStyle(Palette.text2)
                            .accessibilityLabel("支持自动计次")
                    }
                    Spacer()
                    if value.isFinished && expanded.contains(value.id) {
                        Button("收起") { expanded.remove(value.id) }.font(.footnote)
                    }
                    Menu {
                        Button("删除动作", role: .destructive) { live.deleteExercise(value.id) }
                    } label: {
                        Image(systemName: "ellipsis").frame(width: 32, height: 32)
                    }
                    .accessibilityLabel("管理\(ExerciseName.of(value.exerciseID))")
                }
                if let text = previous[value.exerciseID] {
                    Text(text).font(.footnote).monospacedDigit().foregroundStyle(Palette.text2)
                }
            }
            .textCase(nil)
        }
        .listRowBackground(Palette.surface)
    }

    private func setRow(_ set: Binding<LiveSet>, label: String) -> some View {
        let value = set.wrappedValue
        let isCurrent = live.currentSetID == value.id
        let error = setErrors[value.id]
        let phrase = SetNumbering.phrase(label)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Button {
                    set.wrappedValue.isWarmup.toggle()
                } label: {
                    Text(label)
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(
                            isCurrent
                                ? Color.black : value.isWarmup ? Palette.amber : Palette.text2
                        )
                        .frame(width: 28, height: 28)
                        .background(Circle().fill(isCurrent ? Palette.volt : Palette.raised))
                        .frame(width: 36, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(phrase)
                .accessibilityHint(value.isWarmup ? "切换为正式组" : "切换为热身组")
                cell(
                    set.weightText,
                    placeholder: SetInput.weightText(grams: value.plannedWeightGrams),
                    id: CellID(setID: value.id, isWeight: true), invalid: weightInvalid(value))
                cell(
                    set.repsText, placeholder: value.plannedReps.map(String.init) ?? "",
                    id: CellID(setID: value.id, isWeight: false), invalid: repsInvalid(value))
                Button {
                    toggle(value.id)
                } label: {
                    Image(systemName: value.isDone ? "checkmark.circle.fill" : "circle")
                        .font(.title2)
                        .foregroundStyle(value.isDone ? Palette.volt : Palette.text2)
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(value.isDone ? "取消完成\(phrase)" : "完成\(phrase)")
            }
            if let error {
                Text(error).font(.footnote).foregroundStyle(Palette.red)
            }
        }
        .opacity(value.isDone ? 0.6 : 1)
        .onChange(of: value.repsText) { setErrors[value.id] = nil }
        .onChange(of: value.weightText) { setErrors[value.id] = nil }
    }

    private func cell(_ text: Binding<String>, placeholder: String, id: CellID, invalid: Bool)
        -> some View
    {
        TextField(placeholder, text: text)
            .keyboardType(id.isWeight ? .decimalPad : .numberPad)
            .multilineTextAlignment(.center)
            .font(.body.weight(.semibold)).monospacedDigit()
            .foregroundStyle(Palette.text)
            .focused($focus, equals: id)
            .frame(maxWidth: .infinity, minHeight: 40)
            .background(RoundedRectangle(cornerRadius: 10).fill(Palette.raised))
            .overlay {
                if invalid {
                    RoundedRectangle(cornerRadius: 10).stroke(Palette.red, lineWidth: 1.5)
                }
            }
            .accessibilityLabel(id.isWeight ? "重量" : "次数")
    }

    /// 只标红填了但不合法的格子；空着的次数在勾选时才提示，免得新加的一组一出来就是红的
    private func repsInvalid(_ set: LiveSet) -> Bool {
        !set.repsText.isEmpty && (try? SetInput.reps(from: set.repsText)) == nil
            || setErrors[set.id] == SetInput.ValidationError.invalidReps.message
    }

    private func weightInvalid(_ set: LiveSet) -> Bool {
        !set.weightText.isEmpty && (try? SetInput.weightGrams(from: set.weightText)) == nil
    }

    // MARK: 底部：休息浮层与主操作

    private var bottomBar: some View {
        VStack(spacing: 10) {
            if let rest = live.rest {
                RestBanner(
                    rest: rest,
                    adjust: { seconds in
                        live.rest?.adjust(by: seconds, now: Date())
                        if let rest = live.rest { RestAlerts.schedule(at: rest.endsAt) }
                    },
                    finish: {
                        live.rest = nil
                        RestAlerts.cancel()
                    })
            }
            HStack(spacing: 12) {
                Button(action: requestFinish) {
                    Label("完成训练", systemImage: "checkmark")
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(live.doneCount == 0)
                Button {
                    isPickingExercises = true
                } label: {
                    Label("添加动作", systemImage: "plus")
                        .font(.body.weight(.semibold))
                        .padding(.horizontal, 16)
                        .frame(minHeight: 52)
                        .foregroundStyle(Palette.text)
                        .background(Capsule().fill(Palette.raised))
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
        .background(Palette.ground)
    }

    // MARK: 操作

    private func toggle(_ setID: UUID) {
        do throws(SetInput.ValidationError) {
            focus = nil
            if try live.toggle(setID) {
                live.startRest(seconds: restSeconds)
                if let rest = live.rest { RestAlerts.schedule(at: rest.endsAt) }
                collapseFinishedExercises()
            }
        } catch {
            setErrors[setID] = error.message
        }
    }

    private func collapseFinishedExercises() {
        for exercise in live.exercises where exercise.isFinished { expanded.remove(exercise.id) }
    }

    private func requestFinish() {
        focus = nil
        // 先校验再问怎么处理未完成的组，免得丢弃之后才发现保存不了
        guard validCompletedSets() != nil else { return }
        if live.doneCount < live.totalCount {
            isResolvingUnfinished = true
        } else {
            save()
        }
    }

    private func finish(resolving choice: LiveWorkout.UnfinishedChoice) {
        do throws(SetInput.ValidationError) {
            try live.resolveUnfinished(choice)
            save()
        } catch {
            saveError = "有一组的输入不合法，没法全部标为完成：\(error.message)"
        }
    }

    /// 已勾选的组有不合法的就返回 nil，并展开卡片、滚到那一行显示原因；草稿保持不变
    private func validCompletedSets() -> [WorkoutSet]? {
        do throws(LiveWorkout.InvalidSet) {
            return try live.completedSets()
        } catch {
            expanded.insert(error.exerciseID)
            setErrors[error.setID] = error.reason.message
            scrollTarget = error.setID
            return nil
        }
    }

    private func save() {
        guard let sets = validCompletedSets(), !sets.isEmpty else { return }
        do {
            // 点「完成训练」就是真实的结束时刻；周目标和趋势时长都按 endedAt - startedAt 统计
            saved = try WorkoutStore(context: modelContext, userID: userID).create(
                startedAt: live.startedAt, endedAt: Date(),
                timeZone: TimeZone.current.identifier, origin: .phone, sets: sets)
            draftStore.clear()
            RestAlerts.cancel()
            uploads.sync(userID: userID)
        } catch {
            logger.error("save manual workout failed: sets=\(sets.count), error=\(error)")
            saveError = "训练没有保存，请重试。（\(error.localizedDescription)）"
        }
    }

    private func abandon() {
        draftStore.clear()
        RestAlerts.cancel()
        dismiss()
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        let hours = total / 3600
        let rest = String(format: "%02d:%02d", total / 60 % 60, total % 60)
        return hours > 0 ? "\(hours):\(rest)" : rest
    }
}

/// 组间休息浮层：剩余时间、−15 秒 / +15 秒 / 跳过。倒计时走完时在前台震动
private struct RestBanner: View {
    let rest: RestTimer
    let adjust: (TimeInterval) -> Void
    let finish: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { context in
            let remaining = rest.remaining(at: context.date)
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 0) {
                    Text("组间休息").font(.caption).foregroundStyle(Palette.text2)
                    Text(ManualWorkoutView.clock(remaining.rounded(.up)))
                        .font(.title2.weight(.bold)).monospacedDigit()
                        .foregroundStyle(Palette.text)
                }
                Spacer()
                pill("−15 秒") { adjust(-RestTimer.step) }
                pill("+15 秒") { adjust(RestTimer.step) }
                pill("跳过", action: finish)
            }
            .onChange(of: remaining <= 0, initial: true) { _, ended in
                guard ended else { return }
                UINotificationFeedbackGenerator().notificationOccurred(.success)
                finish()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .card(radius: 16)
    }

    private func pill(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.footnote.weight(.semibold)).foregroundStyle(Palette.text)
                .padding(.horizontal, 10).frame(minHeight: 36)
                .background(Capsule().fill(Palette.raised))
        }
    }
}

/// 休息结束的本地通知。App 在前台时系统不展示通知，由浮层震动；用户拒绝通知权限也不影响计时
enum RestAlerts {
    private static let identifier = "repflow.rest-timer"

    static func schedule(at endsAt: Date) {
        let center = UNUserNotificationCenter.current()
        center.removePendingNotificationRequests(withIdentifiers: [identifier])
        let interval = endsAt.timeIntervalSinceNow
        guard interval > 0 else { return }
        Task {
            // 只有第一次会弹系统授权框，之后直接返回已有结果
            let granted =
                (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
            guard granted else { return }
            let content = UNMutableNotificationContent()
            content.title = "休息结束"
            content.body = "开始下一组吧"
            content.sound = .default
            let trigger = UNTimeIntervalNotificationTrigger(
                timeInterval: max(1, endsAt.timeIntervalSinceNow), repeats: false)
            do {
                try await center.add(
                    UNNotificationRequest(
                        identifier: identifier, content: content, trigger: trigger))
            } catch {
                logger.error("schedule rest notification failed: error=\(error)")
            }
        }
    }

    static func cancel() {
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: [
            identifier
        ])
    }
}

/// 「我的」页的组间休息默认时长，按账号存
struct RestSetting: View {
    @AppStorage private var seconds: Int

    static func storage(userID: UUID) -> AppStorage<Int> {
        AppStorage(wrappedValue: 90, "restSeconds.\(userID.uuidString)")
    }

    init(userID: UUID) {
        _seconds = Self.storage(userID: userID)
    }

    var body: some View {
        Stepper("组间休息 \(seconds) 秒", value: $seconds, in: 15...600, step: 15)
            .padding().card()
    }
}
