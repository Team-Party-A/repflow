import SwiftUI

/// 详情页的备注与主观强度，只存手机
struct WorkoutNotesCard: View {
    let note: String?
    let effort: Int?
    let onEdit: () -> Void

    var body: some View {
        Button(action: onEdit) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("主观强度").font(.subheadline).foregroundStyle(Palette.text2)
                    Spacer()
                    Text(effort.map { "\($0) / 10" } ?? "未填写")
                        .font(.subheadline.weight(.semibold)).monospacedDigit()
                        .foregroundStyle(effort == nil ? Palette.text2 : Palette.text)
                    Image(systemName: "pencil").foregroundStyle(Palette.text2)
                }
                Text(note ?? "添加训练备注")
                    .foregroundStyle(note == nil ? Palette.text2 : Palette.text)
                    .multilineTextAlignment(.leading)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .card()
        }
        .buttonStyle(.plain)
        .accessibilityHint("编辑备注与主观强度")
    }
}

struct WorkoutNotesForm: View {
    static let maxLength = 500

    @State var note: String
    @State var effort: Int?
    /// 返回是否保存成功；失败时留在表单里，免得丢掉写好的备注
    let onSave: (String, Int?) -> Bool

    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 5)) {
                        ForEach(1...10, id: \.self) { value in
                            Button {
                                effort = effort == value ? nil : value
                            } label: {
                                Text("\(value)").font(.body.weight(.semibold)).monospacedDigit()
                                    .foregroundStyle(effort == value ? Color.black : Palette.text)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .background(
                                        RoundedRectangle(cornerRadius: 10)
                                            .fill(effort == value ? Palette.volt : Palette.raised))
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("主观强度 \(value)")
                            .accessibilityAddTraits(effort == value ? .isSelected : [])
                        }
                    }
                } header: {
                    Text("主观强度")
                } footer: {
                    Text("1 最轻松，10 用尽全力。再点一次取消选择。")
                }
                .listRowBackground(Palette.surface)
                Section {
                    TextField("今天状态怎么样？", text: $note, axis: .vertical)
                        .lineLimit(5...12)
                } header: {
                    Text("备注")
                } footer: {
                    // 超出时只禁用保存、不截断：截断会打断中文输入法的组字
                    Text("\(note.count) / \(Self.maxLength)").monospacedDigit()
                        .foregroundStyle(note.count > Self.maxLength ? Palette.red : Palette.text2)
                }
                .listRowBackground(Palette.surface)
            }
            .scrollContentBackground(.hidden)
            .pageBackground()
            .navigationTitle("备注与主观强度")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if onSave(note, effort) { dismiss() }
                    }
                    .disabled(note.count > Self.maxLength)
                }
            }
        }
    }
}
