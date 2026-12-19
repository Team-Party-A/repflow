import SwiftUI

/// 跟练页的动作库：按中文名搜索、按肌群筛选，多选后一次加入
struct ExerciseLibraryView: View {
    let onAdd: ([String]) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @State private var muscle: MuscleGroup?
    /// 按点选顺序加入，和用户的预期一致
    @State private var selected: [String] = []

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack {
                            chip("全部", isOn: muscle == nil) { muscle = nil }
                            ForEach(MuscleGroup.allCases) { group in
                                chip(group.displayName, isOn: muscle == group) { muscle = group }
                            }
                        }
                    }
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                }
                Section {
                    ForEach(Self.filter(query: query, muscle: muscle)) { exercise in
                        row(exercise)
                    }
                }
            }
            .searchable(
                text: $query, placement: .navigationBarDrawer(displayMode: .always), prompt: "搜索动作"
            )
            .navigationTitle("添加动作")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(selected.isEmpty ? "加入" : "加入（\(selected.count)）") {
                        onAdd(selected)
                        dismiss()
                    }
                    .disabled(selected.isEmpty)
                }
            }
        }
    }

    /// 名称包含搜索词，且主要或次要肌群里有选中的肌群
    static func filter(query: String, muscle: MuscleGroup?) -> [Exercise] {
        let keyword = query.trimmingCharacters(in: .whitespaces)
        return ExerciseCatalog.all.filter { exercise in
            (keyword.isEmpty || exercise.displayName.localizedCaseInsensitiveContains(keyword))
                && (muscle.map {
                    exercise.primaryMuscles.contains($0) || exercise.secondaryMuscles.contains($0)
                } ?? true)
        }
    }

    private func row(_ exercise: Exercise) -> some View {
        let isSelected = selected.contains(exercise.id)
        return Button {
            if isSelected {
                selected.removeAll { $0 == exercise.id }
            } else {
                selected.append(exercise.id)
            }
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(exercise.displayName).foregroundStyle(Palette.text)
                    Text(exercise.primaryMuscles.map(\.displayName).joined(separator: "、"))
                        .font(.caption).foregroundStyle(Palette.text2)
                }
                if exercise.automaticCounter != nil {
                    Image(systemName: "applewatch").foregroundStyle(Palette.text2)
                        .accessibilityLabel("支持自动计次")
                }
                Spacer()
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .foregroundStyle(isSelected ? Palette.text : Palette.text2)
            }
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private func chip(_ title: String, isOn: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(.subheadline.weight(.semibold))
                .padding(.horizontal, 14).frame(minHeight: 34)
                .foregroundStyle(isOn ? Palette.ground : Palette.text)
                .background(Capsule().fill(isOn ? Palette.text : Palette.raised))
        }
        .buttonStyle(.borderless)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}
