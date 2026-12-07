const std = @import("std");
const builtin = @import("builtin");
const compat = @import("compat");
const platform = @import("../../platform.zig");
const providers = @import("../../providers/root.zig");
const redaction = @import("../../redaction.zig");
const security_mod = @import("../dsh_native/tools/security.zig");
const shell_mod = @import("../../tools/shell.zig");
const SecurityPolicy = @import("../../security/policy.zig").SecurityPolicy;

pub const DEFAULT_TIMEOUT_S: u32 = 120;
pub const MAX_TIMEOUT_S: u32 = 86_400;
pub const DEFAULT_MAX_OUTPUT_CHARS: usize = 40_000;
const MAX_PIPE_BUFFER: usize = 2 * 1024 * 1024;

pub const tool_spec = providers.ToolSpec{
    .name = "bash",
    .description = "Run a shell command in the session workspace. Returns combined stdout+stderr and exit status; the process group is killed after timeout_s seconds.",
    .parameters_json =
    \\{"type":"object","properties":{"command":{"type":"string"},"timeout_s":{"type":"integer","description":"seconds before the command is killed (1..86400; default 120)"},"description":{"type":"string","description":"Required: concise active-voice description of what this command does"}},"required":["command","description"],"additionalProperties":false}
    ,
};

pub const Context = struct {
    workspace_dir: []const u8,
    policy: ?*const SecurityPolicy = null,
    allowed_paths: []const []const u8 = &.{},
    redactor: ?*redaction.Redactor = null,
    max_output_chars: usize = DEFAULT_MAX_OUTPUT_CHARS,
    cancel: ?*const std.atomic.Value(bool) = null,
};

pub const Args = struct {
    command: []const u8,
    timeout_s: u32 = DEFAULT_TIMEOUT_S,
};

pub const Result = struct {
    output: []const u8,
    is_error: bool = false,
};

pub const Parsed = union(enum) {
    ok: Args,
    invalid: []const u8,
};

/// Strict validation precedes every policy check and side effect.
pub fn parseArgs(value: std.json.Value) Parsed {
    const object = switch (value) {
        .object => |value_object| value_object,
        else => return .{ .invalid = "bash: arguments must be a JSON object; nothing was run" },
    };
    var iter = object.iterator();
    while (iter.next()) |entry| {
        const key = entry.key_ptr.*;
        if (!std.mem.eql(u8, key, "command") and !std.mem.eql(u8, key, "timeout_s") and !std.mem.eql(u8, key, "description"))
            return .{ .invalid = "bash: unknown argument; nothing was run" };
    }
    const command_value = object.get("command") orelse return .{ .invalid = "bash: missing or invalid argument command; nothing was run" };
    const command = switch (command_value) {
        .string => |text| text,
        else => return .{ .invalid = "bash: command must be a non-empty string; nothing was run" },
    };
    if (command.len == 0) return .{ .invalid = "bash: command must be a non-empty string; nothing was run" };
    const description = object.get("description") orelse return .{ .invalid = "bash: missing or invalid argument description; nothing was run" };
    if (description != .string) return .{ .invalid = "bash: description must be a string; nothing was run" };
    var timeout_s: u32 = DEFAULT_TIMEOUT_S;
    if (object.get("timeout_s")) |timeout| {
        timeout_s = parseTimeout(timeout) orelse {
            if (timeout == .integer or timeout == .string)
                return .{ .invalid = "bash: timeout_s must be between 1 and 86400 seconds; nothing was run" };
            return .{ .invalid = "bash: timeout_s must be a number of seconds; nothing was run" };
        };
    }
    return .{ .ok = .{ .command = command, .timeout_s = timeout_s } };
}

fn parseTimeout(value: std.json.Value) ?u32 {
    return switch (value) {
        .integer => |number| if (number >= 1 and number <= MAX_TIMEOUT_S) @intCast(number) else null,
        .number_string => |raw| parseTimeout(.{ .string = raw }),
        .float => |number| if (std.math.isFinite(number) and number >= 1 and number <= MAX_TIMEOUT_S and @floor(number) == number) @intFromFloat(number) else null,
        .string => |raw| blk: {
            const trimmed = std.mem.trim(u8, raw, " \t\r\n");
            if (trimmed.len == 0) break :blk null;
            for (trimmed) |byte| if (!std.ascii.isDigit(byte)) break :blk null;
            const number = std.fmt.parseInt(u32, trimmed, 10) catch break :blk null;
            break :blk if (number >= 1 and number <= MAX_TIMEOUT_S) number else null;
        },
        else => null,
    };
}

pub fn execute(allocator: std.mem.Allocator, context: Context, args_json: []const u8) !Result {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, args_json, .{}) catch
        return failure(allocator, "bash: arguments are not valid JSON; nothing was run");
    defer parsed.deinit();
    return executeValue(allocator, context, parsed.value);
}

pub fn executeValue(allocator: std.mem.Allocator, context: Context, value: std.json.Value) !Result {
    const args = switch (parseArgs(value)) {
        .ok => |valid| valid,
        .invalid => |message| return failure(allocator, message),
    };
    if (context.policy) |policy| {
        if (security_mod.autonomyDenial(policy)) |denial| return failure(allocator, denial);
        if (security_mod.rateLimitDenial(policy)) |denial| return failure(allocator, denial);
        if (security_mod.commandDenial(policy, args.command)) |denial| return failure(allocator, denial);
    }
    if (comptime builtin.os.tag == .windows)
        return failure(allocator, "bash is unavailable on Windows: this executor requires a POSIX shell");
    const scope: security_mod.Scope = .{ .cwd = context.workspace_dir, .allowed_paths = context.allowed_paths };
    if (!try security_mod.pathAllowed(allocator, scope, "."))
        return failure(allocator, "bash: workspace is outside the allowed path boundary");
    const workspace = try compat.fs.cwd().realpathAlloc(allocator, context.workspace_dir);
    defer allocator.free(workspace);
    const outcome = runPosix(allocator, workspace, args, context) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => |run_error| {
            const message = try std.fmt.allocPrint(allocator, "bash: failed to run command ({s})", .{@errorName(run_error)});
            return .{ .output = message, .is_error = true };
        },
    };
    defer allocator.free(outcome.text);
    return .{ .output = try scrub(allocator, context.redactor, outcome.text), .is_error = outcome.is_error };
}

fn failure(allocator: std.mem.Allocator, message: []const u8) !Result {
    return .{ .output = try allocator.dupe(u8, message), .is_error = true };
}

fn scrub(allocator: std.mem.Allocator, redactor: ?*redaction.Redactor, text: []const u8) ![]u8 {
    const cleaned = try providers.scrubToolOutput(allocator, text);
    if (redactor) |active| {
        defer allocator.free(cleaned);
        return active.redact(allocator, cleaned);
    }
    return cleaned;
}

const Term = union(enum) { exited: u8, signal: std.posix.SIG };
const Outcome = struct { text: []const u8, is_error: bool };

fn runPosix(allocator: std.mem.Allocator, workspace: []const u8, args: Args, context: Context) !Outcome {
    const io = compat.io();
    var env = try safeEnv(allocator);
    defer env.deinit();
    const child = try std.process.spawn(io, .{
        .argv = &.{ "sh", "-c", args.command },
        .cwd = .{ .path = workspace },
        .environ_map = &env,
        .stdin = .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    });
    const pid = child.id.?;
    const stdout = child.stdout.?;
    const stderr = child.stderr.?;
    defer stdout.close(io);
    defer stderr.close(io);
    var reaped = false;
    var finished = false;
    defer if (!finished) {
        std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
        if (!reaped) _ = wait(pid) catch {};
    };
    try setNonBlocking(stdout.handle);
    try setNonBlocking(stderr.handle);
    const started = std.Io.Clock.Timestamp.now(io, .awake);
    const timeout_ns: i96 = @as(i96, args.timeout_s) * std.time.ns_per_s;
    var cancelled = false;
    var output: std.ArrayListUnmanaged(u8) = .empty;
    defer output.deinit(allocator);
    var stdout_open = true;
    var stderr_open = true;
    var term: ?Term = null;
    var timed_out = false;
    var read_buffer: [8192]u8 = undefined;
    while (stdout_open or stderr_open or term == null) {
        const expired = started.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.nanoseconds >= timeout_ns;
        const stop_requested = if (context.cancel) |cancel| cancel.load(.acquire) else false;
        if (!cancelled and !timed_out and (stop_requested or expired)) {
            cancelled = stop_requested;
            timed_out = expired;
            std.posix.kill(-pid, std.posix.SIG.KILL) catch {};
            if (term == null) {
                term = try wait(pid);
                reaped = true;
            }
        }
        if (term == null) {
            if (try tryWait(pid)) |done| {
                term = done;
                reaped = true;
            }
        }
        if (term != null and (timed_out or cancelled)) break;
        var fds = [_]std.posix.pollfd{
            .{ .fd = if (stdout_open) stdout.handle else -1, .events = std.posix.POLL.IN, .revents = 0 },
            .{ .fd = if (stderr_open) stderr.handle else -1, .events = std.posix.POLL.IN, .revents = 0 },
        };
        _ = std.posix.poll(&fds, 10) catch |err| switch (err) {
            error.NetworkDown, error.SystemResources, error.Unexpected => continue,
        };
        for ([_]struct { file: std.Io.File, open: *bool, events: i16 }{
            .{ .file = stdout, .open = &stdout_open, .events = fds[0].revents },
            .{ .file = stderr, .open = &stderr_open, .events = fds[1].revents },
        }) |stream| {
            if (!stream.open.* or (stream.events & (std.posix.POLL.IN | std.posix.POLL.HUP)) == 0) continue;
            const n = stream.file.readStreaming(io, &.{&read_buffer}) catch |err| switch (err) {
                error.WouldBlock => continue,
                error.EndOfStream => {
                    stream.open.* = false;
                    continue;
                },
                else => return err,
            };
            if (n == 0) {
                stream.open.* = false;
            } else {
                try output.appendSlice(allocator, read_buffer[0..n]);
                if (output.items.len > MAX_PIPE_BUFFER) {
                    const excess = output.items.len - MAX_PIPE_BUFFER;
                    std.mem.copyForwards(u8, output.items[0..MAX_PIPE_BUFFER], output.items[excess..]);
                    output.items.len = MAX_PIPE_BUFFER;
                }
            }
        }
    }
    finished = true;
    const elapsed_s = @as(f64, @floatFromInt(started.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.nanoseconds)) / std.time.ns_per_s;
    const is_error = cancelled or timed_out or switch (term.?) {
        .exited => |code| code != 0,
        .signal => true,
    };
    const rendered = try render(allocator, output.items, args.timeout_s, timed_out, cancelled, term.?, elapsed_s, context.max_output_chars);
    return .{ .text = rendered, .is_error = is_error };
}

fn tryWait(pid: std.posix.pid_t) !?Term {
    var status: if (builtin.link_libc) c_int else u32 = undefined;
    const nohang: if (builtin.link_libc) c_int else u32 = std.posix.W.NOHANG;
    while (true) {
        const rc = std.posix.system.waitpid(pid, &status, nohang);
        switch (std.posix.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return null;
                return statusToTerm(status);
            },
            .INTR => continue,
            else => return error.WaitFailed,
        }
    }
}

fn wait(pid: std.posix.pid_t) !Term {
    var status: if (builtin.link_libc) c_int else u32 = undefined;
    while (true) {
        const rc = std.posix.system.waitpid(pid, &status, 0);
        switch (std.posix.errno(rc)) {
            .SUCCESS => return statusToTerm(status),
            .INTR => continue,
            else => return error.WaitFailed,
        }
    }
}

fn statusToTerm(status: if (builtin.link_libc) c_int else u32) Term {
    const raw: u32 = @bitCast(status);
    if (std.posix.W.IFEXITED(raw)) return .{ .exited = @intCast(std.posix.W.EXITSTATUS(raw)) };
    return .{ .signal = std.posix.W.TERMSIG(raw) };
}

fn setNonBlocking(fd: std.posix.fd_t) !void {
    const rc = std.posix.system.fcntl(fd, std.posix.F.GETFL, @as(usize, 0));
    const flags = switch (std.posix.errno(rc)) {
        .SUCCESS => @as(usize, @intCast(rc)),
        else => |err| return std.posix.unexpectedErrno(err),
    };
    switch (std.posix.errno(std.posix.system.fcntl(fd, std.posix.F.SETFL, flags | @as(usize, 1 << @bitOffsetOf(std.posix.O, "NONBLOCK"))))) {
        .SUCCESS => {},
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

fn safeEnv(allocator: std.mem.Allocator) !compat.process.EnvMap {
    var env = compat.process.EnvMap.init(allocator);
    errdefer env.deinit();
    for (shell_mod.SAFE_ENV_VARS) |key| {
        if (platform.getEnvOrNull(allocator, key)) |value| {
            defer allocator.free(value);
            try env.put(key, value);
        }
    }
    return env;
}

fn render(allocator: std.mem.Allocator, raw: []const u8, timeout_s: u32, timed_out: bool, cancelled: bool, term: Term, elapsed_s: f64, cap: usize) ![]u8 {
    const body = try middleTruncate(allocator, raw, cap);
    defer allocator.free(body);
    const marker = if (cancelled)
        try allocator.dupe(u8, "\n[interrupted]")
    else if (timed_out)
        try std.fmt.allocPrint(allocator, "\n[killed after {d}s timeout]", .{timeout_s})
    else switch (term) {
        .exited => |code| try std.fmt.allocPrint(allocator, "\n[exit {d}, {d:.1}s]", .{ code, elapsed_s }),
        .signal => |signal| try std.fmt.allocPrint(allocator, "\n[signal {s}, {d:.1}s]", .{ @tagName(signal), elapsed_s }),
    };
    defer allocator.free(marker);
    return std.mem.concat(allocator, u8, &.{ body, marker });
}

fn middleTruncate(allocator: std.mem.Allocator, raw: []const u8, cap: usize) ![]u8 {
    if (raw.len <= cap) return allocator.dupe(u8, raw);
    const marker = "\n[... output truncated ...]\n";
    if (cap <= marker.len) return allocator.dupe(u8, raw[0..cap]);
    const keep = cap - marker.len;
    const head = keep / 2;
    const tail = keep - head;
    var head_end = head;
    while (head_end > 0 and head_end < raw.len and (raw[head_end] & 0xc0) == 0x80) head_end -= 1;
    var tail_start = raw.len - tail;
    while (tail_start < raw.len and (raw[tail_start] & 0xc0) == 0x80) tail_start += 1;
    return std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ raw[0..head_end], marker, raw[tail_start..] });
}

test "bash truncation preserves UTF-8 boundaries" {
    const raw = "A😀B😃C😄D😁E" ** 8;
    const truncated = try middleTruncate(std.testing.allocator, raw, 48);
    defer std.testing.allocator.free(truncated);
    try std.testing.expect(std.unicode.utf8ValidateSlice(truncated));
    try std.testing.expect(std.mem.indexOf(u8, truncated, "truncated") != null);
}

test "bash truncates output in the middle" {
    const raw = "0123456789abcdefghij" ** 4;
    const truncated = try middleTruncate(std.testing.allocator, raw, 48);
    defer std.testing.allocator.free(truncated);
    try std.testing.expect(std.mem.indexOf(u8, truncated, "012") != null);
    try std.testing.expect(std.mem.indexOf(u8, truncated, "hij") != null);
    try std.testing.expect(std.mem.indexOf(u8, truncated, "truncated") != null);
}

test "bash schema and strict argument validation" {
    try std.testing.expect(std.mem.indexOf(u8, tool_spec.parameters_json, "\"additionalProperties\":false") != null);
    try std.testing.expect(std.mem.indexOf(u8, tool_spec.parameters_json, "\"description\"") != null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cases = [_]struct { json: []const u8, valid: bool }{
        .{ .json = "{\"command\":\"echo ok\",\"description\":\"Print ok\"}", .valid = true },
        .{ .json = "{\"command\":\"echo ok\",\"description\":\"Print ok\",\"timeout_s\":1}", .valid = true },
        .{ .json = "{\"command\":\"echo ok\",\"description\":\"Print ok\",\"timeout_s\":86400}", .valid = true },
        .{ .json = "{\"command\":\"echo ok\",\"description\":\"Print ok\",\"timeout_s\":\"12\"}", .valid = true },
        .{ .json = "{\"command\":\"echo ok\",\"description\":\"Print ok\",\"timeout_s\":0}", .valid = false },
        .{ .json = "{\"command\":\"echo ok\",\"description\":\"Print ok\",\"timeout_s\":-1}", .valid = false },
        .{ .json = "{\"command\":\"echo ok\",\"description\":\"Print ok\",\"timeout_s\":86401}", .valid = false },
        .{ .json = "{\"command\":\"echo ok\",\"description\":\"Print ok\",\"timeout_s\":1.5}", .valid = false },
        .{ .json = "{\"command\":\"echo ok\",\"description\":\"Print ok\",\"timeout_s\":\"soon\"}", .valid = false },
        .{ .json = "{\"command\":\"\",\"description\":\"Print ok\"}", .valid = false },
        .{ .json = "{\"command\":\"echo ok\"}", .valid = false },
        .{ .json = "{\"command\":\"echo ok\",\"description\":\"Print ok\",\"workdir\":\"/\"}", .valid = false },
        .{ .json = "[]", .valid = false },
    };
    for (cases) |case| {
        const value = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), case.json, .{});
        try std.testing.expectEqual(case.valid, parseArgs(value) == .ok);
    }
}

test "invalid bash arguments never create the marker file" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try compat.fs.Dir.wrap(tmp.dir).realpathAlloc(allocator, ".");
    defer allocator.free(workspace);
    const marker = try std.fs.path.join(allocator, &.{ workspace, "must-not-exist" });
    defer allocator.free(marker);
    const command = try std.fmt.allocPrint(allocator, "touch {s}", .{marker});
    defer allocator.free(command);
    const invalid_timeouts = [_][]const u8{ "0", "-1", "86401", "\"soon\"", "1.5" };
    for (invalid_timeouts) |timeout| {
        const json = try std.fmt.allocPrint(allocator, "{{\"command\":\"{s}\",\"description\":\"Create marker\",\"timeout_s\":{s}}}", .{ command, timeout });
        defer allocator.free(json);
        const result = try execute(allocator, .{ .workspace_dir = workspace }, json);
        defer allocator.free(result.output);
        try std.testing.expect(result.is_error);
        try std.testing.expect(std.mem.indexOf(u8, result.output, "timeout_s") != null);
        try std.testing.expectError(error.FileNotFound, compat.fs.accessAbsolute(marker, .{}));
    }
}

test "read_only policy denies every bash command" {
    const allocator = std.testing.allocator;
    var policy = SecurityPolicy{ .autonomy = .read_only };
    const result = try execute(allocator, .{ .workspace_dir = ".", .policy = &policy }, "{\"command\":\"echo never\",\"description\":\"Print text\"}");
    defer allocator.free(result.output);
    try std.testing.expect(result.is_error);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "read-only") != null);
}

test "allowed_commands and high risk policy deny disallowed commands" {
    const allocator = std.testing.allocator;
    var allowed = SecurityPolicy{ .autonomy = .supervised, .allowed_commands = &.{"echo"} };
    const denied = try execute(allocator, .{ .workspace_dir = ".", .policy = &allowed }, "{\"command\":\"rm file.txt\",\"description\":\"Delete file\"}");
    defer allocator.free(denied.output);
    try std.testing.expect(denied.is_error);
    var high_risk = SecurityPolicy{ .autonomy = .supervised, .allowed_commands = &.{"rm"} };
    const blocked = try execute(allocator, .{ .workspace_dir = ".", .policy = &high_risk }, "{\"command\":\"rm -rf /tmp/example\",\"description\":\"Delete tree\"}");
    defer allocator.free(blocked.output);
    try std.testing.expect(blocked.is_error);
}

test "POSIX bash runs in workspace with scrubbed output" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try compat.fs.Dir.wrap(tmp.dir).realpathAlloc(allocator, ".");
    defer allocator.free(workspace);
    const result = try execute(allocator, .{ .workspace_dir = workspace }, "{\"command\":\"pwd; printf '%s' sk-test-secret-value\",\"description\":\"Check cwd and scrubbed output\"}");
    defer allocator.free(result.output);
    try std.testing.expect(!result.is_error);
    try std.testing.expect(std.mem.indexOf(u8, result.output, workspace) != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "sk-test-secret-value") == null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "[REDACTED]") != null);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "[exit 0,") != null);
}

test "POSIX bash child cannot inherit provider secrets" {
    if (comptime builtin.os.tag == .windows or !builtin.link_libc) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try compat.fs.Dir.wrap(tmp.dir).realpathAlloc(allocator, ".");
    defer allocator.free(workspace);
    var env_guard = try platform.TestEnvGuard.capture(allocator, &.{"FREEHAND_TEST_SECRET"});
    defer env_guard.deinit();
    try platform.setProcessEnv(allocator, "FREEHAND_TEST_SECRET", "test-secret-value");
    const result = try execute(allocator, .{ .workspace_dir = workspace }, "{\"command\":\"printf '%s' \\\"$FREEHAND_TEST_SECRET\\\"\",\"description\":\"Check child environment\"}");
    defer allocator.free(result.output);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "test-secret-value") == null);
}

test "POSIX bash timeout also closes pipes held by a background child" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try compat.fs.Dir.wrap(tmp.dir).realpathAlloc(allocator, ".");
    defer allocator.free(workspace);
    const result = try execute(allocator, .{ .workspace_dir = workspace }, "{\"command\":\"sleep 10 &\",\"description\":\"Leave a background pipe holder\",\"timeout_s\":1}");
    defer allocator.free(result.output);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "[killed after 1s timeout]") != null);
}

test "POSIX bash kills the process group on timeout" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const workspace = try compat.fs.Dir.wrap(tmp.dir).realpathAlloc(allocator, ".");
    defer allocator.free(workspace);
    const result = try execute(allocator, .{ .workspace_dir = workspace }, "{\"command\":\"sleep 10\",\"description\":\"Wait past timeout\",\"timeout_s\":1}");
    defer allocator.free(result.output);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "[killed after 1s timeout]") != null);
}

test "Windows bash reports unsupported platform" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const result = try execute(std.testing.allocator, .{ .workspace_dir = "." }, "{\"command\":\"echo never\",\"description\":\"Print text\"}");
    defer std.testing.allocator.free(result.output);
    try std.testing.expect(result.is_error);
    try std.testing.expect(std.mem.indexOf(u8, result.output, "Windows") != null);
}
