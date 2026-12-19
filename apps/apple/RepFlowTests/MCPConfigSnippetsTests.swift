import Foundation
import XCTest

@testable import RepFlow

final class MCPConfigSnippetsTests: XCTestCase {
    private let baseURL = "https://api.example.com"
    private let username = "alice_01"

    func testBaseURLStripsTrailingSlashAndFallsBackToPlaceholder() {
        XCTAssertEqual(
            MCPConfigSnippets.baseURLString(URL(string: "https://api.example.com/")),
            "https://api.example.com")
        XCTAssertEqual(
            MCPConfigSnippets.baseURLString(URL(string: "https://api.example.com:8443")),
            "https://api.example.com:8443")
        XCTAssertEqual(MCPConfigSnippets.baseURLString(nil), "https://<后端地址>")
    }

    func testClaudeCodeCommandUsesUvxAndQuotesPasswordPlaceholder() {
        let snippet = MCPConfigSnippets.claudeCode(baseURL: baseURL, username: username)
        XCTAssertEqual(
            snippet,
            """
            claude mcp add repflow \\
              -e REPFLOW_API_BASE_URL=https://api.example.com \\
              -e REPFLOW_USERNAME=alice_01 \\
              -e REPFLOW_PASSWORD='<你的密码>' \\
              -- uvx --from "git+https://github.com/Team-Party-A/repflow#subdirectory=mcp" repflow-mcp
            """)
    }

    func testClaudeDesktopSnippetIsValidJSON() throws {
        let snippet = MCPConfigSnippets.claudeDesktop(baseURL: baseURL, username: username)
        let root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(snippet.utf8)) as? [String: Any])
        let server = try XCTUnwrap(
            (root["mcpServers"] as? [String: Any])?["repflow"] as? [String: Any])
        XCTAssertEqual(server["command"] as? String, "uvx")
        XCTAssertEqual(
            server["args"] as? [String],
            ["--from", MCPConfigSnippets.packageSource, "repflow-mcp"])
        XCTAssertEqual(
            server["env"] as? [String: String],
            [
                "REPFLOW_API_BASE_URL": baseURL,
                "REPFLOW_USERNAME": username,
                "REPFLOW_PASSWORD": "<你的密码>",
            ])
    }

    func testCodexSnippetFillsAddressAndUsername() {
        let snippet = MCPConfigSnippets.codex(baseURL: baseURL, username: username)
        XCTAssertTrue(snippet.hasPrefix("[mcp_servers.repflow]\ncommand = \"uvx\"\n"))
        XCTAssertTrue(
            snippet.contains(
                "args = [\"--from\", \"\(MCPConfigSnippets.packageSource)\", \"repflow-mcp\"]"))
        XCTAssertTrue(snippet.contains("REPFLOW_API_BASE_URL = \"https://api.example.com\""))
        XCTAssertTrue(snippet.contains("REPFLOW_USERNAME = \"alice_01\""))
        XCTAssertTrue(snippet.contains("REPFLOW_PASSWORD = \"<你的密码>\""))
    }
}
