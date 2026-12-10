# Usage and Operations

This page focuses on day-to-day commands, service mode, and troubleshooting.

Backward compatibility: `JUNCLAW_*` environment variables take precedence over the legacy `NULLCLAW_*` variables. If `~/.junclaw` does not exist yet, an existing `~/.nullclaw` directory is used as fallback; it is not auto-migrated or deleted. Docker images keep the `/usr/local/bin/nullclaw` symlink.

## Page Guide

**Who this page is for**

- Users running Junclaw day to day from the CLI or service mode
- Operators checking health, restarts, and post-change validation steps
- Troubleshooters narrowing down common startup, model, channel, or gateway issues

**Read this next**

- Open [Commands](./commands.md) if you need a fuller CLI reference beyond the common paths here
- Open [Security](./security.md) before exposing the gateway or widening allowlists and autonomy
- Open [Gateway API](./gateway-api.md) if your operational flow depends on pairing or webhook calls

**If you came from ...**

- [Installation](./installation.md): this page picks up after the binary is installed and ready for first-run checks
- [Configuration](./configuration.md): come here to validate config changes with runtime commands and troubleshooting steps
- [Commands](./commands.md): return here when you want the operational sequence, not just the raw command list

## First-Run Flow

1. Initialize:

```bash
junclaw onboard --interactive
```

2. Send a test message:

```bash
junclaw agent -m "hello junclaw"
```

3. Start long-running gateway:

```bash
junclaw gateway
```

## Command Quick Reference

| Command | Purpose |
|---|---|
| `junclaw onboard --api-key sk-... --provider openrouter` | Quick setup for provider and API key |
| `junclaw onboard --interactive` | Full interactive setup |
| `junclaw onboard --channels-only` | Reconfigure channels and allowlists only |
| `junclaw agent -m "..."` | Single-message mode |
| `junclaw agent` | Interactive mode |
| `junclaw gateway` | Start long-running runtime (default `127.0.0.1:3000`) |
| `junclaw service install` | Install background service |
| `junclaw service start` | Start background service |
| `junclaw service status` | Check service status |
| `junclaw service stop` | Stop background service |
| `junclaw service uninstall` | Uninstall background service |
| `junclaw doctor` | Run diagnostics |
| `junclaw status` | Show global status |
| `junclaw channel status` | Show channel health |
| `junclaw channel start telegram` | Start a specific channel |
| `junclaw migrate openclaw --dry-run` | Dry-run OpenClaw migration |
| `junclaw migrate openclaw` | Execute OpenClaw migration |
| `junclaw history list [--limit N] [--offset N] [--json]` | List conversation sessions |
| `junclaw history show <session_id> [--limit N] [--offset N] [--json]` | Show messages for a session |

## Service Mode Recommendations

For long-running deployments:

- macOS uses `launchctl`.
- Linux uses `systemd --user` when available and falls back to OpenRC or SysVinit when the required runtime is present.
- Windows uses the Service Control Manager.
- If Linux has neither working `systemd --user` nor the required OpenRC/SysVinit support, service subcommands fail; use foreground `junclaw gateway` or another supervisor instead.

```bash
junclaw service install
junclaw service start
junclaw service status
```

Advanced secret delivery:

- The generated service launcher also checks for an executable `~/.junclaw/service-env` helper before starting `junclaw gateway`.
- Use that helper to inject secrets from `dotenvx`, `sops`, or another local secret loader without editing the installed service unit/script.

After significant config changes, restart service:

```bash
junclaw service stop
junclaw service start
```

## Gateway and Pairing

- Default gateway: `127.0.0.1:3000`
- Recommended: keep `gateway.require_pairing = true`
- For public access, prefer tunnel/reverse proxy over direct public bind
- `/pair` is POST-only, uses `X-Pairing-Code`, and can be rate-limited or temporarily locked after repeated invalid attempts

Health check:

```bash
curl http://127.0.0.1:3000/health
```

## FAQ

### 1) Startup fails with config error

Steps:

1. Run `junclaw doctor` for exact error details.
2. Compare with `config.example.json` for key names and nesting.
3. Validate JSON syntax (commas, quotes, braces).

### 2) Model calls fail (401/403)

Common causes:

- API key invalid/expired.
- Provider mismatch (for example, wrong key for selected provider).
- Invalid model route format/string.

Checks:

```bash
junclaw status
```

Then re-run onboarding:

```bash
junclaw onboard --interactive
```

### 3) Channel receives no messages

Check:

- `channels.<name>.accounts.*` token/webhook/account settings.
- Channel-specific allowlist or gating mismatch (`allow_from`, `group_allow_from`, `require_mention`, and similar settings). Empty `allow_from` is not a universal deny switch.
- `junclaw channel status` health output.
- For DingTalk-specific stream and reply-target checks, open
  [DingTalk Ops Readiness](./ops/dingtalk-ops-readiness.md).

### 4) Gateway starts but is unreachable externally

Common causes:

- Still bound to `127.0.0.1`.
- Tunnel/reverse proxy not configured.
- Firewall port not opened.

### 5) Provider returns 429 / "rate limit exceeded"

Common causes:

- Low-quota coding plans may reject tool-heavy agent turns even when plain chat still works.
- Retry pressure is too aggressive for the current provider plan.
- There is no configured fallback when the primary provider hits quota/rate limits.

Checks:

- For foreground runs, start with `junclaw agent --verbose`.
- For service mode, inspect `~/.junclaw/logs/daemon.stdout.log` and `~/.junclaw/logs/daemon.stderr.log`.
- Run `junclaw status` to confirm the current provider/model pair.

When a provider call still fails, the reply names the failure class instead of
showing a generic error: rate limit (including how many retries were used),
overload/5xx, authentication or a missing key, timeout/network, or context
length exceeded. While retries run, Telegram's live draft shows a single
`Retrying (n/m)…` line; it never appears in the final answer.

If the plan is valid but fragile, tune reliability conservatively:

```json
{
  "reliability": {
    "provider_retries": 1,
    "provider_backoff_ms": 3000,
    "fallback_providers": ["openrouter"]
  }
}
```

If you have multiple keys for the same provider, add `reliability.api_keys` so Junclaw can rotate them.

### 6) Local Ollama model says it has no access to `scheduler_tool`

What this usually means:

- The canonical Junclaw tool name is `schedule`.
- Some local Ollama-served models emit `scheduler_tool` or `schedule_tool` instead.
- Current Junclaw builds normalize those Ollama aliases back to `schedule` before dispatch.

Checks:

- Confirm you are running a build that includes the Ollama tool-alias normalization fix.
- Re-run with `junclaw agent --verbose` if you still see `Unknown tool` for a scheduler-related name.
- If you are pinned to an older binary, upgrade before changing your scheduler config. The problem is usually tool-name drift, not a disabled scheduler.

## Post-Change Checklist

After config edits:

```bash
junclaw doctor
junclaw status
junclaw channel status
junclaw agent -m "self-check"
```

For gateway scenarios:

```bash
junclaw gateway
curl http://127.0.0.1:3000/health
```

## Next Steps

- Open [Commands](./commands.md) for less common CLI flows and a broader command catalog
- Review [Security](./security.md) before moving from local-only operation to wider exposure
- Use [Gateway API](./gateway-api.md) when your operational checks include pairing or webhook integrations

## Related Pages

- [Installation](./installation.md)
- [Configuration](./configuration.md)
- [Commands](./commands.md)
- [Security](./security.md)
