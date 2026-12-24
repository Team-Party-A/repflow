import SwiftData
import SwiftUI

/// 「我的」页：当前账号、同步状态、开发者选项与退出登录
struct SettingsView: View {
    let account: Account
    @ObservedObject var transfer: RecordingTransfer

    @EnvironmentObject private var accounts: AccountStore
    @EnvironmentObject private var uploads: UploadQueue
    @Environment(\.colorScheme) private var colorScheme
    @Query private var workouts: [Workout]
    @Query private var tasks: [UploadTask]
    @State private var isConfirmingLogout = false

    init(account: Account, transfer: RecordingTransfer = .shared) {
        self.account = account
        self.transfer = transfer
        _workouts = Query(filter: WorkoutStore.owned(by: account.userID))
        _tasks = Query(filter: WorkoutStore.uploadTasks(of: account.userID))
    }

    /// 一条训练最多一个任务，所以任务数就是待同步的训练数加上没发出去的删除
    private var unsyncedCount: Int { tasks.count }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    SyncBanner(userID: account.userID)
                    HStack(spacing: 14) {
                        Text(account.username.prefix(1).uppercased())
                            .font(.title2.weight(.bold))
                            .foregroundStyle(Palette.volt)
                            .frame(width: 52, height: 52)
                            .background(
                                Circle().fill(colorScheme == .light ? Palette.text : Palette.raised)
                            )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(account.username)
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(Palette.text)
                            Text("已登录 · 本机 \(workouts.count) 次训练")
                                .font(.footnote)
                                .foregroundStyle(Palette.text2)
                        }
                        Spacer()
                    }
                    .padding(16)
                    .card()

                    WeeklyGoalSetting(userID: account.userID)
                    RestSetting(userID: account.userID)
                    Text("同步")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Palette.text2)
                        .padding(.leading, 4)
                    HStack {
                        Text("待上传").foregroundStyle(Palette.text)
                        Spacer()
                        Text(unsyncedCount > 0 ? "\(unsyncedCount) 条" : "无")
                            .foregroundStyle(Palette.text2)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 14)
                    .card()
                    if unsyncedCount > 0 && !accounts.isSessionExpired {
                        Button {
                            Task { await uploads.retry(userID: account.userID) }
                        } label: {
                            Label("立即上传", systemImage: "arrow.clockwise")
                        }
                        .buttonStyle(SecondaryButtonStyle())
                    }

                    Text("AI 助手")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Palette.text2)
                        .padding(.leading, 4)
                    NavigationLink {
                        MCPGuideView(username: account.username)
                    } label: {
                        HStack {
                            Label("接入 AI 助手（MCP）", systemImage: "sparkles")
                                .foregroundStyle(Palette.text)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Palette.text2)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .card()
                    }

                    Text("账号安全")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Palette.text2)
                        .padding(.leading, 4)
                    NavigationLink {
                        ChangePasswordView()
                    } label: {
                        HStack {
                            Label("修改密码", systemImage: "key")
                                .foregroundStyle(Palette.text)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Palette.text2)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .card()
                    }

                    Text("开发者选项")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(Palette.text2)
                        .padding(.leading, 4)
                    NavigationLink {
                        ContentView(transfer: transfer)
                    } label: {
                        HStack {
                            Label("录制文件", systemImage: "waveform")
                                .foregroundStyle(Palette.text)
                            Spacer()
                            Text("\(transfer.files.count) 个")
                                .foregroundStyle(Palette.text2)
                            Image(systemName: "chevron.right")
                                .font(.footnote.weight(.semibold))
                                .foregroundStyle(Palette.text2)
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 14)
                        .card()
                    }

                    Text("训练记录按账号分开保存在本机。退出登录不会删除记录，再次登录同一账号后，未上传的记录会继续上传。")
                        .font(.footnote)
                        .foregroundStyle(Palette.text2)
                        .padding(.horizontal, 4)

                    Button("退出登录", role: .destructive) { isConfirmingLogout = true }
                        .font(.body.weight(.semibold))
                        .foregroundStyle(Palette.red)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .padding(.horizontal, 20)
            }
            .pageBackground()
            .navigationTitle("我的")
            .alert(logoutTitle, isPresented: $isConfirmingLogout) {
                Button("取消", role: .cancel) {}
                Button("退出登录", role: .destructive) { Task { await accounts.logout() } }
            } message: {
                Text(
                    unsyncedCount > 0
                        ? "记录会保留在本机，重新登录 \(account.username) 后继续上传。"
                        : "本机记录会保留，重新登录后可以继续查看。")
            }
        }
    }

    private var logoutTitle: String {
        AccountStore.logoutConfirmationTitle(unsyncedCount: unsyncedCount)
    }
}

/// 修改密码页：校验旧密码与新密码规则，成功后保留当前设备登录并撤销其他设备会话。
private struct ChangePasswordView: View {
    @EnvironmentObject private var accounts: AccountStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: PasswordField?
    @State private var currentPassword = ""
    @State private var newPassword = ""
    @State private var confirmPassword = ""
    @State private var errorMessage: String?
    @State private var isSubmitting = false
    @State private var didSucceed = false

    private enum PasswordField: Hashable {
        case current
        case new
        case confirm
    }

    private var canSubmit: Bool {
        !accounts.isSessionExpired
            && AccountStore.canChangePassword(
                current: currentPassword, new: newPassword, confirm: confirmPassword)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if accounts.isSessionExpired {
                    Text("当前登录已失效，请退出后重新登录再修改密码。")
                        .font(.footnote)
                        .foregroundStyle(Palette.amber)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .card(radius: 14)
                }

                PasswordInputField(
                    title: "旧密码",
                    placeholder: "请输入当前密码",
                    text: $currentPassword,
                    isNewPassword: false,
                    focused: $focusedField,
                    field: .current,
                    submitLabel: .next,
                    onSubmit: { focusedField = .new })

                VStack(alignment: .leading, spacing: 6) {
                    PasswordInputField(
                        title: "新密码",
                        placeholder: "8–128 个字符",
                        text: $newPassword,
                        isNewPassword: true,
                        focused: $focusedField,
                        field: .new,
                        submitLabel: .next,
                        onSubmit: { focusedField = .confirm })
                    RuleChecklistView(
                        rules: AccountStore.passwordRules(for: newPassword),
                        hasInput: !newPassword.isEmpty,
                        caption: "区分大小写，保留首尾空格")
                }

                VStack(alignment: .leading, spacing: 6) {
                    PasswordInputField(
                        title: "确认新密码",
                        placeholder: "请再次输入新密码",
                        text: $confirmPassword,
                        isNewPassword: true,
                        focused: $focusedField,
                        field: .confirm,
                        submitLabel: .done,
                        onSubmit: submit)
                    PasswordMatchHintView(
                        password: newPassword,
                        confirmPassword: confirmPassword,
                        mismatchText: "两次输入的新密码不一致",
                        matchText: "两次输入的新密码一致")
                }

                Text("修改成功后，当前设备保持登录，其他设备将自动退出登录。")
                    .font(.footnote)
                    .foregroundStyle(Palette.text2)
                    .padding(.horizontal, 4)

                ErrorHintView(message: errorMessage)

                Button(action: submit) {
                    if isSubmitting {
                        ProgressView()
                            .tint(colorScheme == .light ? Palette.volt : Palette.ground)
                    } else {
                        Text("确认修改")
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(isSubmitting || !canSubmit)
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 32)
        }
        .scrollDismissesKeyboard(.interactively)
        .pageBackground()
        .navigationTitle("修改密码")
        .navigationBarTitleDisplayMode(.inline)
        .alert("密码已修改", isPresented: $didSucceed) {
            Button("好") { dismiss() }
        } message: {
            Text("当前设备保持登录，其他设备已退出登录。")
        }
    }

    private func submit() {
        guard !isSubmitting, !accounts.isSessionExpired else { return }
        if let message = AccountStore.changePasswordInputError(
            current: currentPassword, new: newPassword, confirm: confirmPassword)
        {
            errorMessage = message
            return
        }
        focusedField = nil
        errorMessage = nil
        isSubmitting = true
        Task {
            defer { isSubmitting = false }
            do {
                try await accounts.changePassword(current: currentPassword, new: newPassword)
                currentPassword = ""
                newPassword = ""
                confirmPassword = ""
                didSucceed = true
            } catch {
                errorMessage = AccountStore.authErrorMessage(
                    for: error, isChangingPassword: true)
            }
        }
    }
}
