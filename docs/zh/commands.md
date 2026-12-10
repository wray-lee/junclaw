# 命令参考

本页按使用场景整理 Junclaw CLI，目标是让你先找到正确命令，再去看更细的输出。

`junclaw help` 提供的是顶层摘要；本页与其保持对齐，并继续展开到子命令与注意事项。

向后兼容：`JUNCLAW_*` 环境变量优先于旧的 `NULLCLAW_*` 变量。如果 `~/.junclaw` 尚不存在，会回退使用已有的 `~/.nullclaw` 目录；不会自动迁移，也不会删除 `~/.nullclaw`。Docker 镜像保留 `/usr/local/bin/nullclaw` 软链。

## 页面导航

- 这页适合谁：已经准备使用 CLI，但还不确定命令名、子命令或常见入口的人。
- 看完去哪里：首次配置看 [配置指南](./configuration.md)；日常运行和排障看 [使用与运维](./usage.md)；如果你在改 CLI 或文档，去 [开发指南](./development.md)。
- 如果你是从某页来的：从 [README](./README.md) 来，可先看“先看这几条”；从 [安装指南](./installation.md) 来，通常下一步是 `onboard`、`agent` 和 `gateway`；从 [开发指南](./development.md) 来，请把本页当作 CLI 行为和示例索引。

## 先看这几条

- 看总帮助：`junclaw help`
- 看版本：`junclaw version` 或 `junclaw --version`
- 首次初始化：`junclaw onboard --interactive`
- 单条对话验证：`junclaw agent -m "hello"`
- 长期运行：`junclaw gateway`

## 初始化与交互

| 命令 | 说明 |
|---|---|
| `junclaw help` | 显示顶层帮助 |
| `junclaw version` / `junclaw --version` | 查看 CLI 版本 |
| `junclaw onboard --interactive` | 交互式初始化配置 |
| `junclaw onboard --api-key sk-... --provider openrouter` | 快速写入 provider 与 API Key |
| `junclaw onboard --api-key ... --provider ... --model ... --memory ...` | 一次性指定 provider、model、memory backend |
| `junclaw onboard --channels-only` | 只重配 channel / allowlist |
| `junclaw agent -m "..."` | 单条消息模式 |
| `junclaw agent --workspace /path/to/workspace -m "..."` | 本次进程使用指定 workspace 运行 agent |
| `junclaw agent --skill news-digest -m "..."` | 在指定 skill 激活的状态下执行单条消息 |
| `junclaw agent` | 交互会话模式 |
| `junclaw acp` | 启动面向 ACP 兼容编辑器的 stdio 适配器 |
| `junclaw acp --provider openai --model gpt-5.2` | 为编辑器启动的 ACP 会话固定 provider/model |

### 交互式模型路由

- 在 `junclaw agent` 里，`/model` 会显示当前模型以及已配置的路由/回退状态。
- `/config reload` 会热重载 `config.json` 中支持的配置项（包括 Agent Profile 的更新）。
- 如果配置了自动路由，`/model` 还会显示最近一次自动路由决策以及选择原因。
- 如果某条自动路由命中的提供方暂时被限流或额度耗尽，`/model` 会把这条路线标成 degraded，直到冷却结束。
- `/model` 还会列出已配置的自动路由及其 `cost_class`、`quota_class` 元数据。
- `/model <provider/model>` 会把当前会话 pin 到该模型，并关闭自动路由。
- `/model auto` 会清除这个用户 pin，把会话恢复到配置里的默认模型，并让后续回合重新使用 `model_routes`。
- 如果没有配置 `model_routes`，`/model auto` 仍然会清除 pin，并把会话切回配置里的默认模型。
- 通过 `--model` 或 `--provider` 启动 `junclaw agent` 时，也会把该次运行 pin 到显式模型，从而绕过 `model_routes`。
- 通过 `--skill <name>` 启动 `junclaw agent` 时，会在第一条消息或 REPL 轮次前激活该 skill。
- `/harness` 显示当前会话使用的 harness 和可选项（`native`、`dsh`（别名 `dsh-native`）、`freehand`，构建包含 sidecar 时还有 `dsh-sidecar`）；`/harness status` 效果相同。`/harness <name>` 在运行期把整个进程切到该引擎，无需重启，并把 `agent.harness` 持久化到 `config.json`。拥有独立 autonomy 的 agent 不能修改全局 harness，`/harness` 会被拒绝。
- 正在运行的回合始终在它启动时的引擎上跑完；其他会话在下一个回合使用新引擎。无法启动的切换（构建不含 sidecar、sidecar 启动失败、provider 不能被 dsh 路由）会被拒绝并给出原因，保持原引擎不变。新引擎没有历史时会从 session store 重新灌入，但工具状态和各引擎特有的对话记录不会迁移，回复中会明确说明。
- `junclaw acp` 通过 stdio 使用按行分隔的 JSON-RPC。编辑器创建 ACP 会话时传入绝对 `cwd`；Junclaw 会把它作为 `agent invoke` 的 workspace。

### 会话上下文

- `/status` 会显示 `📚 Context: 已用/窗口 (百分比%)` 和 `🧹 Compactions: N`，可以直接看出当前会话窗口占用了多少、历史已被压缩几次。
- `/context` 会显示同样的数字，并附带消息数、工具数和按角色统计；`/context json` 会输出 `context_window` 与 `compactions` 供脚本读取。
- `/compact [关注点说明]` 会立即执行一次摘要式压缩，而不是直接删除旧消息：较早的历史会被替换为一条 `[Compaction summary]` 消息，压缩前会先把持久事实写入记忆，可选的关注点说明会引导摘要保留哪些内容。即使 `agent.compact_context` 为 false，显式执行 `/compact` 也仍然有效。回复会给出压缩前后的 token 估算和压缩次数，例如 `Compacted (~1,234 → ~567 tokens, compaction #2).`

## 运行与运维

| 命令 | 说明 |
|---|---|
| `junclaw gateway` | 启动长期运行 runtime，默认读取配置中的 host/port |
| `junclaw gateway --port 8080` | 用 CLI 覆盖网关端口 |
| `junclaw gateway --host 0.0.0.0 --port 8080` | 用 CLI 覆盖监听地址与端口 |
| `junclaw gateway --workspace /path/to/workspace` | 本次 gateway 进程使用指定 workspace |
| `junclaw service install` | 安装后台服务 |
| `junclaw service start` | 启动后台服务 |
| `junclaw service stop` | 停止后台服务 |
| `junclaw service restart` | 重启后台服务 |
| `junclaw service status` | 查看后台服务状态 |
| `junclaw service uninstall` | 卸载后台服务 |
| `junclaw status [--json]` | 查看全局状态总览，或输出 machine-readable runtime snapshot |
| `junclaw doctor` | 执行系统诊断 |
| `junclaw update --check` | 仅检查是否有更新 |
| `junclaw update --yes` | 自动确认并安装更新（从 junclaw releases 获取；Docker 中只提示 `docker pull` 命令） |
| `junclaw auth login openai-codex` | 为 `openai-codex` 做 OAuth 登录 |
| `junclaw auth login openai-codex --import-codex` | 从 `~/.codex/auth.json` 导入登录态 |
| `junclaw auth status openai-codex` | 查看认证状态 |
| `junclaw auth logout openai-codex` | 删除本地认证信息 |

说明：

- `auth` 目前只支持 `openai-codex`。
- `gateway` 只是覆盖 host/port，其他安全策略仍以配置文件为准。
- `agent --workspace` 和 `gateway --workspace` 只覆盖当前进程解析到的 workspace，效果等同于设置 `JUNCLAW_WORKSPACE`。

- `junclaw update [--check] [--yes]` 从 junclaw releases 检查并安装更新：`--check` 只报告是否有可用更新，`--yes` 不再提示直接安装（在 Docker 中只提示 `docker pull` 命令）。
- 从 1.1.0 或更早版本升级：那些旧构建的 `nullclaw update` 仍会拉取上游 nullclaw，并把 junclaw 替换掉。请先从 [Releases](https://github.com/wray-lee/junclaw/releases/latest) 手动安装一次新的 `junclaw-*` 资产；后续版本即可自动从 junclaw releases 更新。

## 渠道、任务与扩展

### Channel

| 命令 | 说明 |
|---|---|
| `junclaw channel list [--json]` | 列出已知 / 已配置渠道 |
| `junclaw channel start` | 启动默认可用渠道 |
| `junclaw channel start telegram` | 启动指定渠道 |
| `junclaw channel status` | 查看渠道健康状态 |
| `junclaw channel info <type> [--json]` | 查看某类渠道的已配置账号 |
| `junclaw channel add <type>` | 提示如何往配置里添加某类渠道 |
| `junclaw channel remove <name>` | 提示如何从配置里移除渠道 |

### Cron

| 命令 | 说明 |
|---|---|
| `junclaw cron list [--json]` | 查看所有计划任务 |
| `junclaw cron status [--json]` | 查看 scheduler 层状态与任务计数 |
| `junclaw cron add "0 * * * *" "command"` | 新增周期性 shell 任务 |
| `junclaw cron add-agent "0 * * * *" "prompt" [--model <model>] [--session-target <isolated\|main>] [--announce] [--channel <name>] [--account <id>] [--to <id>]` | 新增周期性 agent 任务 |
| `junclaw cron once 10m "command"` | 新增一次性延迟任务 |
| `junclaw cron once-agent 10m "prompt" [--model <model>] [--session-target <isolated\|main>] [--announce] [--channel <name>] [--account <id>] [--to <id>]` | 新增一次性 agent 延迟任务 |
| `junclaw cron run <id>` | 立即执行指定任务 |
| `junclaw cron pause <id>` / `resume <id>` | 暂停 / 恢复任务 |
| `junclaw cron remove <id>` | 删除任务 |
| `junclaw cron runs <id>` | 查看任务最近执行记录 |
| `junclaw cron update <id> --expression ... --command ... --prompt ... --model ... --enable/--disable` | 更新已有任务 |

### Skills

| 命令 | 说明 |
|---|---|
| `junclaw skills list` | 列出已安装 skill |
| `junclaw skills install <source>` | 从 Git URL、本地路径或 HTTPS well-known skill 端点安装 skill |
| `junclaw skills install --name <query>` | 在 skill registry 中搜索并安装最匹配的 skill |
| `junclaw skills remove <name>` | 移除 skill |
| `junclaw skills info <name>` | 查看 skill 元信息 |

### History

| 命令 | 说明 |
|---|---|
| `junclaw history list [--limit N] [--offset N] [--json]` | 列出会话记录 |
| `junclaw history show <session_id> [--limit N] [--offset N] [--json]` | 查看指定会话的消息详情 |

## 数据、模型与工作区

### Memory

| 命令 | 说明 |
|---|---|
| `junclaw memory stats` | 查看当前 memory 配置与关键计数 |
| `junclaw memory count` | 查看总条目数 |
| `junclaw memory reindex` | 重建向量索引 |
| `junclaw memory search "query" --limit 10` | 执行检索 |
| `junclaw memory get <key>` | 查看单条 memory |
| `junclaw memory list --category task --limit 20` | 按分类列出 memory |
| `junclaw memory drain-outbox` | 清空 durable vector outbox 队列 |
| `junclaw memory forget <key>` | 删除一条 memory |

### Workspace / Capabilities / Models / Migrate

| 命令 | 说明 |
|---|---|
| `junclaw workspace edit AGENTS.md` | 用 `$EDITOR` 打开 bootstrap 文件 |
| `junclaw workspace reset-md --dry-run` | 预览将要重置的 markdown prompt 文件 |
| `junclaw workspace reset-md --include-bootstrap --clear-memory-md` | 重置 bundled markdown，并可附带清理 bootstrap / memory 文件 |
| `junclaw workspace audit` | 扫描工作区文件，检测潜在的密钥泄漏（已知 token 前缀、PEM 块、URL 中嵌入的凭据、高熵字符串） |
| `junclaw workspace audit --staged \| --commit <sha> \| --range a..b` | 仅扫描已暂存 diff、单个历史提交，或某个 git 修订区间 |
| `junclaw workspace audit --json [--only-secrets] [--fail-on <level>]` | 输出机器可读 JSON，达到阈值时返回非零退出码，便于 CI 集成 |
| `junclaw workspace audit --llm-triage external` | 通过 `workspace_audit.llm_triage` 或已配置的 primary LLM provider 使用隐私安全 envelope 重新分类（原始密钥值不离开本机） |
| `junclaw workspace audit --llm-provider ollama --llm-model qwen2.5-coder:7b --llm-max-calls 20` | 为单次运行覆盖 audit triage 的 provider、model 和外部调用预算 |
| `junclaw workspace audit --llm-triage dry-run` | 仅打印将要发送的 envelope，不调用 LLM |
| `junclaw capabilities` | 输出运行时能力摘要 |
| `junclaw capabilities --json` | 输出 JSON manifest |
| `junclaw config show [--json]` | 输出完整的磁盘配置 |
| `junclaw config get <path> [--json]` | 读取一条 dotted config 值 |
| `junclaw models list` | 列出 provider 与默认模型 |
| `junclaw models info <model>` | 查看模型说明 |
| `junclaw models summary [--json]` | 输出供集成侧使用的 provider/key-safe 管理摘要 |
| `junclaw models benchmark` | 运行模型延迟基准 |
| `junclaw models refresh` | 刷新模型目录 |
| `junclaw migrate openclaw --dry-run` | 预演迁移 OpenClaw |
| `junclaw migrate openclaw --source /path/to/workspace` | 指定源工作区路径迁移 |

说明：

- `workspace edit` 只适用于 file-based backend（如 `markdown`、`hybrid`）。
- 如果当前 memory backend 把 bootstrap 数据放在数据库里，CLI 会提示改用 agent 的 `memory_store` 工具，或切回 file-based backend。
- 这些带 `--json` 的 read-side 命令主要用于自动化集成，以及 NullHub 对 managed instance 的 admin API 边界。

## 硬件与自动化集成

| 命令 | 说明 |
|---|---|
| `junclaw hardware scan` | 扫描已连接硬件 |
| `junclaw hardware flash <firmware_file> [--target <board>]` | 烧录固件（当前输出提示，尚未完整实现） |
| `junclaw hardware monitor` | 监控硬件（当前输出提示，尚未完整实现） |

## 顶层 machine-facing flags

这组入口更偏自动化、集成、探针，不是普通用户的第一阅读路径：

| 命令 | 说明 |
|---|---|
| `junclaw --export-manifest` | 导出 manifest |
| `junclaw --list-models --provider <name> [--api-key <key>] [--base-url <url>]` | 列出模型信息，也支持自定义 OpenAI 兼容端点 |
| `junclaw --probe-provider-health` | 探测 provider 健康状态 |
| `junclaw --probe-channel-health` | 探测 channel 健康状态 |
| `junclaw --from-json` | 从 JSON 输入执行特定流程 |

## 推荐的日常排查顺序

1. `junclaw doctor`
2. `junclaw status`
3. `junclaw channel status`
4. `junclaw agent -m "self-check"`
5. 如涉及网关，再执行 `curl http://127.0.0.1:3000/health`

## 下一步

- 要把命令真正跑起来：继续看 [配置指南](./configuration.md) 和 [使用与运维](./usage.md)。
- 要部署长期运行：继续看 [使用与运维](./usage.md) 和 [Gateway API](./gateway-api.md)。
- 要修改命令实现或补测试：继续看 [开发指南](./development.md) 和 [架构总览](./architecture.md)。

## 相关页面

- [中文文档入口](./README.md)
- [安装指南](./installation.md)
- [配置指南](./configuration.md)
- [开发指南](./development.md)
