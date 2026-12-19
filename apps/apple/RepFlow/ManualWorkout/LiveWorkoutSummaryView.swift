import SwiftData
import SwiftUI

/// 完成训练后的总结：时长、总重量、动作数、组数、总次数，以及这次刷新的个人纪录
struct LiveWorkoutSummaryView: View {
    let userID: UUID
    let workout: Workout
    /// 已完成的组，「另存为模板」用
    let drafts: [DraftSet]
    let done: () -> Void

    @Environment(\.modelContext) private var context
    @EnvironmentObject private var templateSync: TemplateSync
    @Query private var workouts: [Workout]
    @State private var isNaming = false
    @State private var templateName = ""
    @State private var savedTemplate = false
    @State private var error: String?

    init(userID: UUID, workout: Workout, drafts: [DraftSet], done: @escaping () -> Void) {
        self.userID = userID
        self.workout = workout
        self.drafts = drafts
        self.done = done
        _workouts = Query(filter: WorkoutStore.owned(by: userID))
    }

    var body: some View {
        let summary = LiveWorkoutSummary(workout: workout)
        let records =
            WorkoutCardSummary.records(for: workouts, userID: userID)[workout.workoutID] ?? []
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("训练完成").font(.largeTitle.weight(.bold)).foregroundStyle(Palette.text)
                Text(WorkoutCardSummary.title(for: workout)).foregroundStyle(Palette.text2)
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                    stat("时长", "\(Int((summary.duration / 60).rounded())) 分钟")
                    stat("总重量", "\(SetInput.weightText(grams: summary.volumeGrams)) kg")
                    stat("动作", "\(summary.exerciseCount) 个")
                    stat("组数", "\(summary.setCount) 组")
                    stat("总次数", "\(summary.totalReps) 次")
                }
                if !records.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("个人纪录").font(.headline).foregroundStyle(Palette.text)
                        ForEach(records, id: \.self) { record in
                            Label(record.title, systemImage: "trophy.fill")
                                .foregroundStyle(Palette.text)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding().card()
                }
                Button {
                    templateName = WorkoutCardSummary.title(for: workout)
                    isNaming = true
                } label: {
                    Label(
                        savedTemplate ? "已另存为模板" : "另存为模板",
                        systemImage: savedTemplate ? "checkmark" : "square.and.arrow.down")
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(savedTemplate || drafts.isEmpty)
            }
            .padding(.horizontal, 20)
            .padding(.top, 8)
        }
        .pageBackground()
        .safeAreaInset(edge: .bottom) {
            Button("完成", action: done)
                .buttonStyle(PrimaryButtonStyle())
                .padding(.horizontal, 20).padding(.vertical, 12)
                .background(Palette.ground)
        }
        .navigationBarBackButtonHidden()
        .alert("另存为模板", isPresented: $isNaming) {
            TextField("模板名称", text: $templateName)
            Button("取消", role: .cancel) {}
            Button("保存", action: saveTemplate)
        }
        .alert(
            "模板保存失败", isPresented: Binding(get: { error != nil }, set: { if !$0 { error = nil } })
        ) {
            Button("好") {}
        } message: {
            Text(error ?? "")
        }
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.title3.weight(.semibold)).monospacedDigit()
                .foregroundStyle(Palette.text)
            Text(label).font(.caption).foregroundStyle(Palette.text2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding().card()
        .accessibilityElement(children: .combine)
    }

    private func saveTemplate() {
        let name = templateName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let template = TrainingTemplate(userID: userID, name: name)
        context.insert(template)
        template.replaceTargets(with: TemplateTarget.from(drafts), in: context)
        do {
            try context.save()
            templateSync.sync(userID: userID)
            savedTemplate = true
        } catch {
            context.rollback()
            self.error = error.localizedDescription
        }
    }
}
