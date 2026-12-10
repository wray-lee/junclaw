# Commands

This page groups the Junclaw CLI by task so you can find the right command quickly without scanning the full help output.

`junclaw help` gives the top-level summary; this page stays aligned with it and expands into the detailed subcommands and notes.

Backward compatibility: `JUNCLAW_*` environment variables take precedence over the legacy `NULLCLAW_*` variables. If `~/.junclaw` does not exist yet, an existing `~/.nullclaw` directory is used as fallback; it is not auto-migrated or deleted. Docker images keep the `/usr/local/bin/nullclaw` symlink.

## Page Guide

**Who this page is for**

- Users who already have Junclaw installed and need the right CLI entry point
- Operators checking runtime, service, channel, or diagnostic commands
- Contributors verifying command names, flags, and task groupings

**Read this next**

- Open [Configuration](./configuration.md) if you need to understand what the commands act on
- Open [Usage and Operations](./usage.md) if you want workflows instead of command listings
- Open [Development](./development.md) if you are changing CLI behavior or docs

**If you came from ...**

- [README](./README.md): this page is the fastest way to find a concrete command
- [Installation](./installation.md): after setup, use this page to validate the install and learn daily commands
- `junclaw help`: use this page when the built-in help is correct but too terse

## Start with these

- Show help: `junclaw help`
- Show version: `junclaw version` or `junclaw --version`
- First-time setup: `junclaw onboard --interactive`
- Quick validation: `junclaw agent -m "hello"`
- Long-running mode: `junclaw gateway`

## Setup and interaction

| Command | Purpose |
|---|---|
| `junclaw help` | Show top-level help |
| `junclaw version` / `junclaw --version` | Show CLI version |
| `junclaw onboard --interactive` | Run the interactive setup wizard |
| `junclaw onboard --api-key sk-... --provider openrouter` | Quick provider + API key setup |
| `junclaw onboard --api-key ... --provider ... --model ... --memory ...` | Set provider, model, and memory backend in one command |
| `junclaw onboard --channels-only` | Reconfigure channels and allowlists only |
| `junclaw agent -m "..."` | Run a single prompt |
| `junclaw agent --workspace /path/to/workspace -m "..."` | Run the agent against a specific workspace for this process |
| `junclaw agent --skill news-digest -m "..."` | Run a single prompt with a named skill active |
| `junclaw agent` | Start interactive chat mode |
| `junclaw acp` | Run the Agent Client Protocol stdio adapter for ACP-compatible editors |
| `junclaw acp --provider openai --model gpt-5.2` | Pin the ACP adapter to a provider/model for editor-launched sessions |

### Interactive model routing

- In `junclaw agent`, `/model` shows the current model plus configured routing/fallback status.
- `/config reload` hot reloads supported keys from `config.json` (including agent profiles).
- When auto-routing is configured, `/model` also shows the last auto-route decision and why it was chosen.
- If a routed provider is temporarily rate-limited or out of credits, `/model` shows that route as degraded until its cooldown expires.
- `/model` also lists configured auto routes with their `cost_class` and `quota_class` metadata.
- `/model <provider/model>` pins the current session to that model and disables automatic routing.
- `/model auto` clears the user pin, restores the configured default model, and re-enables `model_routes` for later turns in the same session.
- If no `model_routes` are configured, `/model auto` still clears the pin and returns the session to the configured default model.
- Starting `junclaw agent` with `--model` or `--provider` also pins the run and bypasses `model_routes`.
- Starting `junclaw agent` with `--skill <name>` activates that skill before the first message or REPL turn.
- `/harness` shows the harness running this session plus the available ones (`native`, `dsh` also `dsh-native`, `freehand`, and `dsh-sidecar` when the build includes it); `/harness status` is the same. `/harness <name>` hot-switches the whole process to that engine without a restart and persists `agent.harness` in `config.json`. An agent with its own autonomy cannot change the global harness; `/harness` is refused for it.
- A running turn always finishes on the engine it started with; other sessions pick up the new engine on their next turn. A switch that cannot start (sidecar missing from the build, sidecar boot failure, provider dsh cannot route) is refused with the reason and the current engine stays. History is re-seeded from the session store where the new engine has none, but tool state and engine-specific transcripts do not carry over, and the reply says so.
- `junclaw acp` speaks newline-delimited JSON-RPC on stdio. Editors create ACP sessions with an absolute `cwd`; Junclaw forwards that cwd as the workspace for `agent invoke`.

### Session context

- `/status` shows `📚 Context: used/window (pct%)` and `🧹 Compactions: N`, so you can see how full the session context window is and how many times history has been compacted.
- `/context` shows the same numbers plus message, tool, and per-role counts; `/context json` exposes `context_window` and `compactions` for scripts.
- `/compact [focus instructions]` runs a summarizing compaction immediately instead of deleting old messages: older history is replaced by a `[Compaction summary]` message, durable facts are flushed to memory first, and optional focus instructions steer what the summary keeps. Explicit `/compact` works even when `agent.compact_context` is false. The reply reports token estimates before and after plus the compaction number, for example `Compacted (~1,234 → ~567 tokens, compaction #2).`

## Runtime and operations

| Command | Purpose |
|---|---|
| `junclaw gateway` | Start the long-running runtime using configured host and port |
| `junclaw gateway --port 8080` | Override the gateway port from the CLI |
| `junclaw gateway --host 0.0.0.0 --port 8080` | Override host and port from the CLI |
| `junclaw gateway --workspace /path/to/workspace` | Override the workspace directory for this gateway process |
| `junclaw service install` | Install the background service |
| `junclaw service start` | Start the background service |
| `junclaw service stop` | Stop the background service |
| `junclaw service restart` | Restart the background service |
| `junclaw service status` | Show service status |
| `junclaw service uninstall` | Remove the background service |
| `junclaw status [--json]` | Show overall system status or emit the machine-readable runtime snapshot |
| `junclaw doctor` | Run diagnostics |
| `junclaw update --check` | Check for updates without installing |
| `junclaw update --yes` | Install updates without prompting (from junclaw releases; in Docker it prints the `docker pull` command) |
| `junclaw auth login openai-codex` | Authenticate `openai-codex` via OAuth device flow |
| `junclaw auth login openai-codex --import-codex` | Import auth from `~/.codex/auth.json` |
| `junclaw auth status openai-codex` | Show authentication state |
| `junclaw auth logout openai-codex` | Remove stored credentials |

Notes:

- `auth` currently supports only `openai-codex`.
- `gateway --host/--port` overrides only the bind settings; the rest of gateway security still comes from config.
- `agent --workspace` and `gateway --workspace` override the resolved workspace for the current process, equivalent to setting `JUNCLAW_WORKSPACE`.

- `junclaw update [--check] [--yes]` checks for and installs updates from junclaw releases: `--check` only reports whether an update is available, `--yes` installs without prompting (in Docker it prints the `docker pull` command instead).
- Upgrading from 1.1.0 or earlier: those builds still fetch upstream nullclaw on `nullclaw update` and would replace junclaw with it. Install the new `junclaw-*` asset from [Releases](https://github.com/wray-lee/junclaw/releases/latest) once by hand; later builds update from junclaw releases automatically.

## Channels, scheduling, and extensions

### `channel`

| Command | Purpose |
|---|---|
| `junclaw channel list [--json]` | List known and configured channels |
| `junclaw channel start` | Start the default available channel |
| `junclaw channel start telegram` | Start a specific channel |
| `junclaw channel status` | Show channel health |
| `junclaw channel info <type> [--json]` | Show configured accounts for one channel type |
| `junclaw channel add <type>` | Print guidance for adding a channel to config |
| `junclaw channel remove <name>` | Print guidance for removing a channel from config |

### `cron`

| Command | Purpose |
|---|---|
| `junclaw cron list [--json]` | List scheduled tasks |
| `junclaw cron status [--json]` | Show scheduler-level status and job counters |
| `junclaw cron add "0 * * * *" "command"` | Add a recurring shell task |
| `junclaw cron add-agent "0 * * * *" "prompt" [--model <model>] [--session-target <isolated\|main>] [--announce] [--channel <name>] [--account <id>] [--to <id>]` | Add a recurring agent task |
| `junclaw cron once 10m "command"` | Add a one-shot delayed shell task |
| `junclaw cron once-agent 10m "prompt" [--model <model>] [--session-target <isolated\|main>] [--announce] [--channel <name>] [--account <id>] [--to <id>]` | Add a one-shot delayed agent task |
| `junclaw cron run <id>` | Run a task immediately |
| `junclaw cron pause <id>` / `resume <id>` | Pause or resume a task |
| `junclaw cron remove <id>` | Delete a task |
| `junclaw cron runs <id>` | Show recent run history |
| `junclaw cron update <id> --expression ... --command ... --prompt ... --model ... --enable/--disable` | Update an existing task |

### `skills`

| Command | Purpose |
|---|---|
| `junclaw skills list` | List installed skills |
| `junclaw skills install <source>` | Install from a Git URL, local path, or HTTPS well-known skill endpoint |
| `junclaw skills install --name <query>` | Search the skill registry and install the best matching skill |
| `junclaw skills remove <name>` | Remove a skill |
| `junclaw skills info <name>` | Show skill metadata |

### `history`

| Command | Purpose |
|---|---|
| `junclaw history list [--limit N] [--offset N] [--json]` | List conversation sessions |
| `junclaw history show <session_id> [--limit N] [--offset N] [--json]` | Show messages for a session |

## Data, models, and workspace

### `memory`

| Command | Purpose |
|---|---|
| `junclaw memory stats` | Show resolved memory config and counters |
| `junclaw memory count` | Show total number of memory entries |
| `junclaw memory reindex` | Rebuild the vector index |
| `junclaw memory search "query" --limit 10` | Run retrieval against memory |
| `junclaw memory get <key>` | Show one memory entry |
| `junclaw memory list --category task --limit 20` | List memory entries by category |
| `junclaw memory export-jsonl --limit 1000` | Export a governed, PII-redacted JSONL dataset from memory |
| `junclaw memory hygiene-report --json` | Dry-run exact/normalized duplicate report for memory |
| `junclaw memory drain-outbox` | Drain the durable vector outbox queue |
| `junclaw memory forget <key>` | Delete one memory entry |

`memory export-jsonl` emits one JSON object per line with a stable
`schema_version`, `key`, `category`, `timestamp`, `session_id`, and `content`
schema. Bootstrap/autosave internals are excluded unless `--include-internal`
is passed. Content is PII-redacted by default for DS notebooks, model
evaluation, and external review; use `--include-pii` only for trusted local raw
exports.

`memory hygiene-report` is non-destructive. It scans the selected memory slice
and reports exact duplicates plus normalized duplicates where case and
whitespace differ. It does not delete or rewrite entries.

### `workspace`, `capabilities`, `models`, `migrate`

| Command | Purpose |
|---|---|
| `junclaw workspace edit AGENTS.md` | Open a bootstrap markdown file in `$EDITOR` |
| `junclaw workspace reset-md --dry-run` | Preview workspace markdown reset |
| `junclaw workspace reset-md --include-bootstrap --clear-memory-md` | Reset bundled markdown files and optionally clear extra files |
| `junclaw workspace audit` | Scan workspace files for likely secret leaks (token prefixes, PEM blocks, credentials in URLs, high-entropy strings) |
| `junclaw workspace audit --staged \| --commit <sha> \| --range a..b` | Audit a staged diff, a historical commit, or a git revision range instead of the workspace tree |
| `junclaw workspace audit --json [--only-secrets] [--fail-on <level>]` | Machine-readable output for CI integration; non-zero exit when findings meet the threshold |
| `junclaw workspace audit --llm-triage external` | Re-classify findings via `workspace_audit.llm_triage` or the configured primary LLM provider using privacy-preserving envelopes (no raw secret value leaves the machine) |
| `junclaw workspace audit --llm-provider ollama --llm-model qwen2.5-coder:7b --llm-max-calls 20` | Override the configured audit triage provider, model, and external-call budget for one run |
| `junclaw workspace audit --llm-triage dry-run` | Print the envelopes that would be sent without calling the LLM |
| `junclaw capabilities` | Show a text capability summary |
| `junclaw capabilities --json` | Show a JSON capability manifest |
| `junclaw config show [--json]` | Print the full on-disk config |
| `junclaw config get <path> [--json]` | Read one dotted config value from disk |
| `junclaw models list` | List providers and default models |
| `junclaw models info <model>` | Show model details |
| `junclaw models summary [--json]` | Print the provider/key-safe admin summary used by integrations |
| `junclaw models benchmark` | Run model latency benchmark |
| `junclaw models refresh` | Refresh the model catalog |
| `junclaw migrate openclaw --dry-run` | Preview OpenClaw migration |
| `junclaw migrate openclaw --source /path/to/workspace` | Migrate from a specific source workspace |

Notes:

- `workspace edit` works only with file-based backends such as `markdown` and `hybrid`.
- If bootstrap data is stored in the database backend, the CLI will tell you to use the agent's `memory_store` tool instead.
- The `--json` read-side commands are intended for automation and for NullHub's managed-instance admin API boundary.

## Hardware and automation-facing entry points

### `hardware`

| Command | Purpose |
|---|---|
| `junclaw hardware scan` | Scan connected hardware |
| `junclaw hardware flash <firmware_file> [--target <board>]` | Flash firmware to a device (currently a placeholder command) |
| `junclaw hardware monitor` | Monitor hardware devices (currently a placeholder command) |

### Top-level machine-facing flags

These are more useful for automation, probing, or integrations than for normal day-to-day CLI use:

| Command | Purpose |
|---|---|
| `junclaw --export-manifest` | Export the runtime manifest |
| `junclaw --list-models --provider <name> [--api-key <key>] [--base-url <url>]` | Print model information, including custom OpenAI-compatible endpoints |
| `junclaw --probe-provider-health` | Probe provider health |
| `junclaw --probe-channel-health` | Probe channel health |
| `junclaw --from-json` | Run a JSON-driven entry path |

## Recommended troubleshooting order

1. `junclaw doctor`
2. `junclaw status`
3. `junclaw channel status`
4. `junclaw agent -m "self-check"`
5. If gateway is involved, also run `curl http://127.0.0.1:3000/health`

## Next Steps

- Go to [Usage and Operations](./usage.md) for task-based runtime workflows
- Go to [Configuration](./configuration.md) if a command depends on provider, gateway, or memory settings
- Go to [Development](./development.md) if you plan to change command behavior or update docs alongside code

## Related Pages

- [README](./README.md)
- [Installation](./installation.md)
- [Gateway API](./gateway-api.md)
- [Architecture](./architecture.md)
