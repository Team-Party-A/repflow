import SwiftUI
import UIKit

/// 三种 Agent 的 MCP 配置片段。后端地址和用户名由 App 填好，密码只留占位，App 不经手密码。
enum MCPConfigSnippets {
    static let passwordPlaceholder = "<你的密码>"
    /// 没配后端地址时（例如开发构建没写 Local.xcconfig）给的占位
    static let baseURLPlaceholder = "https://<后端地址>"
    static let packageSource = "git+https://github.com/Team-Party-A/repflow#subdirectory=mcp"

    /// MCP 的 `REPFLOW_API_BASE_URL` 只要协议和主机，去掉末尾斜杠避免拼出 `//api/v1`
    static func baseURLString(_ baseURL: URL?) -> String {
        guard let baseURL else { return baseURLPlaceholder }
        var text = baseURL.absoluteString
        while text.hasSuffix("/") { text.removeLast() }
        return text
    }

    static func claudeCode(baseURL: String, username: String) -> String {
        // 密码占位用单引号包起来：不加引号时 shell 会把 `<` 当成重定向
        """
        claude mcp add repflow \\
          -e REPFLOW_API_BASE_URL=\(baseURL) \\
          -e REPFLOW_USERNAME=\(username) \\
          -e REPFLOW_PASSWORD='\(passwordPlaceholder)' \\
          -- uvx --from "\(packageSource)" repflow-mcp
        """
    }

    static func claudeDesktop(baseURL: String, username: String) -> String {
        """
        {
          "mcpServers": {
            "repflow": {
              "command": "uvx",
              "args": ["--from", "\(packageSource)", "repflow-mcp"],
              "env": {
                "REPFLOW_API_BASE_URL": "\(baseURL)",
                "REPFLOW_USERNAME": "\(username)",
                "REPFLOW_PASSWORD": "\(passwordPlaceholder)"
              }
            }
          }
        }
        """
    }

    static func codex(baseURL: String, username: String) -> String {
        """
        [mcp_servers.repflow]
        command = "uvx"
        args = ["--from", "\(packageSource)", "repflow-mcp"]

        [mcp_servers.repflow.env]
        REPFLOW_API_BASE_URL = "\(baseURL)"
        REPFLOW_USERNAME = "\(username)"
        REPFLOW_PASSWORD = "\(passwordPlaceholder)"
        """
    }
}

/// 「接入 AI 助手（MCP）」说明页
struct MCPGuideView: View {
    let username: String

    private let baseURL = MCPConfigSnippets.baseURLString(APIClient.configured()?.baseURL)

    private static let sampleQuestions = [
        "我这周练了什么？",
        "我的卧推纪录是多少？",
        "最近一个月哪个肌群练得最少？",
        "帮我建一个推日模板：卧推 4×8、上斜哑铃卧推 3×10、臂屈伸 3×12",
        "昨天吃的蛋白质够不够？",
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                section("能做什么") {
                    Text("在你自己电脑上的 AI 助手里用 RepFlow 账号查询训练和饮食记录、读写训练模板。可以这样问：")
                        .foregroundStyle(Palette.text)
                    ForEach(Self.sampleQuestions, id: \.self) { question in
                        Label(question, systemImage: "bubble.left")
                            .font(.subheadline)
                            .foregroundStyle(Palette.text)
                    }
                }

                section("前提条件") {
                    Label("一台装了 uv 的电脑（docs.astral.sh/uv）", systemImage: "laptopcomputer")
                    Label("Claude Code、Claude Desktop、Codex 三者之一", systemImage: "sparkles")
                }
                .foregroundStyle(Palette.text)

                Text(
                    "复制对应的配置，把 \(MCPConfigSnippets.passwordPlaceholder) 换成你的 RepFlow 密码。不需要下载仓库，第一次启动时会自动安装。"
                )
                .font(.footnote)
                .foregroundStyle(Palette.text2)
                .padding(.horizontal, 4)

                SnippetCard(
                    title: "Claude Code",
                    caption: "在终端运行：",
                    snippet: MCPConfigSnippets.claudeCode(baseURL: baseURL, username: username))
                SnippetCard(
                    title: "Claude Desktop",
                    caption:
                        "加进 claude_desktop_config.json 后重启。提示找不到 uvx 时，把 command 换成 which uvx 给出的绝对路径。",
                    snippet: MCPConfigSnippets.claudeDesktop(baseURL: baseURL, username: username))
                SnippetCard(
                    title: "Codex",
                    caption: "加进 ~/.codex/config.toml：",
                    snippet: MCPConfigSnippets.codex(baseURL: baseURL, username: username))

                section("安全提示") {
                    Text("配置文件里是明文密码。不要把它提交到任何仓库，也不要发给别人。AI 助手拿到的权限和你在 App 里登录一样。")
                        .foregroundStyle(Palette.amber)
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 32)
        }
        .pageBackground()
        .navigationTitle("接入 AI 助手")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func section<Content: View>(
        _ title: String, @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title).font(.headline).foregroundStyle(Palette.text)
            content()
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .card()
    }
}

private struct SnippetCard: View {
    let title: String
    let caption: String
    let snippet: String

    @State private var didCopy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title).font(.headline).foregroundStyle(Palette.text)
                Spacer()
                Button {
                    UIPasteboard.general.string = snippet
                    didCopy = true
                    Task {
                        try? await Task.sleep(for: .seconds(1.5))
                        didCopy = false
                    }
                } label: {
                    Label(didCopy ? "已复制" : "复制", systemImage: didCopy ? "checkmark" : "doc.on.doc")
                        .font(.subheadline.weight(.semibold))
                }
                .tint(Palette.text)
            }
            Text(caption).font(.footnote).foregroundStyle(Palette.text2)
            ScrollView(.horizontal) {
                Text(snippet)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(Palette.text)
                    .textSelection(.enabled)
                    .padding(10)
            }
            .background(RoundedRectangle(cornerRadius: 10).fill(Palette.raised))
        }
        .padding(16)
        .card()
    }
}
