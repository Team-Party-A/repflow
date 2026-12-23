import SwiftUI

struct ContentView: View {
    @ObservedObject private var training = TrainingOutbox.shared.training
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var transfer: RecordingTransfer
    @StateObject private var health = WorkoutHealth()
    @StateObject private var sampling = RepSampling()
    @State private var exerciseID = ""
    @State private var trialCounting = false
    @State private var weightText = ""
    @State private var weightError: String?
    @State private var editingWeight = false
    @State private var confirmDiscard = false
    @State private var confirmEnd = false

    init(transfer: RecordingTransfer = .shared) { self.transfer = transfer }

    private var automaticSetActive: Bool {
        training.phase == .active && training.current?.candidate?.automaticCurl == true
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 12) {
                    if !training.errorMessage.isEmpty {
                        Label(training.errorMessage, systemImage: "exclamationmark.triangle")
                            .font(.footnote).foregroundStyle(Color("red"))
                    }
                    if !training.storageReady {
                        action("重试读取", icon: "arrow.clockwise", primary: true) { training.reload() }
                    } else {
                        if let notice = health.notice { Text(notice).font(.footnote) }
                        if let rest = training.current?.rest {
                            RestView(
                                rest: rest, bpm: health.bpm, adjust: training.adjustRest,
                                skip: training.clearRest)
                            endWorkoutButton
                        } else {
                            phaseContent
                        }
                        if training.snapshot.workouts.contains(where: { !$0.readyMessages.isEmpty })
                        {
                            Button("重试传到手机") { TrainingOutbox.shared.check(force: true) }
                        }
                    }
                }
                .padding(.horizontal, 8).padding(.bottom, 16)
            }
            // 开组前可能已滚到重量输入区，计次时从组号开始显示。
            .id(automaticSetActive)
            .background(Color("ground"))
            .foregroundStyle(Color("text"))
            .navigationTitle(automaticSetActive ? "" : "RepFlow")
            .onAppear {
                if exerciseID.isEmpty { exerciseID = training.current?.sets.last?.exerciseID ?? "" }
            }
            .onChange(of: training.current?.id) { _, id in
                if id == nil { health.discard() }
            }
            .onChange(of: training.current?.candidate?.id) { _, id in
                if sampling.setID != nil && id != sampling.setID { sampling.cancel() }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { TrainingOutbox.shared.check(force: true) }
            }
            .confirmationDialog("放弃本组？已保存的组会保留。", isPresented: $confirmDiscard) {
                Button("放弃本组", role: .destructive) { training.discardSet() }
                Button("保留本组", role: .cancel) {}
            }
            .confirmationDialog(
                training.current?.candidate == nil ? "结束本次训练？" : "本组尚未保存",
                isPresented: $confirmEnd
            ) {
                if training.current?.candidate != nil {
                    Button("放弃本组并结束训练", role: .destructive) {
                        finishWorkout(discardCandidate: true)
                    }
                    Button(training.phase == .active ? "继续本组" : "返回核对", role: .cancel) {}
                } else {
                    Button("结束训练") { finishWorkout(discardCandidate: false) }
                    Button("继续训练", role: .cancel) {}
                }
            } message: {
                Text("已确认的组会保留在手表。")
            }
        }
    }

    private func weightLabel(_ load: ExerciseLoad) -> String {
        switch load {
        case .perDumbbell: "单只哑铃重量（kg）"
        case .barbellTotal: "含杠总重（kg）"
        case .stackWeight: "器械标示配重（kg）"
        case .addedToBodyweight: "额外负重（kg）"
        }
    }

    private func weightButton(_ change: WeightAdjustment) -> some View {
        let next = change.applying(to: weightText)
        let title = change == .increase ? "增加 0.5 千克" : (next == "" ? "清空重量" : "减少 0.5 千克")
        return action(
            title, icon: change == .increase ? "plus" : "minus",
            enabled: next != nil, symbolOnly: true
        ) {
            // 长按可能复用同一个回调，每次都要从最新重量继续调整。
            if let updated = change.applying(to: weightText) { weightText = updated }
        }
        .frame(width: 40)
        .buttonRepeatBehavior(.enabled)
    }

    @ViewBuilder private var phaseContent: some View {
        switch training.phase {
        case .choose, .rest:
            if training.phase == .rest, let workout = training.current {
                Label("组间 · 已保存 \(workout.sets.count) 组", systemImage: "checkmark.circle")
                if let last = workout.sets.last?.message {
                    Text(last.delivery.label).font(.footnote)
                }
                Text("动作总次数 \(workout.totalReps)").font(.footnote)
            }
            NavigationLink {
                List { ExerciseChoices(selection: $exerciseID, dismissOnPick: true) }
                    .navigationTitle("动作")
            } label: {
                LabeledContent("动作") {
                    Text(ExerciseCatalog.exercise(id: exerciseID)?.displayName ?? "请选择动作")
                }
            }
            if selectedCounter?.isTrial == true, training.current?.sets.isEmpty != false {
                Toggle("试用自动计次", isOn: $trialCounting).font(.footnote)
            }
            let mode = selectedCounter.flatMap {
                $0.isTrial && !isTrialCountingEnabled ? nil : $0
            }
            if let exercise = ExerciseCatalog.exercise(id: exerciseID) {
                if mode == nil { localNotice }
                VStack(alignment: .leading) {
                    Text(weightLabel(exercise.load)).font(.footnote)
                    HStack(spacing: 4) {
                        weightButton(.decrease)
                        Button {
                            editingWeight = true
                        } label: {
                            Text(weightText.isEmpty ? "可选" : weightText)
                                .lineLimit(1).minimumScaleFactor(0.5).monospacedDigit()
                                .foregroundStyle(Color(weightText.isEmpty ? "text2" : "text"))
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(Color("raised"), in: RoundedRectangle(cornerRadius: 10))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(weightLabel(exercise.load))
                        .accessibilityValue(weightText.isEmpty ? "未填写" : weightText)
                        .sheet(isPresented: $editingWeight) {
                            ScrollView {
                                Text(weightLabel(exercise.load)).font(.footnote)
                                TextField("重量（可不填）", text: $weightText)
                                Button("完成") { editingWeight = false }
                                Button("清空重量") {
                                    weightText = ""
                                    editingWeight = false
                                }
                            }
                        }
                        weightButton(.increase)
                    }
                    if let weightError {
                        Text(weightError).font(.footnote).foregroundStyle(Color("red"))
                    }
                }
                .onChange(of: weightText) { _, _ in weightError = nil }
                .onChange(of: exerciseID) { _, _ in
                    weightText = ""
                    weightError = nil
                    trialCounting = false
                }
            }
            action(
                "开始第 \(training.currentSetNumber) 组", icon: "play.fill",
                primary: true, enabled: ExerciseCatalog.exercise(id: exerciseID) != nil
            ) {
                guard training.current?.candidate == nil else { return }
                let grams: Int?
                do throws(SetInput.ValidationError) {
                    grams = try SetInput.weightGrams(from: weightText)
                } catch {
                    weightError = error.message
                    return
                }
                training.startSet(
                    exerciseID: exerciseID, automaticCurl: mode != nil, weightGrams: grams)
                if let workout = training.current, workout.candidate != nil {
                    weightText = ""
                    weightError = nil
                    health.start(workout)
                }
                if let mode, let candidate = training.current?.candidate,
                    candidate.automaticCurl == true
                {
                    sampling.start(candidate.id, mode: mode)
                }
            }
            if let mode, mode.isTrial {
                Label(
                    mode.usesRelatedExerciseData
                        ? "相近动作规则 · 请核对次数" : "试用估计 · 请核对次数",
                    systemImage: "applewatch"
                ).font(.footnote)
            } else if mode != nil {
                Label("自动计次 · 核对保存后同步到手机", systemImage: "applewatch")
                    .font(.footnote)
            }
            if training.phase == .rest { endWorkoutButton }
            if training.phase == .choose {
                NavigationLink("设置") {
                    List { NavigationLink("演示回放") { ReplayView() } }.navigationTitle("设置")
                }
                NavigationLink("已保存训练（\(training.snapshot.workouts.count)）") {
                    List(training.snapshot.workouts.reversed()) { workout in
                        NavigationLink {
                            SavedWorkoutDetail(training: training, workoutID: workout.id)
                        } label: {
                            VStack(alignment: .leading) {
                                Text(workout.startedAt, style: .date)
                                Text("\(workout.sets.count) 组 · \(workout.totalReps) 次")
                            }
                        }
                    }.navigationTitle("已保存训练")
                }
                NavigationLink("传感器录制") { RecordingView(transfer: transfer) }
            }
        case .active:
            if let candidate = training.current?.candidate {
                VStack(spacing: automaticSetActive ? 6 : 12) {
                    let name = exerciseName(candidate.exerciseID)
                    Text(automaticSetActive ? "\(name) · 第 \(training.currentSetNumber) 组" : name)
                        .font(.headline).lineLimit(1).minimumScaleFactor(0.65)
                    if let bpm = health.bpm {
                        HStack {
                            Label("\(bpm) bpm", systemImage: "heart.fill").foregroundStyle(.pink)
                            if let kcal = health.kcal { Text("\(kcal) kcal") }
                        }.font(.footnote).monospacedDigit().minimumScaleFactor(0.8)
                    }
                    if automaticSetActive {
                        automaticControls(candidate)
                    } else {
                        Text("第 \(training.currentSetNumber) 组 · 手动训练").font(.footnote)
                        Text("\(candidate.reps) 次").font(.system(size: 54, weight: .heavy))
                            .fontWidth(.compressed).monospacedDigit()
                        repAdjustments(candidate)
                        HStack {
                            Text("已用时间")
                            Text(candidate.startedAt, style: .timer).monospacedDigit()
                        }.font(.footnote)
                        action("结束本组", icon: "stop.fill") { training.endSet() }
                    }
                }
                endWorkoutButton
            }
        case .review:
            if let candidate = training.current?.candidate {
                Text(exerciseName(candidate.exerciseID)).font(.headline)
                Label(
                    candidate.frozenEstimate == nil ? "待核对 · 手动次数" : "待核对 · 自动计次",
                    systemImage: "pencil"
                )
                .font(.footnote).foregroundStyle(Color("amber"))
                if let metrics = candidate.repMetrics, !metrics.isEmpty {
                    WatchRepAnalysis(metrics: metrics)
                }
                Text("\(candidate.reps) 次").font(.system(size: 48, weight: .heavy))
                    .fontWidth(.compressed).monospacedDigit().minimumScaleFactor(0.6).lineLimit(1)
                    .accessibilityLabel("最终次数 \(candidate.reps) 次")
                repAdjustments(candidate)
                if let estimate = candidate.frozenEstimate {
                    Text("原估计 \(estimate) 次").font(.footnote)
                    if let reason = candidate.interruption {
                        Text(reason).foregroundStyle(Color("amber"))
                    }
                }
                if candidate.reps == 0 {
                    Text("至少填写 1 次，或放弃本组")
                        .font(.footnote).foregroundStyle(Color("text2"))
                }
                action("确认并保存", icon: "checkmark", primary: true, enabled: candidate.reps > 0) {
                    let vitals = candidate.endedAt.map {
                        health.readings.summary(from: candidate.startedAt, through: $0)
                    }
                    training.saveSet(vitals: vitals)

                }
                Button("放弃本组", role: .destructive) { confirmDiscard = true }
                    .foregroundStyle(Color("red")).buttonStyle(.plain).frame(minHeight: 44)
                endWorkoutButton
            }
        case .summary:
            if let workout = training.current {
                WorkoutSummary(workout: workout)
                action("开始新训练", icon: "play.fill", primary: true) { training.prepareNewWorkout() }
                NavigationLink("传感器录制") { RecordingView(transfer: transfer) }
            }
        }
    }

    private func repAdjustments(_ candidate: ManualTrainingSet) -> some View {
        HStack(spacing: 16) {
            action("减 1 次", icon: "minus", enabled: candidate.reps > 0, symbolOnly: true) {
                training.adjustReps(by: -1)
            }
            action("加 1 次", icon: "plus", enabled: candidate.reps < 9999, symbolOnly: true) {
                training.adjustReps(by: 1)
            }
        }
    }

    @ViewBuilder private func automaticControls(_ candidate: ManualTrainingSet) -> some View {
        if sampling.setID != candidate.id {
            Text("采样会话已中断，请放弃本组后重新开始。")
            Button("放弃本组", role: .destructive) { confirmDiscard = true }
        } else {
            switch sampling.phase {
            case .idle, .preparing:
                Text("正在准备运动采样，请先保持静止。")
                Button("取消本组") { confirmDiscard = true }
            case .counting:
                HStack(spacing: 6) {
                    Text("估计次数").font(.footnote).foregroundStyle(Color("text2"))
                        .fixedSize()
                    Text("\(sampling.count) 次").font(.system(size: 40, weight: .heavy))
                        .monospacedDigit().lineLimit(1).minimumScaleFactor(0.4)
                }
                action("结束本组", icon: "stop.fill") {
                    sampling.stop()
                    if case .stopped(let end) = sampling.phase {
                        training.freezeAutomaticCount(
                            setID: candidate.id, estimate: sampling.count, at: end,
                            metrics: sampling.metrics)
                    }
                }
            case .stopped(let end):
                Button("重试进入核对") {
                    training.freezeAutomaticCount(
                        setID: candidate.id, estimate: sampling.count, at: end,
                        metrics: sampling.metrics)
                }
            case .interrupted(let reason, let end):
                Label(reason, systemImage: "exclamationmark.triangle").foregroundStyle(
                    Color("amber"))
                if sampling.hasSample {
                    Text("中断前估计 \(sampling.count) 次")
                    action("核对已记录次数", icon: "pencil") {
                        training.freezeAutomaticCount(
                            setID: candidate.id, estimate: sampling.count, at: end,
                            interruption: reason, metrics: sampling.metrics)
                    }
                }
                Button("放弃本组", role: .destructive) { confirmDiscard = true }
            }
        }
    }

    private func finishWorkout(discardCandidate: Bool) {
        guard let workout = training.current else { return }
        let end = Date()
        training.finishWorkout(
            discardCandidate: discardCandidate, at: end,
            vitals: health.summary(from: workout.startedAt, through: end))
        if training.current?.endedAt == end {
            if workout.sets.isEmpty { health.discard() } else { health.finish(at: end) }
        }
    }

    private var selectedCounter: AutomaticRepExercise? {
        ExerciseCatalog.exercise(id: exerciseID)?.automaticCounter
    }

    private var isTrialCountingEnabled: Bool {
        if let first = training.current?.sets.first { return first.message != nil }
        return trialCounting
    }

    private var localNotice: some View {
        VStack(spacing: 3) {
            Text(selectedCounter == nil ? "仅手动 · 仅保存在手表" : "手动记录 · 仅保存在手表")
                .fontWeight(.semibold)
            Text("需要同步请在手机手动记录").foregroundStyle(Color("text2"))
        }
        .font(.footnote).multilineTextAlignment(.center).fixedSize(
            horizontal: false, vertical: true)
    }

    private var endWorkoutButton: some View {
        Button("结束训练") { confirmEnd = true }
            .buttonStyle(.plain).foregroundStyle(Color("text2")).frame(minHeight: 44)
    }

    private func action(
        _ title: String, icon: String, primary: Bool = false, enabled: Bool = true,
        symbolOnly: Bool = false, perform: @escaping () -> Void
    ) -> some View {
        Button(action: perform) {
            Group {
                if symbolOnly { Image(systemName: icon) } else { Label(title, systemImage: icon) }
            }
            .font(.body.weight(.semibold))
            .frame(maxWidth: .infinity, minHeight: 44)
            .padding(.horizontal, 4)
            .background(primary ? Color("volt") : Color("raised"), in: Capsule())
            .foregroundStyle(primary ? Color.black : Color("text"))
        }
        .buttonStyle(.plain).accessibilityLabel(title).disabled(!enabled).opacity(enabled ? 1 : 0.4)
    }
}

enum WeightAdjustment {
    case increase, decrease

    // nil 表示该方向不可调整；空字符串表示从明确的 0 kg 退回未填写。
    func applying(to text: String) -> String? {
        let grams: Int?
        do {
            grams = try SetInput.weightGrams(from: text)
        } catch {
            return nil
        }
        switch self {
        case .increase:
            let current = grams ?? 0
            guard current < SetInput.maxWeightGrams else { return nil }
            return SetInput.weightText(grams: min(current + 500, SetInput.maxWeightGrams))
        case .decrease:
            guard let grams else { return nil }
            return grams == 0 ? "" : SetInput.weightText(grams: max(0, grams - 500))
        }
    }
}

private func exerciseName(_ id: String) -> String {
    ExerciseCatalog.exercise(id: id)?.displayName ?? "未知动作（\(id)），请更新 App"
}

private struct SavedWorkoutDetail: View {
    @ObservedObject var training: ManualTraining
    let workoutID: UUID

    var body: some View {
        if let workout = training.snapshot.workouts.first(where: { $0.id == workoutID }) {
            ScrollView { WorkoutSummary(workout: workout).padding(8) }
        } else {
            Text("这次训练已在手机删除。")
        }
    }
}

private struct WorkoutSummary: View {
    let workout: ManualWorkout

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("训练结束").font(.headline)
            Text(workout.startedAt, style: .date).font(.footnote)
            Text("\(workout.sets.count) 组 · \(workout.totalReps) 次").font(.title3.bold())
            Label(workout.endMessage?.delivery.label ?? "仅保存在手表，不发送到手机", systemImage: "applewatch")
                .font(.footnote)
            if workout.sets.isEmpty { Text("本次没有保存任何组。").font(.footnote) }
            ForEach(Array(workout.sets.enumerated()), id: \.element.id) { index, set in
                VStack(alignment: .leading, spacing: 4) {
                    Text("第 \(index + 1) 组 · \(exerciseName(set.exerciseID))")
                    Text("\(set.reps) 次").font(.headline)
                    if let grams = set.weightGrams {
                        Text("\(SetInput.weightText(grams: grams)) kg")
                    }
                    Text(set.message?.delivery.label ?? "手动").font(.footnote)
                }.frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8).background(Color("surface"), in: RoundedRectangle(cornerRadius: 12))
            }
        }.foregroundStyle(Color("text"))
    }
}

#Preview { ContentView() }
