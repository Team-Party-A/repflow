import SwiftUI

/// 未登录入口：承载独立的登录页与注册页，支持互相跳转。
struct AuthView: View {
    @State private var isShowingRegister = false

    var body: some View {
        NavigationStack {
            LoginView(onShowRegister: { isShowingRegister = true })
                .navigationDestination(isPresented: $isShowingRegister) {
                    RegisterView()
                }
        }
    }
}

/// 独立登录页，按原型 `vLogin` 布局，自动预填上次登录的用户名。
private struct LoginView: View {
    let onShowRegister: () -> Void

    @EnvironmentObject private var accounts: AccountStore
    @Environment(\.colorScheme) private var colorScheme
    @FocusState private var focusedField: LoginField?
    @State private var username = ""
    @State private var password = ""
    @State private var errorMessage: String?
    @State private var isSubmitting = false

    private enum LoginField: Hashable {
        case username
        case password
    }

    private var canSubmit: Bool {
        !username.isEmpty && !password.isEmpty
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                brandHeader(subtitle: "用手表自动计次的训练记录")

                LabeledInputContainer(title: "用户名") {
                    TextField("请输入用户名", text: $username)
                        .textContentType(.username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .focused($focusedField, equals: .username)
                        .submitLabel(.next)
                        .onSubmit { focusedField = .password }
                }

                PasswordInputField(
                    title: "密码",
                    placeholder: "请输入密码",
                    text: $password,
                    isNewPassword: false,
                    focused: $focusedField,
                    field: .password,
                    submitLabel: .done,
                    onSubmit: submit)

                ErrorHintView(message: errorMessage)

                Button(action: submit) {
                    if isSubmitting {
                        ProgressView()
                            .tint(colorScheme == .light ? Palette.volt : Palette.ground)
                    } else {
                        Text("登录")
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(isSubmitting || !canSubmit)

                Button {
                    errorMessage = nil
                    focusedField = nil
                    onShowRegister()
                } label: {
                    let target = Text("注册").bold().foregroundStyle(Palette.text)
                    Text("没有账号？\(target)")
                        .foregroundStyle(Palette.text2)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .disabled(isSubmitting)
                .padding(.top, 12)
            }
            .padding(.horizontal, 20)
            .padding(.top, 56)
            .padding(.bottom, 32)
        }
        .scrollDismissesKeyboard(.interactively)
        .pageBackground()
        .navigationBarTitleDisplayMode(.inline)
        // 退出或登录失效后回到这里，多半是同一个人要重新登录
        .onAppear {
            if username.isEmpty { username = accounts.lastAccount()?.username ?? "" }
        }
    }

    private func brandHeader(subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // 浅色模式 Volt 对比度不够，「Flow」改用正文色，和原型一致
            let flow = Text("Flow")
                .foregroundStyle(colorScheme == .light ? Palette.text : Palette.volt)
            Text("Rep\(flow)")
                .font(.system(size: 44, weight: .heavy))
                .foregroundStyle(Palette.text)
            Text(subtitle)
                .foregroundStyle(Palette.text2)
        }
        .padding(.bottom, 16)
    }

    private func submit() {
        guard !isSubmitting else { return }
        if let message = AccountStore.inputError(
            username: username, password: password, isRegistering: false)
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
                try await accounts.login(username: username, password: password)
            } catch {
                errorMessage = AccountStore.authErrorMessage(for: error)
            }
        }
    }
}

/// 独立注册页：用户名、密码、确认密码，实时展示规则达标状态与不一致提示。
private struct RegisterView: View {
    @EnvironmentObject private var accounts: AccountStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @FocusState private var focusedField: RegisterField?
    @State private var username = ""
    @State private var password = ""
    @State private var confirmPassword = ""
    @State private var errorMessage: String?
    @State private var isSubmitting = false

    private enum RegisterField: Hashable {
        case username
        case password
        case confirmPassword
    }

    private var canSubmit: Bool {
        AccountStore.canRegister(
            username: username, password: password, confirmPassword: confirmPassword)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("创建账号")
                        .font(.largeTitle.weight(.bold))
                        .foregroundStyle(Palette.text)
                    Text("训练记录将归属到当前账号")
                        .foregroundStyle(Palette.text2)
                }
                .padding(.bottom, 8)

                VStack(alignment: .leading, spacing: 6) {
                    LabeledInputContainer(title: "用户名") {
                        TextField("3–32 位字母、数字或下划线", text: $username)
                            .textContentType(.username)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .focused($focusedField, equals: .username)
                            .submitLabel(.next)
                            .onSubmit { focusedField = .password }
                    }
                    RuleChecklistView(
                        rules: AccountStore.usernameRules(for: username),
                        hasInput: !username.isEmpty,
                        caption: "不区分大小写判重，不自动去除空格")
                }

                VStack(alignment: .leading, spacing: 6) {
                    PasswordInputField(
                        title: "密码",
                        placeholder: "8–128 个字符",
                        text: $password,
                        isNewPassword: true,
                        focused: $focusedField,
                        field: .password,
                        submitLabel: .next,
                        onSubmit: { focusedField = .confirmPassword })
                    RuleChecklistView(
                        rules: AccountStore.passwordRules(for: password),
                        hasInput: !password.isEmpty,
                        caption: "区分大小写，保留首尾空格")
                }

                VStack(alignment: .leading, spacing: 6) {
                    PasswordInputField(
                        title: "确认密码",
                        placeholder: "请再次输入密码",
                        text: $confirmPassword,
                        isNewPassword: true,
                        focused: $focusedField,
                        field: .confirmPassword,
                        submitLabel: .done,
                        onSubmit: submit)
                    PasswordMatchHintView(
                        password: password,
                        confirmPassword: confirmPassword,
                        mismatchText: "两次输入的密码不一致",
                        matchText: "两次输入的密码一致")
                }

                ErrorHintView(message: errorMessage)

                Button(action: submit) {
                    if isSubmitting {
                        ProgressView()
                            .tint(colorScheme == .light ? Palette.volt : Palette.ground)
                    } else {
                        Text("注册并登录")
                    }
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(isSubmitting || !canSubmit)

                Button {
                    dismiss()
                } label: {
                    let target = Text("登录").bold().foregroundStyle(Palette.text)
                    Text("已有账号？\(target)")
                        .foregroundStyle(Palette.text2)
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
                .disabled(isSubmitting)
                .padding(.top, 8)
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 32)
        }
        .scrollDismissesKeyboard(.interactively)
        .pageBackground()
        .navigationTitle("注册")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func submit() {
        guard !isSubmitting else { return }
        if let message = AccountStore.registrationInputError(
            username: username, password: password, confirmPassword: confirmPassword)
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
                try await accounts.register(username: username, password: password)
            } catch {
                errorMessage = AccountStore.authErrorMessage(for: error)
            }
        }
    }
}

/// 统一标签与圆角卡片容器，保持登录与注册输入框视觉一致。
private struct LabeledInputContainer<Content: View>: View {
    let title: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Palette.text2)
                .padding(.leading, 4)
            content()
                .padding(.horizontal, 16)
                .frame(height: 50)
                .background(RoundedRectangle(cornerRadius: 14).fill(Palette.surface))
        }
    }
}

/// 支持显示/隐藏切换与键盘焦点跳转的密码输入框。
struct PasswordInputField<Field: Hashable>: View {
    let title: String
    let placeholder: String
    @Binding var text: String
    let isNewPassword: Bool
    var focused: FocusState<Field?>.Binding
    let field: Field
    let submitLabel: SubmitLabel
    let onSubmit: () -> Void

    @State private var isVisible = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(Palette.text2)
                .padding(.leading, 4)
            HStack(spacing: 4) {
                Group {
                    if isVisible {
                        TextField(placeholder, text: $text)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        SecureField(placeholder, text: $text)
                    }
                }
                // 无关联域名时双框 .newPassword 会触发 iOS 强密码黄色覆盖锁，改用 .oneTimeCode
                .textContentType(isNewPassword ? .oneTimeCode : .password)
                .focused(focused, equals: field)
                .submitLabel(submitLabel)
                .onSubmit(onSubmit)

                Button {
                    let wasFocused = focused.wrappedValue == field
                    isVisible.toggle()
                    if wasFocused { focused.wrappedValue = field }
                } label: {
                    Image(systemName: isVisible ? "eye.slash" : "eye")
                        .foregroundStyle(Palette.text2)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isVisible ? "隐藏\(title)" : "显示\(title)")
            }
            .padding(.leading, 16)
            .padding(.trailing, 4)
            .frame(height: 50)
            .background(RoundedRectangle(cornerRadius: 14).fill(Palette.surface))
        }
    }
}

/// 输入框下方的实时规则清单，未输入时呈中性色，输入后按达标状态更新。
struct RuleChecklistView: View {
    let rules: [AccountStore.RuleCheck]
    let hasInput: Bool
    var caption: String?

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(rules) { rule in
                HStack(spacing: 6) {
                    Image(systemName: iconName(for: rule))
                        .font(.caption)
                    Text(rule.title)
                        .font(.caption)
                }
                .foregroundStyle(tintColor(for: rule))
            }
            if let caption {
                Text(caption)
                    .font(.caption2)
                    .foregroundStyle(Palette.text2)
            }
        }
        .padding(.leading, 4)
    }

    private func iconName(for rule: AccountStore.RuleCheck) -> String {
        guard hasInput else { return "circle" }
        return rule.isMet ? "checkmark.circle.fill" : "xmark.circle.fill"
    }

    private func tintColor(for rule: AccountStore.RuleCheck) -> Color {
        guard hasInput else { return Palette.text2 }
        if rule.isMet {
            return colorScheme == .light ? Palette.text : Palette.volt
        }
        return Palette.red
    }
}

/// 确认密码行内一致性提示，仅在确认框非空时显示。
struct PasswordMatchHintView: View {
    let password: String
    let confirmPassword: String
    let mismatchText: String
    let matchText: String

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if !confirmPassword.isEmpty {
            let isMatch = confirmPassword == password
            let tint =
                isMatch
                ? (colorScheme == .light ? Palette.text : Palette.volt)
                : Palette.red
            HStack(spacing: 6) {
                Image(systemName: isMatch ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .font(.caption)
                Text(isMatch ? matchText : mismatchText)
                    .font(.caption)
            }
            .foregroundStyle(tint)
            .padding(.leading, 4)
        }
    }
}

/// 错误消息占位行，避免错误出现时布局剧烈跳动。
struct ErrorHintView: View {
    let message: String?

    var body: some View {
        Text(message ?? " ")
            .font(.subheadline)
            .foregroundStyle(Palette.red)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.leading, 4)
    }
}
