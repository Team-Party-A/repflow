# RepFlow MCP

一个 stdio 的 [MCP](https://modelcontextprotocol.io) server，让你自己的 AI Agent（Claude Code、Claude Desktop、Codex 等）用你的 RepFlow 账号查询训练、饮食数据，并读写训练模板。它只是后端公开 API 的一层封装，权限等同于你在 App 里登录，不能访问别人的数据。

数据只在你本机的 Agent 与后端之间流动，密码和 token 不写日志、不出现在工具返回里；token 只存在进程内存中，收到 401 会自动重新登录一次。

## 工具

重量一律用 **kg**（可小数，内部换算成整数克）；日期用 `YYYY-MM-DD`，按 `REPFLOW_TIME_ZONE` 的本地日期理解，区间含首尾两天。

| 工具 | 作用 |
| --- | --- |
| `list_workouts(start_date, end_date)` | 区间内的训练概要：开始/结束本地时间、组数、总次数、总重量、涉及动作 |
| `get_workout(workout_id)` | 单次训练的逐组明细（动作、次数、重量、自动/手动） |
| `workout_stats(start_date, end_date, group_by)` | 训练次数、组数、次数、总重量；`group_by` 为 `none` / `exercise` / `muscle` |
| `exercise_history(exercise_id, limit=20)` | 某动作最近若干次训练里的每组记录 |
| `personal_records(exercise_id=None)` | 每个动作的最大重量、单组最多次数、单组最大容量 |
| `list_exercises()` | 34 个动作的 id、中文名、肌群、重量口径 |
| `list_meals(start_date, end_date)` | 逐天的餐次、食物、克数、营养合计和每日合计（区间最多 31 天） |
| `list_templates()` / `get_template(template_id)` | 读取训练模板 |
| `create_template(name, targets)` | 新建模板；`targets` 每项含 `exercise_id`、`sets`、`reps`、可选 `weight_kg` |
| `replace_template(template_id, name, targets)` | 整体替换已有模板 |

约定：

- 总重量 = Σ 重量 × 次数，重量未填（null）按 0。
- 按肌群统计沿用 App 的规则：动作的主要肌群计全量，次要肌群计一半（组数、次数、总重量同样折半），所以各肌群相加会大于总计。
- `weight_kg` 的含义随动作不同（单只哑铃 / 杠铃总重 / 自重外额外负重），见 `list_exercises`。
- 不提供删除模板。模板采用「最后写入为准」：如果后端已有更晚的版本（例如刚在手机上改过），`replace_template` 返回 `applied=false` 和后端当前内容，不会覆盖。
- 写入前会在本地按接口契约校验，不合法时直接返回原因；后端拒绝时原样返回 `error.code`、`message`、`fields`。
- 契约里没有单条训练的读取接口，`get_workout` 和 `exercise_history` 通过翻列表实现，训练很多时会慢一些。

## 环境变量

| 变量 | 必填 | 说明 |
| --- | --- | --- |
| `REPFLOW_API_BASE_URL` | 是 | 后端地址，只写协议和主机（如 `https://<后端域名>`），不含 `/api/v1`；必须是 https（本机调试可用 `http://127.0.0.1:端口`） |
| `REPFLOW_USERNAME` | 是 | RepFlow 用户名 |
| `REPFLOW_PASSWORD` | 是 | RepFlow 密码 |
| `REPFLOW_TIME_ZONE` | 否 | IANA 时区，默认 `Asia/Shanghai`，用来把你说的日期换算成 UTC 边界 |

缺少必填项时，工具会返回说明缺哪个变量的中文错误，不会崩溃。

## 接入 Agent

不需要克隆仓库，只要电脑上装了 [uv](https://docs.astral.sh/uv/)。下面的配置用 `uvx` 直接从 GitHub 拉取并运行本目录，第一次启动时自动安装（包括 Python 3.14），之后走本地缓存。

RepFlow iPhone App 的「我的 → 接入 AI 助手（MCP）」里有已填好后端地址和用户名的同款配置，可以直接复制。手动填写时，把 `<后端域名>`、`<用户名>`、`<密码>` 换成你自己的。

### Claude Code

```bash
claude mcp add repflow \
  -e REPFLOW_API_BASE_URL=https://<后端域名> \
  -e REPFLOW_USERNAME=<用户名> \
  -e REPFLOW_PASSWORD='<密码>' \
  -- uvx --from "git+https://github.com/Team-Party-A/repflow#subdirectory=mcp" repflow-mcp
```

### Claude Desktop

编辑 `claude_desktop_config.json`（macOS 在 `~/Library/Application Support/Claude/`），加入后重启 Claude Desktop。如果提示找不到 `uvx`，把 `command` 改成 `uvx` 的绝对路径（`which uvx` 可查）。

```json
{
  "mcpServers": {
    "repflow": {
      "command": "uvx",
      "args": ["--from", "git+https://github.com/Team-Party-A/repflow#subdirectory=mcp", "repflow-mcp"],
      "env": {
        "REPFLOW_API_BASE_URL": "https://<后端域名>",
        "REPFLOW_USERNAME": "<用户名>",
        "REPFLOW_PASSWORD": "<密码>"
      }
    }
  }
}
```

### Codex

在 `~/.codex/config.toml` 里加入：

```toml
[mcp_servers.repflow]
command = "uvx"
args = ["--from", "git+https://github.com/Team-Party-A/repflow#subdirectory=mcp", "repflow-mcp"]

[mcp_servers.repflow.env]
REPFLOW_API_BASE_URL = "https://<后端域名>"
REPFLOW_USERNAME = "<用户名>"
REPFLOW_PASSWORD = "<密码>"
```

配置文件里有明文密码，不要提交到任何仓库，也不要发给别人。

`uvx` 默认跑的是仓库默认分支（`dev`）的最新代码，并会缓存已安装的版本；想更新到最新时，在命令里 `uvx` 后面加 `--refresh` 跑一次。

## 已知限制

- 凭据以明文写在本机的 Agent 配置文件里（上面三种配置的 `env`），任何能读这个文件的程序都能拿到你的密码。
- 只支持本地 stdio 接入，Agent 必须运行在装了 uv 的电脑上。远程接入（HTTP 形式的 MCP 服务 + OAuth 登录，手机端或网页版 Agent 也能用）列为后续工作。

## 开发者说明：从克隆的仓库运行

改 MCP 代码时，用本地仓库代替上面的 `uvx`。需要 [uv](https://docs.astral.sh/uv/)，Python 版本与 backend 一致（3.14）。

```bash
cd mcp
uv sync

# 直接运行（stdio，通常由 Agent 拉起，不需要手动运行）
REPFLOW_API_BASE_URL=https://<后端域名> REPFLOW_USERNAME=<用户名> REPFLOW_PASSWORD=<密码> \
  uv run repflow-mcp

# 检查与测试（测试用 httpx.MockTransport 模拟后端，不联网）
uv run ruff format --check . && uv run ruff check . && uv run pytest
```

接入 Agent 时，把上面配置里的 `uvx --from "git+…#subdirectory=mcp" repflow-mcp` 换成 `uv --directory <仓库路径>/mcp run repflow-mcp`。例如 Claude Code：

```bash
claude mcp add repflow \
  -e REPFLOW_API_BASE_URL=https://<后端域名> \
  -e REPFLOW_USERNAME=<用户名> \
  -e REPFLOW_PASSWORD='<密码>' \
  -- uv --directory <仓库路径>/mcp run repflow-mcp
```

Claude Desktop 和 Codex 对应改成 `"command": "uv"`、`"args": ["--directory", "<仓库路径>/mcp", "run", "repflow-mcp"]`。
