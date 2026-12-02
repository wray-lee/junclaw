//! Built-in filesystem tools: `read`, `write`, `edit`, `grep`, `glob`
//! (design §1.2 B25b).
//!
//! Model-visible names, descriptions and input schemas come from
//! `generated/tool_schemas.zig`; result text comes from
//! `generated/tool_render.zig`. Paths expand a leading `~`/`~/` to the host
//! home (Windows also `~\`), then resolve against the session cwd; every tool
//! refuses a resolved path outside the workspace/allowed_paths boundary
//! (see `security.zig`), and `dsh_sandbox = read-only` refuses mutations.
//!
//! Bounded deviations from dsh, all documented at their sites: `grep` matches
//! literal text instead of a regex/ripgrep process, file reads buffer the whole
//! file (64 MiB cap), and the walker approximates ripgrep's ignore/symlink
//! defaults.

const builtin = @import("builtin");
const std = @import("std");
const compat = @import("compat");
const fs_compat = @import("../../../fs_compat.zig");
const context_mod = @import("../context.zig");
const generated = @import("../generated/tool_schemas.zig");
const platform = @import("../../../platform.zig");
const render = @import("../generated/tool_render.zig");
const registry = @import("registry.zig");
const security_mod = @import("security.zig");
const types = @import("../types.zig");

const Allocator = std.mem.Allocator;
const Value = std.json.Value;

pub const read_limit: usize = 2000;
pub const read_max_line_length: usize = 2000;
pub const read_max_bytes: usize = 50 * 1024;
pub const grep_max_matches: usize = 250;
pub const grep_max_line_bytes: usize = 2000;
pub const glob_max_results: usize = 100;

/// One buffered read; larger files fail with `FS_TOO_LARGE` instead of
/// streaming. shortcut: whole-file buffering, upgrade to a streaming reader
/// when multi-hundred-MB reads are expected.
const max_file_bytes: usize = 64 * 1024 * 1024;

/// dsh spill markers this build mirrors (`spill-local`).
const spill_retrieval_hint = "Use read with offset/limit, or grep this path to search within it.";
const vcs_dir_names = [_][]const u8{ ".git", ".svn", ".hg", ".bzr", ".jj", ".sl" };

/// Session-scoped tool context. `cwd` must be absolute; `spill_dir` is where
/// over-cap search results are saved (created on demand, best effort).
pub const Builtins = struct {
    cwd: []const u8,
    spill_dir: []const u8,
    /// `autonomy.allowed_paths`: extra directories the agent may touch.
    allowed_paths: []const []const u8 = &.{},
    /// `dsh_sandbox`; `read-only` refuses write/edit.
    sandbox: context_mod.SandboxMode = .workspace_write,
    spill_seq: std.atomic.Value(u32) = std.atomic.Value(u32).init(0),

    fn scope(self: *const Builtins) security_mod.Scope {
        return .{ .cwd = self.cwd, .allowed_paths = self.allowed_paths, .read_root = self.spill_dir };
    }

    pub const Handlers = struct {
        read: registry.Handler,
        write: registry.Handler,
        edit: registry.Handler,
        grep: registry.Handler,
        glob: registry.Handler,
    };

    /// Handlers borrow `self`; keep the Builtins value pinned for their lifetime.
    pub fn handlers(self: *Builtins) Handlers {
        const context: ?*anyopaque = @ptrCast(self);
        return .{
            .read = .{ .context = context, .call = readHandler },
            .write = .{ .context = context, .call = writeHandler },
            .edit = .{ .context = context, .call = editHandler },
            .grep = .{ .context = context, .call = grepHandler },
            .glob = .{ .context = context, .call = globHandler },
        };
    }

    /// Register the five filesystem tools under their generated dsh names.
    /// `bash` is a separate built-in and is not registered here.
    pub fn register(self: *Builtins, reg: *registry.Registry, allocator: Allocator) !void {
        const h = self.handlers();
        try reg.register(allocator, .{
            .name = generated.read.name,
            .description = generated.read.description,
            .input_schema_json = generated.read.input_schema_json,
            .handler = h.read,
        });
        try reg.register(allocator, .{
            .name = generated.write.name,
            .description = generated.write.description,
            .input_schema_json = generated.write.input_schema_json,
            .handler = h.write,
        });
        try reg.register(allocator, .{
            .name = generated.edit.name,
            .description = generated.edit.description,
            .input_schema_json = generated.edit.input_schema_json,
            .handler = h.edit,
        });
        try reg.register(allocator, .{
            .name = generated.grep.name,
            .description = generated.grep.description,
            .input_schema_json = generated.grep.input_schema_json,
            .handler = h.grep,
        });
        try reg.register(allocator, .{
            .name = generated.glob.name,
            .description = generated.glob.description,
            .input_schema_json = generated.glob.input_schema_json,
            .handler = h.glob,
        });
    }
};

// ---------------------------------------------------------------------------
// Handler entry points

fn readHandler(context: ?*anyopaque, allocator: Allocator, args: Value) anyerror!registry.ToolResult {
    const self: *Builtins = @ptrCast(@alignCast(context.?));
    return runRead(self, allocator, args);
}

fn writeHandler(context: ?*anyopaque, allocator: Allocator, args: Value) anyerror!registry.ToolResult {
    const self: *Builtins = @ptrCast(@alignCast(context.?));
    return runWrite(self, allocator, args);
}

fn editHandler(context: ?*anyopaque, allocator: Allocator, args: Value) anyerror!registry.ToolResult {
    const self: *Builtins = @ptrCast(@alignCast(context.?));
    return runEdit(self, allocator, args);
}

fn grepHandler(context: ?*anyopaque, allocator: Allocator, args: Value) anyerror!registry.ToolResult {
    const self: *Builtins = @ptrCast(@alignCast(context.?));
    return runGrep(self, allocator, args);
}

fn globHandler(context: ?*anyopaque, allocator: Allocator, args: Value) anyerror!registry.ToolResult {
    const self: *Builtins = @ptrCast(@alignCast(context.?));
    return runGlob(self, allocator, args);
}

// ---------------------------------------------------------------------------
// Result and argument helpers

fn failure(allocator: Allocator, name: []const u8, code: []const u8, text: []const u8) !registry.ToolResult {
    return failureWithContent(allocator, name, code, text, text);
}

fn failureWithContent(
    allocator: Allocator,
    name: []const u8,
    code: []const u8,
    reason: []const u8,
    text: []const u8,
) !registry.ToolResult {
    const blocks = try allocator.alloc(types.ContentBlock, 1);
    blocks[0] = .{ .text = text };
    return .{ .failure = .{
        .error_info = .{ .name = name, .code = code, .reason = reason },
        .content = blocks,
    } };
}

/// dsh custom argument validation throws `ToolArgsError`, whose constructor
/// prefixes `invalid arguments: ` and whose pipeline result is
/// `Error: <reason>` with error_info `ToolArgsError`/`INVALID_ARGS`
/// (`packages/core/tools/src/schema.ts:462-468`, `pipeline.ts:779-787`).
fn invalidArg(allocator: Allocator, violation: []const u8) !registry.ToolResult {
    const reason = try std.fmt.allocPrint(allocator, "invalid arguments: {s}", .{violation});
    const text = try std.fmt.allocPrint(allocator, "Error: {s}", .{reason});
    return failureWithContent(allocator, "ToolArgsError", "INVALID_ARGS", reason, text);
}

fn fsFailure(allocator: Allocator, code: []const u8, text: []const u8) !registry.ToolResult {
    return failure(allocator, "FsError", code, text);
}

fn fsFailureFor(allocator: Allocator, verb: []const u8, path: []const u8, err: anyerror) !registry.ToolResult {
    const detail: []const u8 = switch (err) {
        error.FileNotFound => "not found",
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.IsDir => "is a directory",
        error.NotDir => "not a directory",
        else => @errorName(err),
    };
    const text = try std.fmt.allocPrint(allocator, "cannot {s} \"{s}\": {s}", .{ verb, path, detail });
    return fsFailure(allocator, fsCodeFor(err), text);
}

fn fsCodeFor(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "FS_NOT_FOUND",
        error.AccessDenied, error.PermissionDenied => "FS_PERMISSION_DENIED",
        error.StreamTooLong => "FS_TOO_LARGE",
        error.IsDir, error.NotDir => "FS_NOT_REGULAR_FILE",
        else => "FS_IO_ERROR",
    };
}

fn outsideDenial(allocator: Allocator, verb: []const u8, path: []const u8) !registry.ToolResult {
    const text = try std.fmt.allocPrint(allocator, "cannot {s} \"{s}\": resolved path is outside the session working directory", .{ verb, path });
    return fsFailure(allocator, "FS_SANDBOX_DENIED", text);
}

fn readOnlyDenial(allocator: Allocator, verb: []const u8, path: []const u8) !registry.ToolResult {
    const text = try std.fmt.allocPrint(allocator, "cannot {s} \"{s}\": sandbox policy is read-only", .{ verb, path });
    return fsFailure(allocator, "FS_SANDBOX_DENIED", text);
}

fn field(args: Value, name: []const u8) ?Value {
    return switch (args) {
        .object => |object| object.get(name),
        else => null,
    };
}

fn stringField(args: Value, name: []const u8) ?[]const u8 {
    const value = field(args, name) orelse return null;
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn boolField(args: Value, name: []const u8) ?bool {
    const value = field(args, name) orelse return null;
    return switch (value) {
        .bool => |flag| flag,
        else => null,
    };
}

fn positiveArg(args: Value, name: []const u8, default: u64) ?u64 {
    const value = field(args, name) orelse return default;
    return switch (value) {
        .integer => |number| if (number >= 1) @intCast(number) else null,
        .float => |number| if (std.math.isFinite(number) and number >= 1 and number <= @as(f64, @floatFromInt(std.math.maxInt(u64))) and @floor(number) == number)
            @intFromFloat(number)
        else
            null,
        else => null,
    };
}

fn blank(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t\r\n").len == 0;
}

// ---------------------------------------------------------------------------
// Path helpers

/// dsh fs-local `expandHomePrefix` (packages/fs/fs-local/src/fsio.ts): only a
/// leading `~`, `~/` — and on Windows `~\` — expands to the host home; a
/// mid-path `~` or a `~user` segment stays literal. Returns `input` itself
/// (not a copy) when nothing expands.
fn expandHomePrefix(allocator: Allocator, input: []const u8, home: []const u8) ![]const u8 {
    // An empty home would turn "~/x" into a root-relative path; keep it literal.
    if (home.len == 0) return input;
    const rest: ?[]const u8 = if (std.mem.eql(u8, input, "~"))
        input[1..]
    else if (std.mem.startsWith(u8, input, "~/"))
        input[1..]
    else if (comptime builtin.os.tag == .windows)
        (if (std.mem.startsWith(u8, input, "~\\")) input[1..] else null)
    else
        null;
    if (rest) |suffix| return std.fmt.allocPrint(allocator, "{s}{s}", .{ home, suffix });
    return input;
}

/// Resolve a leading `~` against the runtime home, then leave the path alone.
fn expandHome(allocator: Allocator, input: []const u8) ![]const u8 {
    if (input.len == 0 or input[0] != '~') return input;
    const home = platform.getHomeDir(allocator) catch return input;
    defer allocator.free(home);
    return expandHomePrefix(allocator, input, home);
}

fn resolvePath(allocator: Allocator, cwd: []const u8, input: []const u8) ![]u8 {
    const expanded = try expandHome(allocator, input);
    if (std.fs.path.isAbsolute(expanded)) return std.fs.path.resolve(allocator, &.{expanded});
    return std.fs.path.resolve(allocator, &.{ cwd, expanded });
}

fn relativeDisplay(allocator: Allocator, cwd: []const u8, absolute: []const u8) ![]const u8 {
    const rel = compat.fs.path.relative(allocator, cwd, absolute) catch return absolute;
    if (rel.len == 0) return ".";
    if (std.mem.eql(u8, rel, "..")) return absolute;
    if (std.mem.startsWith(u8, rel, ".." ++ std.fs.path.sep_str)) return absolute;
    return rel;
}

fn childPath(allocator: Allocator, dir: []const u8, name: []const u8) ![]u8 {
    return std.fs.path.join(allocator, &.{ dir, name });
}

fn fileKind(path: []const u8) !?std.Io.File.Kind {
    const file = fs_compat.openPath(path, .{}) catch |err| switch (err) {
        error.FileNotFound => return null,
        error.IsDir => return .directory,
        else => return err,
    };
    defer file.close();
    const stat = try file.stat();
    return stat.kind;
}

// ---------------------------------------------------------------------------
// read

fn runRead(self: *Builtins, allocator: Allocator, args: Value) !registry.ToolResult {
    const file_path = stringField(args, "file_path") orelse
        return invalidArg(allocator, render.edit.error_empty_path);
    if (blank(file_path)) return invalidArg(allocator, render.edit.error_empty_path);

    const offset = positiveArg(args, "offset", 1) orelse
        return invalidArg(allocator, try std.fmt.allocPrint(allocator, render.read.error_positive_integer, .{"offset"}));
    const limit = positiveArg(args, "limit", read_limit) orelse
        return invalidArg(allocator, try std.fmt.allocPrint(allocator, render.read.error_positive_integer, .{"limit"}));
    if (limit > read_limit) {
        return invalidArg(allocator, try std.fmt.allocPrint(allocator, render.read.error_limit_max, .{read_limit}));
    }

    const cwd = try std.fs.path.resolve(allocator, &.{self.cwd});
    const absolute = try resolvePath(allocator, cwd, file_path);
    // The security gate must see the same expanded path that resolution used,
    // or "~/…" would be judged against the cwd instead of the home it names.
    if (!try security_mod.readPathAllowed(allocator, self.scope(), try expandHome(allocator, file_path))) {
        return outsideDenial(allocator, "read", absolute);
    }
    const kind = fileKind(absolute) catch |err| return fsFailureFor(allocator, "read", absolute, err);
    if (kind == null) {
        return fsFailure(allocator, "FS_NOT_FOUND", try std.fmt.allocPrint(allocator, "cannot read \"{s}\": not found", .{absolute}));
    }
    if (kind.? != .file) {
        return fsFailure(allocator, "FS_NOT_REGULAR_FILE", try std.fmt.allocPrint(allocator, "cannot read \"{s}\": not a regular file", .{absolute}));
    }

    const file = fs_compat.openPath(absolute, .{}) catch |err|
        return fsFailureFor(allocator, "read", absolute, err);
    defer file.close();
    const data = file.readToEndAlloc(allocator, max_file_bytes) catch |err| switch (err) {
        error.StreamTooLong => return fsFailure(allocator, "FS_TOO_LARGE", try std.fmt.allocPrint(allocator, "cannot read \"{s}\": file is larger than {d} bytes", .{ absolute, max_file_bytes })),
        else => return fsFailureFor(allocator, "read", absolute, err),
    };
    if (!std.unicode.utf8ValidateSlice(data)) {
        return fsFailure(allocator, "FS_NOT_TEXT", try std.fmt.allocPrint(allocator, "cannot read \"{s}\": file is not valid UTF-8 text", .{absolute}));
    }

    var body: std.ArrayListUnmanaged(u8) = .empty;
    var total_lines: usize = 0;
    var selected: usize = 0;
    var output_bytes: usize = 0;
    var truncated_by_bytes = false;
    var last_number: usize = @intCast(offset - 1);
    var selected_lines = std.json.Array.init(allocator);

    var line_start: usize = 0;
    while (line_start < data.len) {
        const newline = std.mem.indexOfScalarPos(u8, data, line_start, '\n');
        const line_end = newline orelse data.len;
        var line = data[line_start..line_end];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        total_lines += 1;

        if (!truncated_by_bytes and total_lines >= offset and selected < limit) {
            const text = try truncateLine(allocator, line, read_max_line_length);
            const bytes = text.len + (if (selected > 0) @as(usize, 1) else 0);
            if (output_bytes + bytes > read_max_bytes) {
                truncated_by_bytes = true;
            } else {
                output_bytes += bytes;
                if (selected > 0) try body.append(allocator, '\n');
                try body.appendSlice(allocator, try std.fmt.allocPrint(allocator, "{d}: {s}", .{ total_lines, text }));
                try selected_lines.append(try lineMetaValue(allocator, total_lines, text));
                selected += 1;
                last_number = total_lines;
            }
        }

        if (newline == null) break;
        line_start = line_end + 1;
    }

    if (!truncated_by_bytes and offset > total_lines and !(total_lines == 0 and offset == 1)) {
        return fsFailure(allocator, "FS_NOT_FOUND", try std.fmt.allocPrint(allocator, render.read.out_of_range, .{ offset, absolute, total_lines }));
    }

    const footer = if (truncated_by_bytes)
        try std.fmt.allocPrint(allocator, render.read.capped_footer, .{ offset, last_number, last_number + 1 })
    else if (last_number < total_lines)
        try std.fmt.allocPrint(allocator, render.read.showing_footer, .{ offset, last_number, total_lines, last_number + 1 })
    else
        try std.fmt.allocPrint(allocator, render.read.eof_footer, .{total_lines});

    if (body.items.len > 0) try body.appendSlice(allocator, "\n\n");
    try body.appendSlice(allocator, footer);

    var meta: std.json.ObjectMap = .empty;
    try meta.put(allocator, "path", .{ .string = absolute });
    try meta.put(allocator, "offset", .{ .integer = @intCast(offset) });
    try meta.put(allocator, "lines", .{ .array = selected_lines });
    try meta.put(allocator, "totalLines", .{ .integer = @intCast(total_lines) });
    return successTextWithMeta(
        allocator,
        try std.fmt.allocPrint(allocator, render.read.envelope, .{ absolute, body.items }),
        .{ .object = meta },
    );
}

fn lineMetaValue(allocator: Allocator, number: usize, text: []const u8) !Value {
    var object: std.json.ObjectMap = .empty;
    try object.put(allocator, "number", .{ .integer = @intCast(number) });
    try object.put(allocator, "text", .{ .string = text });
    return .{ .object = object };
}

fn successText(allocator: Allocator, text: []const u8) !registry.ToolResult {
    return successTextWithMeta(allocator, text, null);
}

fn successTextWithMeta(allocator: Allocator, text: []const u8, meta: ?Value) !registry.ToolResult {
    const blocks = try allocator.alloc(types.ContentBlock, 1);
    blocks[0] = .{ .text = text };
    return .{ .success = .{ .content = blocks, .meta = meta } };
}

/// Truncate to `max_chars` Unicode scalar values, appending dsh's suffix.
fn truncateLine(allocator: Allocator, line: []const u8, max_chars: usize) ![]const u8 {
    var count: usize = 0;
    var index: usize = 0;
    while (index < line.len) {
        if (count == max_chars) {
            return std.fmt.allocPrint(allocator, render.read.line_truncated, .{ line[0..index], max_chars });
        }
        const length = std.unicode.utf8ByteSequenceLength(line[index]) catch 1;
        index += length;
        count += 1;
    }
    return line;
}

// ---------------------------------------------------------------------------
// write

fn runWrite(self: *Builtins, allocator: Allocator, args: Value) !registry.ToolResult {
    const file_path = stringField(args, "file_path") orelse
        return invalidArg(allocator, render.edit.error_empty_path);
    if (blank(file_path)) return invalidArg(allocator, render.edit.error_empty_path);
    const content = stringField(args, "content") orelse
        return invalidArg(allocator, "content must be a string");

    const cwd = try std.fs.path.resolve(allocator, &.{self.cwd});
    const absolute = try resolvePath(allocator, cwd, file_path);
    if (self.sandbox == .read_only) return readOnlyDenial(allocator, "write", file_path);
    if (!try security_mod.pathAllowed(allocator, self.scope(), try expandHome(allocator, file_path))) {
        return outsideDenial(allocator, "write", absolute);
    }

    const existed = blk: {
        const kind = fileKind(absolute) catch |err| return fsFailureFor(allocator, "write", absolute, err) catch return err;
        if (kind == null) break :blk false;
        if (kind.? != .file) {
            return fsFailure(allocator, "FS_NOT_REGULAR_FILE", try std.fmt.allocPrint(allocator, "cannot write \"{s}\": not a regular file", .{absolute}));
        }
        break :blk true;
    };

    if (std.fs.path.dirname(absolute)) |parent| {
        fs_compat.makePath(parent) catch |err| return fsFailureFor(allocator, "write", absolute, err);
    }

    const file = fs_compat.createPath(absolute, .{ .truncate = true }) catch |err|
        return fsFailureFor(allocator, "write", absolute, err);
    defer file.close();
    file.writeAll(content) catch |err| return fsFailureFor(allocator, "write", absolute, err);
    file.sync() catch |err| return fsFailureFor(allocator, "write", absolute, err);

    const verb = if (existed) render.write.updated_verb else render.write.created_verb;
    var meta: std.json.ObjectMap = .empty;
    try meta.put(allocator, "operation", .{ .string = if (existed) "update" else "create" });
    try meta.put(allocator, "path", .{ .string = absolute });
    // shortcut: update diffs are always empty until edit/write hunk rendering lands.
    try meta.put(allocator, "diffs", .{ .array = std.json.Array.init(allocator) });
    return successTextWithMeta(
        allocator,
        try std.fmt.allocPrint(allocator, render.write.output_envelope, .{ absolute, verb }),
        .{ .object = meta },
    );
}

// ---------------------------------------------------------------------------
// edit

fn runEdit(self: *Builtins, allocator: Allocator, args: Value) !registry.ToolResult {
    const file_path = stringField(args, "file_path") orelse
        return invalidArg(allocator, render.edit.error_empty_path);
    if (blank(file_path)) return invalidArg(allocator, render.edit.error_empty_path);
    const old_string = stringField(args, "old_string") orelse
        return invalidArg(allocator, render.edit.error_empty_old);
    if (old_string.len == 0) return invalidArg(allocator, render.edit.error_empty_old);
    const new_string = stringField(args, "new_string") orelse
        return invalidArg(allocator, "new_string must be a string");
    if (std.mem.eql(u8, old_string, new_string)) return invalidArg(allocator, render.edit.error_equal);
    const replace_all = boolField(args, "replace_all") orelse false;

    const cwd = try std.fs.path.resolve(allocator, &.{self.cwd});
    const absolute = try resolvePath(allocator, cwd, file_path);
    if (self.sandbox == .read_only) return readOnlyDenial(allocator, "edit", file_path);
    if (!try security_mod.pathAllowed(allocator, self.scope(), try expandHome(allocator, file_path))) {
        return outsideDenial(allocator, "edit", absolute);
    }

    const file = fs_compat.openPath(absolute, .{}) catch |err| switch (err) {
        error.FileNotFound => return fsFailure(allocator, "FS_NOT_FOUND", try std.fmt.allocPrint(allocator, "cannot edit \"{s}\": not found", .{absolute})),
        else => return fsFailureFor(allocator, "edit", absolute, err),
    };
    defer file.close();
    const stat = file.stat() catch |err| return fsFailureFor(allocator, "edit", absolute, err);
    if (stat.kind != .file) {
        return fsFailure(allocator, "FS_NOT_REGULAR_FILE", try std.fmt.allocPrint(allocator, "cannot edit \"{s}\": not a regular file", .{absolute}));
    }
    const raw = file.readToEndAlloc(allocator, max_file_bytes) catch |err| switch (err) {
        error.StreamTooLong => return fsFailure(allocator, "FS_TOO_LARGE", try std.fmt.allocPrint(allocator, "cannot edit \"{s}\": file is larger than {d} bytes", .{ absolute, max_file_bytes })),
        else => return fsFailureFor(allocator, "edit", absolute, err),
    };
    if (!std.unicode.utf8ValidateSlice(raw)) {
        return fsFailure(allocator, "FS_NOT_TEXT", try std.fmt.allocPrint(allocator, "cannot edit \"{s}\": file is not valid UTF-8 text", .{absolute}));
    }

    const crlf = usesCrlfLineEndings(raw);
    const content = try normalizeCrlf(allocator, raw);
    const old_norm = try normalizeCrlf(allocator, old_string);
    const new_norm = try normalizeCrlf(allocator, new_string);
    if (old_norm.len == 0) return invalidArg(allocator, render.edit.error_empty_old);

    const matches = countOccurrences(content, old_norm);
    if (matches == 0) {
        return fsFailure(allocator, "FS_EDIT_NOT_FOUND", try std.fmt.allocPrint(allocator, "old_string was not found in \"{s}\"", .{absolute}));
    }
    if (!replace_all and matches > 1) {
        return fsFailure(allocator, "FS_AMBIGUOUS_EDIT", try std.fmt.allocPrint(allocator, "old_string matched {d} times in \"{s}\"; provide a more specific old_string or set replace_all to true", .{ matches, absolute }));
    }

    const replaced = if (replace_all)
        try replaceEvery(allocator, content, old_norm, new_norm)
    else
        try replaceFirst(allocator, content, old_norm, new_norm);
    const output = if (crlf) try restoreCrlf(allocator, replaced) else replaced;
    try writeAtomic(allocator, absolute, output);

    const text = if (replace_all)
        try std.fmt.allocPrint(allocator, render.edit.success_all, .{absolute})
    else
        try std.fmt.allocPrint(allocator, render.edit.success_single, .{absolute});
    return successText(allocator, text);
}

/// dsh `detectLineEndings` (packages/fs/fs-local/src/fsio.ts:687-691): the
/// first 4096 bytes decide, and CRLF wins only when CRLF pairs outnumber lone
/// LF bytes. Using "any CRLF" instead would rewrite mixed-EOL files wholesale.
fn usesCrlfLineEndings(raw: []const u8) bool {
    const sample = raw[0..@min(raw.len, 4096)];
    var total_lf: usize = 0;
    var crlf: usize = 0;
    for (sample, 0..) |byte, index| {
        if (byte != '\n') continue;
        total_lf += 1;
        if (index > 0 and sample[index - 1] == '\r') crlf += 1;
    }
    return crlf > total_lf - crlf;
}

fn normalizeCrlf(allocator: Allocator, text: []const u8) ![]const u8 {
    if (std.mem.indexOf(u8, text, "\r\n") == null) return text;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var index: usize = 0;
    while (index < text.len) {
        if (text[index] == '\r' and index + 1 < text.len and text[index + 1] == '\n') {
            try out.append(allocator, '\n');
            index += 2;
        } else {
            try out.append(allocator, text[index]);
            index += 1;
        }
    }
    return out.toOwnedSlice(allocator);
}

fn restoreCrlf(allocator: Allocator, text: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (text) |byte| {
        if (byte == '\n') try out.append(allocator, '\r');
        try out.append(allocator, byte);
    }
    return out.toOwnedSlice(allocator);
}

fn countOccurrences(haystack: []const u8, needle: []const u8) usize {
    var count: usize = 0;
    var index: usize = 0;
    while (std.mem.indexOfPos(u8, haystack, index, needle)) |position| {
        count += 1;
        index = position + needle.len;
    }
    return count;
}

fn replaceFirst(allocator: Allocator, content: []const u8, old: []const u8, new: []const u8) ![]const u8 {
    const position = std.mem.indexOf(u8, content, old).?;
    var out = try allocator.alloc(u8, content.len - old.len + new.len);
    @memcpy(out[0..position], content[0..position]);
    @memcpy(out[position..][0..new.len], new);
    @memcpy(out[position + new.len ..], content[position + old.len ..]);
    return out;
}

fn replaceEvery(allocator: Allocator, content: []const u8, old: []const u8, new: []const u8) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var index: usize = 0;
    while (std.mem.indexOfPos(u8, content, index, old)) |position| {
        try out.appendSlice(allocator, content[index..position]);
        try out.appendSlice(allocator, new);
        index = position + old.len;
    }
    try out.appendSlice(allocator, content[index..]);
    return out.toOwnedSlice(allocator);
}

/// Write beside the target then rename over it, so a failed write cannot
/// truncate the original.
fn writeAtomic(allocator: Allocator, path: []const u8, bytes: []const u8) !void {
    const directory = std.fs.path.dirname(path) orelse ".";
    const temp_name = try std.fmt.allocPrint(allocator, "dsh-edit-{x}.tmp", .{compat.crypto.random.int(u64)});
    const temp_path = try std.fs.path.join(allocator, &.{ directory, temp_name });
    {
        const file = try fs_compat.createPath(temp_path, .{ .truncate = true });
        errdefer fs_compat.deletePath(temp_path) catch {};
        defer file.close();
        try file.writeAll(bytes);
        try file.sync();
    }
    fs_compat.renamePath(temp_path, path) catch |err| {
        fs_compat.deletePath(temp_path) catch {};
        return err;
    };
}

// ---------------------------------------------------------------------------
// grep

const GrepMatch = struct {
    path: []const u8,
    line_number: usize,
    line: []const u8,
};

const GrepWalk = struct {
    allocator: Allocator,
    cwd: []const u8,
    pattern: []const u8,
    include: []const []const u8,
    matches: *std.ArrayListUnmanaged(GrepMatch),
};

fn runGrep(self: *Builtins, allocator: Allocator, args: Value) !registry.ToolResult {
    const pattern = stringField(args, "pattern") orelse
        return invalidArg(allocator, "pattern must be a non-empty string");
    if (pattern.len == 0) return invalidArg(allocator, "pattern must be a non-empty string");
    const path_arg = stringField(args, "path");
    if (path_arg) |path| {
        if (blank(path)) return invalidArg(allocator, "path must be a non-empty string when given");
    }
    // Upstream parseGrepArgs (grep.ts): an exact empty `include` is treated as
    // omitted; whitespace-only values remain invalid.
    const include_arg = stringField(args, "include");
    const include: ?[]const u8 = if (include_arg) |value| (if (value.len == 0) null else value) else null;
    if (include) |value| {
        if (blank(value)) return invalidArg(allocator, "include must be a non-empty glob when given");
        // dsh `validateInclude`: exactly one positive glob. `!` negation and a
        // top-level comma list are argument errors (a comma inside `{a,b}` is
        // alternation); this port previously let both through to matching.
        if (std.mem.startsWith(u8, value, "!")) {
            return invalidArg(allocator, "include must be a positive glob filter; negated patterns (\"!\u{2026}\") are not supported");
        }
        var brace_depth: usize = 0;
        for (value) |char| switch (char) {
            '{' => brace_depth += 1,
            '}' => brace_depth = if (brace_depth == 0) 0 else brace_depth - 1,
            ',' => if (brace_depth == 0) {
                return invalidArg(allocator, "include must be one glob, not a comma-separated list (use {a,b} alternation instead)");
            },
            else => {},
        };
    }

    const cwd = try std.fs.path.resolve(allocator, &.{self.cwd});
    const root = try resolvePath(allocator, cwd, path_arg orelse ".");
    if (!try security_mod.readPathAllowed(allocator, self.scope(), root)) {
        return outsideDenial(allocator, "search", root);
    }
    const root_kind = fileKind(root) catch |err| return fsFailureFor(allocator, "search", root, err);
    if (root_kind == null) {
        return fsFailure(allocator, "FS_NOT_FOUND", try std.fmt.allocPrint(allocator, "cannot search \"{s}\": not found", .{root}));
    }

    var include_patterns: std.ArrayListUnmanaged([]const u8) = .empty;
    if (include) |value| try expandBraces(allocator, value, &include_patterns);

    var matches: std.ArrayListUnmanaged(GrepMatch) = .empty;
    var walk = GrepWalk{
        .allocator = allocator,
        .cwd = cwd,
        .pattern = pattern,
        .include = include_patterns.items,
        .matches = &matches,
    };
    if (root_kind.? == .file) {
        try grepFile(&walk, root);
    } else {
        try grepWalk(&walk, root);
    }

    return successText(allocator, try formatGrep(self, allocator, matches.items));
}

fn grepWalk(walk: *GrepWalk, dir_abs: []const u8) !void {
    var dir = fs_compat.openDirPath(dir_abs, .{ .iterate = true }) catch return;
    defer dir.close();
    var iterator = dir.iterate();
    var children: std.ArrayListUnmanaged(Child) = .empty;
    while (try iterator.next()) |entry| {
        if (entry.kind != .file and entry.kind != .directory) continue;
        // ripgrep default: hidden entries are not searched.
        if (entry.name.len > 0 and entry.name[0] == '.') continue;
        try children.append(walk.allocator, .{
            .name = try walk.allocator.dupe(u8, entry.name),
            .is_dir = entry.kind == .directory,
        });
    }
    std.mem.sort(Child, children.items, {}, lessThanChild);
    for (children.items) |child| {
        const absolute = try childPath(walk.allocator, dir_abs, child.name);
        if (child.is_dir) {
            try grepWalk(walk, absolute);
        } else {
            try grepFile(walk, absolute);
        }
    }
}

fn grepFile(walk: *GrepWalk, absolute: []const u8) !void {
    const display = try relativeDisplay(walk.allocator, walk.cwd, absolute);
    if (walk.include.len > 0 and !try includeMatches(walk.allocator, walk.include, display)) return;

    const data = fs_compat.readFileAlloc(compat.fs.cwd(), walk.allocator, absolute, max_file_bytes) catch return;
    if (std.mem.indexOfScalar(u8, data, 0) != null) return; // binary
    if (!std.unicode.utf8ValidateSlice(data)) return; // shortcut: non-UTF-8 files are skipped, not partly rendered

    var line_start: usize = 0;
    var line_number: usize = 0;
    while (line_start < data.len) {
        const newline = std.mem.indexOfScalarPos(u8, data, line_start, '\n');
        const line_end = newline orelse data.len;
        var line = data[line_start..line_end];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        line_number += 1;
        if (std.mem.indexOf(u8, line, walk.pattern) != null) {
            try walk.matches.append(walk.allocator, .{
                .path = display,
                .line_number = line_number,
                .line = try previewLine(walk.allocator, line, grep_max_line_bytes),
            });
        }
        if (newline == null) break;
        line_start = line_end + 1;
    }
}

fn previewLine(allocator: Allocator, line: []const u8, max_bytes: usize) ![]const u8 {
    if (line.len <= max_bytes) return line;
    var end = max_bytes;
    while (end > 0 and (line[end] & 0xC0) == 0x80) end -= 1;
    return std.fmt.allocPrint(allocator, "{s} (line truncated)", .{line[0..end]});
}

/// dsh grep passes `include` to ripgrep's `--glob` (grep.ts:113), so the same
/// rule as glob applies: no '/' means basename at any depth (glob.ts:316).
fn includeMatches(allocator: Allocator, patterns: []const []const u8, display: []const u8) !bool {
    for (patterns) |pattern| {
        const target = if (std.mem.indexOfScalar(u8, pattern, '/') != null)
            try toMatchPath(allocator, display)
        else
            std.fs.path.basename(display);
        if (globMatch(pattern, target)) return true;
    }
    return false;
}

fn formatGrep(self: *Builtins, allocator: Allocator, matches: []const GrepMatch) ![]const u8 {
    if (matches.len == 0) return render.grep.no_matches;

    const kept = @min(matches.len, grep_max_matches);
    const truncated = matches.len > kept;
    const noun = if (matches.len == 1) render.grep.match_singular else render.grep.match_plural;

    var body: std.ArrayListUnmanaged(u8) = .empty;
    try appendGrepBody(allocator, &body, matches[0..kept]);

    const header = if (truncated)
        try std.fmt.allocPrint(allocator, render.grep.header_truncated, .{ kept, matches.len })
    else
        try std.fmt.allocPrint(allocator, render.grep.header_found, .{ matches.len, noun });

    if (!truncated) return std.fmt.allocPrint(allocator, "{s}\n\n{s}", .{ header, body.items });

    var complete: std.ArrayListUnmanaged(u8) = .empty;
    try appendGrepBody(allocator, &complete, matches);
    const full_header = try std.fmt.allocPrint(allocator, render.grep.header_found, .{ matches.len, noun });
    const spill_content = try std.fmt.allocPrint(allocator, "{s}\n\n{s}", .{ full_header, complete.items });
    const locator = saveSpill(self, allocator, "grep", spill_content) catch null;
    const recovery = if (locator) |path|
        try std.fmt.allocPrint(allocator, render.grep.recovery_saved, .{ path, spill_retrieval_hint })
    else
        render.grep.recovery_unsaved;

    return std.fmt.allocPrint(allocator, "{s}\n\n{s}\n\n({s})", .{ header, body.items, recovery });
}

fn appendGrepBody(allocator: Allocator, out: *std.ArrayListUnmanaged(u8), matches: []const GrepMatch) !void {
    var index: usize = 0;
    while (index < matches.len) {
        const path = matches[index].path;
        if (out.items.len > 0) try out.appendSlice(allocator, "\n\n");
        try out.appendSlice(allocator, path);
        while (index < matches.len and std.mem.eql(u8, matches[index].path, path)) : (index += 1) {
            try out.appendSlice(allocator, try std.fmt.allocPrint(allocator, "\nLine {d}: {s}", .{ matches[index].line_number, matches[index].line }));
        }
    }
}

// ---------------------------------------------------------------------------
// glob

const GlobEntry = struct {
    display: []const u8,
    mtime: i128,
};

const GlobWalk = struct {
    allocator: Allocator,
    cwd: []const u8,
    root: []const u8,
    patterns: []const []const u8,
    pattern_has_separator: bool,
    entries: *std.ArrayListUnmanaged(GlobEntry),
};

fn runGlob(self: *Builtins, allocator: Allocator, args: Value) !registry.ToolResult {
    const pattern = stringField(args, "pattern") orelse
        return invalidArg(allocator, "pattern must be a non-empty string");
    if (blank(pattern)) return invalidArg(allocator, "pattern must be a non-empty string");
    const path_arg = stringField(args, "path");
    if (path_arg) |path| {
        if (blank(path)) return invalidArg(allocator, "path must be a non-empty string when given");
    }

    const cwd = try std.fs.path.resolve(allocator, &.{self.cwd});
    const root = try resolvePath(allocator, cwd, path_arg orelse ".");
    if (!try security_mod.readPathAllowed(allocator, self.scope(), root)) {
        return outsideDenial(allocator, "search", root);
    }
    const root_kind = fileKind(root) catch |err| return fsFailureFor(allocator, "search", root, err);
    if (root_kind == null) {
        return fsFailure(allocator, "FS_NOT_FOUND", try std.fmt.allocPrint(allocator, "cannot search \"{s}\": not found", .{root}));
    }
    if (root_kind.? != .directory) {
        return fsFailure(allocator, "FS_NOT_DIRECTORY", try std.fmt.allocPrint(allocator, "cannot search \"{s}\": not a directory", .{root}));
    }

    var patterns: std.ArrayListUnmanaged([]const u8) = .empty;
    try expandBraces(allocator, pattern, &patterns);

    var entries: std.ArrayListUnmanaged(GlobEntry) = .empty;
    var walk = GlobWalk{
        .allocator = allocator,
        .cwd = cwd,
        .root = root,
        .patterns = patterns.items,
        // dsh glob.ts:316 anchors depth on '/'; '\\' is also counted so a
        // Windows-style pattern still selects the relative-path target.
        .pattern_has_separator = std.mem.indexOfAny(u8, pattern, "/\\") != null,
        .entries = &entries,
    };
    try globWalk(&walk, root);

    std.mem.sort(GlobEntry, entries.items, {}, lessThanEntry);
    return successText(allocator, try formatGlob(self, allocator, entries.items));
}

fn globWalk(walk: *GlobWalk, dir_abs: []const u8) !void {
    var dir = fs_compat.openDirPath(dir_abs, .{ .iterate = true }) catch return;
    defer dir.close();
    var iterator = dir.iterate();
    var children: std.ArrayListUnmanaged(Child) = .empty;
    while (try iterator.next()) |entry| {
        if (entry.kind != .file and entry.kind != .directory) continue;
        if (entry.kind == .directory and isVcsDir(entry.name)) continue;
        try children.append(walk.allocator, .{
            .name = try walk.allocator.dupe(u8, entry.name),
            .is_dir = entry.kind == .directory,
        });
    }
    std.mem.sort(Child, children.items, {}, lessThanChild);
    for (children.items) |child| {
        const absolute = try childPath(walk.allocator, dir_abs, child.name);
        if (child.is_dir) {
            try globWalk(walk, absolute);
            continue;
        }
        const target = if (walk.pattern_has_separator) blk: {
            const relative = compat.fs.path.relative(walk.allocator, walk.root, absolute) catch break :blk null;
            break :blk try toMatchPath(walk.allocator, relative);
        } else child.name;
        if (target == null) continue;
        if (!matchesAny(walk.patterns, target.?)) continue;

        const stat = statFile(absolute) catch continue;
        try walk.entries.append(walk.allocator, .{
            .display = try relativeDisplay(walk.allocator, walk.cwd, absolute),
            .mtime = stat.mtime,
        });
    }
}

fn statFile(path: []const u8) !compat.fs.File.Stat {
    const file = try fs_compat.openPath(path, .{});
    defer file.close();
    return file.stat();
}

fn formatGlob(self: *Builtins, allocator: Allocator, entries: []const GlobEntry) ![]const u8 {
    if (entries.len == 0) return render.glob.no_files;

    if (entries.len <= glob_max_results) return joinDisplayPaths(allocator, entries, entries.len);

    const page = try joinDisplayPaths(allocator, entries, glob_max_results);
    const complete = try joinDisplayPaths(allocator, entries, entries.len);
    const locator = saveSpill(self, allocator, "glob", complete) catch null;
    const recovery = if (locator) |path|
        try std.fmt.allocPrint(allocator, render.glob.recovery_saved, .{ path, spill_retrieval_hint })
    else
        render.glob.recovery_unsaved;
    return std.fmt.allocPrint(allocator, render.glob.page, .{ page, glob_max_results, entries.len, ".", recovery });
}

fn joinDisplayPaths(allocator: Allocator, entries: []const GlobEntry, count: usize) ![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (entries[0..count], 0..) |entry, index| {
        if (index > 0) try out.append(allocator, '\n');
        try out.appendSlice(allocator, entry.display);
    }
    return out.toOwnedSlice(allocator);
}

fn isVcsDir(name: []const u8) bool {
    for (vcs_dir_names) |vcs| {
        if (std.mem.eql(u8, name, vcs)) return true;
    }
    return false;
}

// ---------------------------------------------------------------------------
// Shared walking / globbing

const Child = struct {
    name: []const u8,
    is_dir: bool,
};

fn lessThanChild(_: void, a: Child, b: Child) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

fn lessThanEntry(_: void, a: GlobEntry, b: GlobEntry) bool {
    if (a.mtime != b.mtime) return a.mtime > b.mtime; // modification-time order, newest first
    return std.mem.lessThan(u8, a.display, b.display);
}

/// Glob and grep patterns are written with '/' on every platform (dsh and
/// ripgrep semantics); map the native display separator to '/' before matching.
/// dsh glob.ts:316: a pattern with no "/" matches the basename at any depth,
/// so only the presence of '/' in the pattern selects a relative-path target.
fn toMatchPath(allocator: Allocator, path: []const u8) ![]const u8 {
    const out = try allocator.dupe(u8, path);
    for (out) |*byte| {
        if (byte.* == std.fs.path.sep) byte.* = '/';
    }
    return out;
}

fn matchesAny(patterns: []const []const u8, path: []const u8) bool {
    for (patterns) |pattern| {
        if (globMatch(pattern, path)) return true;
    }
    return false;
}

/// Expand `{a,b}` alternation once per search, so the matcher stays allocation
/// free. Nested braces expand recursively; a missing `}` leaves the pattern as
/// written.
fn expandBraces(allocator: Allocator, pattern: []const u8, out: *std.ArrayListUnmanaged([]const u8)) !void {
    var depth: usize = 0;
    var open: ?usize = null;
    var index: usize = 0;
    while (index < pattern.len) : (index += 1) {
        switch (pattern[index]) {
            '{' => {
                if (depth == 0) open = index;
                depth += 1;
            },
            '}' => {
                if (depth == 0) continue;
                depth -= 1;
                if (depth != 0) continue;
                const start = open.?;
                const inner = pattern[start + 1 .. index];
                const prefix = pattern[0..start];
                const suffix = pattern[index + 1 ..];
                var alt_start: usize = 0;
                var nested: usize = 0;
                var cursor: usize = 0;
                while (cursor <= inner.len) : (cursor += 1) {
                    const at_comma = cursor < inner.len and inner[cursor] == ',' and nested == 0;
                    if (cursor == inner.len or at_comma) {
                        const alternative = inner[alt_start..cursor];
                        const combined = try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ prefix, alternative, suffix });
                        try expandBraces(allocator, combined, out);
                        alt_start = cursor + 1;
                    } else if (inner[cursor] == '{') {
                        nested += 1;
                    } else if (inner[cursor] == '}') {
                        if (nested > 0) nested -= 1;
                    }
                }
                return;
            },
            else => {},
        }
    }
    try out.append(allocator, try allocator.dupe(u8, pattern));
}

/// Shell-style glob: `*` stays inside one path segment, `**` crosses
/// separators, `?` is one non-separator byte, `[a-z]`/`[!a-z]` are classes.
/// shortcut: byte-oriented, exponential backtracking on adversarial patterns.
fn globMatch(pattern: []const u8, path: []const u8) bool {
    if (pattern.len == 0) return path.len == 0;

    if (std.mem.startsWith(u8, pattern, "**")) {
        var rest = pattern[2..];
        if (rest.len > 0 and rest[0] == '/') {
            rest = rest[1..];
            if (globMatch(rest, path)) return true;
            var index: usize = 0;
            while (index < path.len) : (index += 1) {
                if (path[index] == '/' and globMatch(rest, path[index + 1 ..])) return true;
            }
            return false;
        }
        var index: usize = 0;
        while (true) {
            if (globMatch(rest, path[index..])) return true;
            if (index == path.len) return false;
            index += 1;
        }
    }

    switch (pattern[0]) {
        '*' => {
            var index: usize = 0;
            while (true) {
                if (globMatch(pattern[1..], path[index..])) return true;
                if (index == path.len or path[index] == '/') return false;
                index += 1;
            }
        },
        '?' => {
            return path.len > 0 and path[0] != '/' and globMatch(pattern[1..], path[1..]);
        },
        '[' => {
            const close = std.mem.indexOfScalar(u8, pattern, ']') orelse
                return path.len > 0 and pattern[0] == path[0] and globMatch(pattern[1..], path[1..]);
            if (path.len == 0 or path[0] == '/') return false;
            const class = pattern[1..close];
            var negate = false;
            var index: usize = 0;
            if (class.len > 0 and (class[0] == '!' or class[0] == '^')) {
                negate = true;
                index = 1;
            }
            var matched = false;
            while (index < class.len) {
                if (index + 2 < class.len and class[index + 1] == '-') {
                    if (path[0] >= class[index] and path[0] <= class[index + 2]) matched = true;
                    index += 3;
                } else {
                    if (class[index] == path[0]) matched = true;
                    index += 1;
                }
            }
            if (matched == negate) return false;
            return globMatch(pattern[close + 1 ..], path[1..]);
        },
        else => {
            return path.len > 0 and pattern[0] == path[0] and globMatch(pattern[1..], path[1..]);
        },
    }
}

// ---------------------------------------------------------------------------
// Spill

fn saveSpill(self: *Builtins, allocator: Allocator, kind: []const u8, content: []const u8) ![]const u8 {
    const directory = try resolvePath(allocator, self.cwd, self.spill_dir);
    try fs_compat.makePath(directory);
    const sequence = self.spill_seq.fetchAdd(1, .monotonic);
    const name = try std.fmt.allocPrint(allocator, "{s}-results-{d}.txt", .{ kind, sequence });
    const path = try std.fs.path.join(allocator, &.{ directory, name });
    const file = try fs_compat.createPath(path, .{ .truncate = true });
    defer file.close();
    try file.writeAll(content);
    try file.sync();
    return path;
}

// ---------------------------------------------------------------------------
// Tests

const testing = std.testing;

const TestTools = struct {
    allocator: Allocator,
    base: []const u8,
    spill: []const u8,
    builtins: Builtins,

    fn init(allocator: Allocator, tmp: *std.testing.TmpDir) !TestTools {
        const base = try compat.fs.Dir.wrap(tmp.dir).realpathAlloc(allocator, ".");
        const spill = try std.fs.path.join(allocator, &.{ base, "spill dir" });
        return .{
            .allocator = allocator,
            .base = base,
            .spill = spill,
            .builtins = .{ .cwd = base, .spill_dir = spill },
        };
    }

    fn writeFile(self: *TestTools, relative: []const u8, bytes: []const u8) ![]const u8 {
        const path = try std.fs.path.join(self.allocator, &.{ self.base, relative });
        if (std.fs.path.dirname(path)) |parent| try fs_compat.makePath(parent);
        const file = try fs_compat.createPath(path, .{ .truncate = true });
        defer file.close();
        try file.writeAll(bytes);
        return path;
    }

    fn readFile(self: *TestTools, relative: []const u8) ![]const u8 {
        const path = try std.fs.path.join(self.allocator, &.{ self.base, relative });
        return fs_compat.readFileAlloc(compat.fs.cwd(), self.allocator, path, max_file_bytes);
    }

    fn readFileAbsolute(self: *TestTools, path: []const u8) ![]const u8 {
        return fs_compat.readFileAlloc(compat.fs.cwd(), self.allocator, path, max_file_bytes);
    }

    fn setMtime(self: *TestTools, relative: []const u8, nanos: i128) !void {
        const path = try std.fs.path.join(self.allocator, &.{ self.base, relative });
        // Windows needs FILE_WRITE_ATTRIBUTES for setTimestamps; GENERIC_WRITE
        // grants it, a read-only handle fails with ACCESS_DENIED.
        const file = try fs_compat.openPath(path, .{ .mode = .write_only });
        defer file.close();
        try file.updateTimes(nanos, nanos);
    }
};

fn objectWith(allocator: Allocator, pairs: []const struct { []const u8, Value }) !Value {
    var object: std.json.ObjectMap = .empty;
    for (pairs) |pair| try object.put(allocator, pair[0], pair[1]);
    return .{ .object = object };
}

fn argsFilePath(allocator: Allocator, path: []const u8) !Value {
    return objectWith(allocator, &.{.{ "file_path", .{ .string = path } }});
}

fn resultText(result: registry.ToolResult) []const u8 {
    return switch (result) {
        .success => |value| value.content[0].text,
        .failure => |value| value.content[0].text,
    };
}

fn expectSuccess(result: registry.ToolResult) ![]const u8 {
    try testing.expect(!result.isError());
    return resultText(result);
}

fn expectFailure(result: registry.ToolResult, code: []const u8) ![]const u8 {
    const failure_result = switch (result) {
        .failure => |value| value,
        .success => return error.ExpectedToolFailure,
    };
    try testing.expectEqualStrings(code, failure_result.error_info.code);
    return resultText(result);
}

fn callRead(tools: *Builtins, allocator: Allocator, args: Value) !registry.ToolResult {
    return readHandler(@ptrCast(tools), allocator, args);
}

fn callWrite(tools: *Builtins, allocator: Allocator, args: Value) !registry.ToolResult {
    return writeHandler(@ptrCast(tools), allocator, args);
}

fn callEdit(tools: *Builtins, allocator: Allocator, args: Value) !registry.ToolResult {
    return editHandler(@ptrCast(tools), allocator, args);
}

fn callGrep(tools: *Builtins, allocator: Allocator, args: Value) !registry.ToolResult {
    return grepHandler(@ptrCast(tools), allocator, args);
}

fn callGlob(tools: *Builtins, allocator: Allocator, args: Value) !registry.ToolResult {
    return globHandler(@ptrCast(tools), allocator, args);
}

test "custom argument validation renders dsh's ToolArgsError envelope" {
    // Regression: the port returned a bare Error/INVALID_ARGUMENT text for
    // read/edit/write/grep/glob value checks; dsh 0.2.3 throws ToolArgsError,
    // so the model sees `Error: invalid arguments: …` with INVALID_ARGS and a
    // reason that omits the `Error: ` prefix.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    const Case = struct {
        call: *const fn (*Builtins, Allocator, Value) anyerror!registry.ToolResult,
        args: []const struct { []const u8, Value },
        text: []const u8,
    };
    const cases = [_]Case{
        .{
            .call = callRead,
            .args = &.{.{ "file_path", .{ .string = "  " } }},
            .text = "Error: invalid arguments: file_path must be a non-empty string",
        },
        .{
            .call = callRead,
            .args = &.{ .{ "file_path", .{ .string = "note.txt" } }, .{ "offset", .{ .integer = 0 } } },
            .text = "Error: invalid arguments: offset must be a positive integer",
        },
        .{
            .call = callEdit,
            .args = &.{
                .{ "file_path", .{ .string = "note.txt" } },
                .{ "old_string", .{ .string = "" } },
                .{ "new_string", .{ .string = "x" } },
            },
            .text = "Error: invalid arguments: old_string must be a non-empty string",
        },
        .{
            .call = callWrite,
            .args = &.{ .{ "file_path", .{ .string = "" } }, .{ "content", .{ .string = "x" } } },
            .text = "Error: invalid arguments: file_path must be a non-empty string",
        },
        .{
            .call = callGrep,
            .args = &.{ .{ "pattern", .{ .string = "x" } }, .{ "path", .{ .string = "  " } } },
            .text = "Error: invalid arguments: path must be a non-empty string when given",
        },
        .{
            .call = callGlob,
            .args = &.{.{ "pattern", .{ .string = "  " } }},
            .text = "Error: invalid arguments: pattern must be a non-empty string",
        },
    };
    for (cases) |case| {
        const result = try case.call(&tools.builtins, arena, try objectWith(arena, case.args));
        const failed = switch (result) {
            .failure => |value| value,
            .success => return error.ExpectedFailure,
        };
        try testing.expectEqualStrings("ToolArgsError", failed.error_info.name);
        try testing.expectEqualStrings("INVALID_ARGS", failed.error_info.code);
        try testing.expectEqualStrings(case.text, resultText(result));
        try testing.expectEqualStrings(case.text["Error: ".len..], failed.error_info.reason.?);
    }
}

test "builtins register the five generated filesystem schemas" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    var reg = registry.Registry.init();
    defer reg.deinit(testing.allocator);
    try tools.builtins.register(&reg, testing.allocator);

    try testing.expectEqualStrings(generated.read.name, reg.get("read").?.name);
    try testing.expectEqualStrings(generated.read.description, reg.get("read").?.description);
    try testing.expectEqualStrings(generated.write.input_schema_json, reg.get("write").?.input_schema_json);
    try testing.expectEqualStrings(generated.edit.description, reg.get("edit").?.description);
    try testing.expectEqualStrings(generated.grep.name, reg.get("grep").?.name);
    try testing.expectEqualStrings(generated.glob.input_schema_json, reg.get("glob").?.input_schema_json);
    try testing.expect(reg.get("bash") == null);
}

test "read returns a numbered window with continuation and end-of-file footers" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    _ = try tools.writeFile("dir with space/file name.txt", "alpha\nbeta\ngamma\n");
    const path = try std.fs.path.join(arena, &.{ tools.base, "dir with space", "file name.txt" });

    const full = try expectSuccess(try callRead(&tools.builtins, arena, try argsFilePath(arena, "dir with space/file name.txt")));
    const expected_full = try std.fmt.allocPrint(arena, render.read.envelope, .{
        path,
        "1: alpha\n2: beta\n3: gamma\n\n(End of file - total 3 lines)",
    });
    try testing.expectEqualStrings(expected_full, full);

    const window = try expectSuccess(try callRead(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = "dir with space/file name.txt" } },
        .{ "offset", .{ .integer = 2 } },
        .{ "limit", .{ .integer = 1 } },
    })));
    const expected_window = try std.fmt.allocPrint(arena, render.read.envelope, .{
        path,
        "2: beta\n\n(Showing lines 2-2 of 3. Use offset=3 to continue.)",
    });
    try testing.expectEqualStrings(expected_window, window);

    const out_of_range = try expectFailure(try callRead(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = "dir with space/file name.txt" } },
        .{ "offset", .{ .integer = 9 } },
    })), "FS_NOT_FOUND");
    try testing.expect(std.mem.indexOf(u8, out_of_range, "offset 9 is out of range") != null);
    try testing.expect(std.mem.indexOf(u8, out_of_range, "(3 lines)") != null);
}

test "read caps long lines and the 50 KiB output budget" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    const long_line = try arena.alloc(u8, 2100);
    @memset(long_line, 'x');
    const long_text = try std.fmt.allocPrint(arena, "{s}\nshort\n", .{long_line});
    _ = try tools.writeFile("long.txt", long_text);

    const truncated_line = try expectSuccess(try callRead(&tools.builtins, arena, try argsFilePath(arena, "long.txt")));
    try testing.expect(std.mem.indexOf(u8, truncated_line, "... (line truncated to 2000 chars)") != null);
    try testing.expect(std.mem.indexOf(u8, truncated_line, "2: short") != null);
    try testing.expect(std.mem.indexOf(u8, truncated_line, "(End of file - total 2 lines)") != null);

    var big: std.ArrayListUnmanaged(u8) = .empty;
    for (0..1200) |_| try big.appendSlice(arena, "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef\n");
    _ = try tools.writeFile("big.txt", big.items);

    const capped = try expectSuccess(try callRead(&tools.builtins, arena, try argsFilePath(arena, "big.txt")));
    try testing.expect(std.mem.indexOf(u8, capped, "(Output capped. Showing lines 1-") != null);
    try testing.expect(std.mem.indexOf(u8, capped, "Use offset=") != null);
    try testing.expect(std.mem.indexOf(u8, capped, "(End of file") == null);

    // Regression: the rc.1 port rendered custom argument failures as a bare
    // `Error`/INVALID_ARGUMENT text; dsh 0.2.3 throws ToolArgsError, so the
    // model sees `Error: invalid arguments: …` with INVALID_ARGS.
    const invalid_limit = try expectFailure(try callRead(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = "big.txt" } },
        .{ "limit", .{ .integer = 2001 } },
    })), "INVALID_ARGS");
    try testing.expectEqualStrings("Error: invalid arguments: limit must be less than or equal to 2000", invalid_limit);
}

test "read strips the CR of a CRLF terminator from every line" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    _ = try tools.writeFile("win.txt", "one\r\ntwo\r\n");
    const text = try expectSuccess(try callRead(&tools.builtins, arena, try argsFilePath(arena, "win.txt")));
    try testing.expect(std.mem.indexOf(u8, text, "1: one\n2: two") != null);
    try testing.expect(std.mem.indexOfScalar(u8, text, '\r') == null);
    try testing.expect(std.mem.indexOf(u8, text, "(End of file - total 2 lines)") != null);
}

test "write creates parents, reports Created/Updated, and rejects escapes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    const relative = "nested dir with space/deeper/file name.txt";
    const created = try expectSuccess(try callWrite(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = relative } },
        .{ "content", .{ .string = "first" } },
    })));
    const created_path = try std.fs.path.join(arena, &.{ tools.base, "nested dir with space", "deeper", "file name.txt" });
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, render.write.output_envelope, .{ created_path, render.write.created_verb }), created);
    try testing.expectEqualStrings("first", try tools.readFile(relative));

    const updated = try expectSuccess(try callWrite(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = relative } },
        .{ "content", .{ .string = "second" } },
    })));
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, render.write.output_envelope, .{ created_path, render.write.updated_verb }), updated);
    try testing.expectEqualStrings("second", try tools.readFile(relative));

    const escaped = try expectFailure(try callWrite(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = "../escape.txt" } },
        .{ "content", .{ .string = "nope" } },
    })), "FS_SANDBOX_DENIED");
    try testing.expect(std.mem.indexOf(u8, escaped, "outside the session working directory") != null);
}

test "write refuses a dangling symlink instead of following it outside" {
    // Regression: the workspace check resolved a dangling final symlink through
    // its parent and allowed it; create(truncate) then followed the link and
    // created the target outside the workspace.
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var outside_tmp = std.testing.tmpDir(.{});
    defer outside_tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);
    const outside_base = try compat.fs.Dir.wrap(outside_tmp.dir).realpathAlloc(arena, ".");
    const outside_target = try std.fs.path.join(arena, &.{ outside_base, "created.txt" });
    try compat.fs.Dir.wrap(tmp.dir).symLink(outside_target, "dangling.txt", .{});

    const denied = try expectFailure(try callWrite(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = "dangling.txt" } },
        .{ "content", .{ .string = "escaped" } },
    })), "FS_SANDBOX_DENIED");
    try testing.expect(std.mem.indexOf(u8, denied, "outside the session working directory") != null);
    try testing.expectError(error.FileNotFound, fs_compat.accessPath(outside_target, .{}));
}

test "every builtin refuses paths outside the workspace and allowed_paths" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var outside_tmp = std.testing.tmpDir(.{});
    defer outside_tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    const outside_base = try compat.fs.Dir.wrap(outside_tmp.dir).realpathAlloc(arena, ".");
    const outside_file = try std.fs.path.join(arena, &.{ outside_base, "secret.txt" });
    const outside_new = try std.fs.path.join(arena, &.{ outside_base, "created.txt" });
    {
        const file = try fs_compat.createPath(outside_file, .{ .truncate = true });
        defer file.close();
        try file.writeAll("needle\n");
    }
    _ = try tools.writeFile("inside.txt", "needle\n");

    // Regression: read/grep/glob used to walk any path the model named, and
    // write/edit only rejected lexical escapes.
    const read_text = try expectFailure(try callRead(&tools.builtins, arena, try argsFilePath(arena, outside_file)), "FS_SANDBOX_DENIED");
    try testing.expect(std.mem.indexOf(u8, read_text, "outside the session working directory") != null);
    _ = try expectFailure(try callWrite(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = outside_new } },
        .{ "content", .{ .string = "nope" } },
    })), "FS_SANDBOX_DENIED");
    try testing.expectError(error.FileNotFound, fs_compat.openPath(outside_new, .{}));
    _ = try expectFailure(try callEdit(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = outside_file } },
        .{ "old_string", .{ .string = "needle" } },
        .{ "new_string", .{ .string = "changed" } },
    })), "FS_SANDBOX_DENIED");
    _ = try expectFailure(try callGrep(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "needle" } },
        .{ "path", .{ .string = outside_base } },
    })), "FS_SANDBOX_DENIED");
    _ = try expectFailure(try callGlob(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "*.txt" } },
        .{ "path", .{ .string = outside_base } },
    })), "FS_SANDBOX_DENIED");
    // The workspace itself stays readable/searchable.
    _ = try expectSuccess(try callRead(&tools.builtins, arena, try argsFilePath(arena, "inside.txt")));
    _ = try expectSuccess(try callGrep(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "needle" } },
    })));

    // allowed_paths widens exactly that root.
    tools.builtins.allowed_paths = &.{outside_base};
    _ = try expectSuccess(try callRead(&tools.builtins, arena, try argsFilePath(arena, outside_file)));
    _ = try expectSuccess(try callGrep(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "needle" } },
        .{ "path", .{ .string = outside_base } },
    })));

    // dsh_sandbox = read-only refuses mutations but keeps reads.
    tools.builtins.sandbox = .read_only;
    const read_only_text = try expectFailure(try callWrite(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = "new.txt" } },
        .{ "content", .{ .string = "nope" } },
    })), "FS_SANDBOX_DENIED");
    try testing.expect(std.mem.indexOf(u8, read_only_text, "read-only") != null);
    _ = try expectFailure(try callEdit(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = "inside.txt" } },
        .{ "old_string", .{ .string = "needle" } },
        .{ "new_string", .{ .string = "changed" } },
    })), "FS_SANDBOX_DENIED");
    _ = try expectSuccess(try callRead(&tools.builtins, arena, try argsFilePath(arena, "inside.txt")));
}

test "edit replaces one exact match, reports ambiguity, and rejects bad arguments" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    const path = try tools.writeFile("edit me.txt", "hello world\nhello again\n");
    _ = path;

    const single = try expectSuccess(try callEdit(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = "edit me.txt" } },
        .{ "old_string", .{ .string = "hello world" } },
        .{ "new_string", .{ .string = "hi world" } },
    })));
    try testing.expect(std.mem.endsWith(u8, single, "has been updated successfully."));
    try testing.expectEqualStrings("hi world\nhello again\n", try tools.readFile("edit me.txt"));

    _ = try tools.writeFile("edit me.txt", "hello world\nhello again\n");
    const ambiguous = try expectFailure(try callEdit(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = "edit me.txt" } },
        .{ "old_string", .{ .string = "hello" } },
        .{ "new_string", .{ .string = "bye" } },
    })), "FS_AMBIGUOUS_EDIT");
    try testing.expect(std.mem.indexOf(u8, ambiguous, "old_string matched 2 times") != null);
    try testing.expectEqualStrings("hello world\nhello again\n", try tools.readFile("edit me.txt"));

    const missing = try expectFailure(try callEdit(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = "edit me.txt" } },
        .{ "old_string", .{ .string = "absent text" } },
        .{ "new_string", .{ .string = "x" } },
    })), "FS_EDIT_NOT_FOUND");
    try testing.expect(std.mem.indexOf(u8, missing, "old_string was not found in") != null);

    // Regression: dsh 0.2.3 wraps edit's custom validation in ToolArgsError;
    // the port emitted a bare Error/INVALID_ARGUMENT content without the
    // `invalid arguments: ` prefix.
    const empty_old = try expectFailure(try callEdit(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = "edit me.txt" } },
        .{ "old_string", .{ .string = "" } },
        .{ "new_string", .{ .string = "x" } },
    })), "INVALID_ARGS");
    try testing.expectEqualStrings("Error: invalid arguments: old_string must be a non-empty string", empty_old);

    const equal = try expectFailure(try callEdit(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = "edit me.txt" } },
        .{ "old_string", .{ .string = "same" } },
        .{ "new_string", .{ .string = "same" } },
    })), "INVALID_ARGS");
    try testing.expectEqualStrings("Error: invalid arguments: old_string and new_string must differ", equal);

    const escaped = try expectFailure(try callEdit(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = "../outside.txt" } },
        .{ "old_string", .{ .string = "a" } },
        .{ "new_string", .{ .string = "b" } },
    })), "FS_SANDBOX_DENIED");
    try testing.expect(std.mem.indexOf(u8, escaped, "outside the session working directory") != null);
}

test "edit replace_all rewrites every occurrence and preserves CRLF" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    _ = try tools.writeFile("win.txt", "one\r\none\r\n");
    const all = try expectSuccess(try callEdit(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = "win.txt" } },
        .{ "old_string", .{ .string = "one" } },
        .{ "new_string", .{ .string = "two" } },
        .{ "replace_all", .{ .bool = true } },
    })));
    try testing.expect(std.mem.endsWith(u8, all, "All occurrences were successfully replaced."));
    try testing.expectEqualStrings("two\r\ntwo\r\n", try tools.readFile("win.txt"));
}

test "edit picks the majority line ending on mixed-EOL files like dsh" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    // dsh readForEdit detects the majority style (fs-local/src/fsio.ts:687-691):
    // one CRLF against three lone LF bytes keeps the file LF, and a CRLF
    // old_string still matches across the normalization.
    _ = try tools.writeFile("mixed.txt", "alpha\r\nbeta\nmiddle\ngamma\nbeta");
    _ = try expectSuccess(try callEdit(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = "mixed.txt" } },
        .{ "old_string", .{ .string = "alpha\r\nbeta" } },
        .{ "new_string", .{ .string = "replaced" } },
    })));
    try testing.expectEqualStrings("replaced\nmiddle\ngamma\nbeta", try tools.readFile("mixed.txt"));

    // A CRLF majority keeps CRLF for every line, including the edited one.
    _ = try tools.writeFile("mostly-crlf.txt", "one\r\ntwo\r\nthree\n");
    _ = try expectSuccess(try callEdit(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = "mostly-crlf.txt" } },
        .{ "old_string", .{ .string = "three" } },
        .{ "new_string", .{ .string = "four" } },
    })));
    try testing.expectEqualStrings("one\r\ntwo\r\nfour\r\n", try tools.readFile("mostly-crlf.txt"));
}

test "grep groups matches by file, honors include, and reports no matches" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    _ = try tools.writeFile("a dir/one.txt", "needle here\nother\nneedle again\n");
    _ = try tools.writeFile("two.log", "needle\n");
    _ = try tools.writeFile("binary.bin", "needle\x00payload");

    const found = try expectSuccess(try callGrep(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "needle" } },
    })));
    const one_path = try std.fs.path.join(arena, &.{ "a dir", "one.txt" });
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "Found 3 matches\n\n{s}\nLine 1: needle here\nLine 3: needle again\n\ntwo.log\nLine 1: needle", .{one_path}),
        found,
    );

    const filtered = try expectSuccess(try callGrep(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "needle" } },
        .{ "include", .{ .string = "*.log" } },
    })));
    try testing.expectEqualStrings("Found 1 match\n\ntwo.log\nLine 1: needle", filtered);

    const none = try expectSuccess(try callGrep(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "missing-token" } },
    })));
    try testing.expectEqualStrings(render.grep.no_matches, none);
}

// Upstream: dsh-v0.2.2-rc.1 tool-fs-search/src/grep.ts parseGrepArgs — an exact
// empty `include` is treated as omitted; whitespace-only stays invalid.
test "grep treats an exact empty include as omitted and still rejects blank" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    _ = try tools.writeFile("one.zig", "needle zig\n");
    _ = try tools.writeFile("two.log", "needle log\n");

    // Regression: a blank include used to fail even when it was exactly empty,
    // so `include: ""` (the model's way of saying "no filter") errored out.
    const unfiltered = try expectSuccess(try callGrep(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "needle" } },
        .{ "include", .{ .string = "" } },
    })));
    const one_path = try std.fs.path.join(arena, &.{"one.zig"});
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "Found 2 matches\n\n{s}\nLine 1: needle zig\n\ntwo.log\nLine 1: needle log", .{one_path}),
        unfiltered,
    );

    const blank_include = try expectFailure(try callGrep(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "needle" } },
        .{ "include", .{ .string = "   " } },
    })), "INVALID_ARGS");
    try testing.expectEqualStrings("Error: invalid arguments: include must be a non-empty glob when given", blank_include);

    const filtered = try expectSuccess(try callGrep(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "needle" } },
        .{ "include", .{ .string = "*.zig" } },
    })));
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "Found 1 match\n\n{s}\nLine 1: needle zig", .{one_path}), filtered);
}

test "grep rejects a negated or comma-separated include like dsh" {
    // Regression: dsh `validateInclude` throws ToolArgsError for `!` negation
    // and for a top-level comma list; the port let both reach matching, so a
    // negated include silently selected nothing and a list matched nothing.
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    _ = try tools.writeFile("one.zig", "needle zig\n");

    const negated = try expectFailure(try callGrep(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "needle" } },
        .{ "include", .{ .string = "!*.log" } },
    })), "INVALID_ARGS");
    try testing.expectEqualStrings(
        "Error: invalid arguments: include must be a positive glob filter; negated patterns (\"!\u{2026}\") are not supported",
        negated,
    );

    const listed = try expectFailure(try callGrep(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "needle" } },
        .{ "include", .{ .string = "*.zig,*.log" } },
    })), "INVALID_ARGS");
    try testing.expectEqualStrings(
        "Error: invalid arguments: include must be one glob, not a comma-separated list (use {a,b} alternation instead)",
        listed,
    );

    // A comma inside a brace group is alternation, not a list.
    const alternation = try callGrep(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "needle" } },
        .{ "include", .{ .string = "*.{zig,log}" } },
    }));
    try testing.expect(!alternation.isError());
}

test "grep strips the CR of a CRLF terminator from matched lines" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    _ = try tools.writeFile("win.txt", "first\r\nneedle here\r\n");
    const found = try expectSuccess(try callGrep(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "needle" } },
    })));
    try testing.expectEqualStrings("Found 1 match\n\nwin.txt\nLine 2: needle here", found);
    try testing.expect(std.mem.indexOfScalar(u8, found, '\r') == null);
}

test "grep caps at 250 matches, previews 2000-byte lines, and spills the complete result" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    var many: std.ArrayListUnmanaged(u8) = .empty;
    for (0..300) |index| try many.appendSlice(arena, try std.fmt.allocPrint(arena, "hit line {d}\n", .{index}));
    _ = try tools.writeFile("many.txt", many.items);

    const capped = try expectSuccess(try callGrep(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "hit" } },
    })));
    try testing.expect(std.mem.indexOf(u8, capped, "Found 250 of 300 matches") != null);
    try testing.expect(std.mem.indexOf(u8, capped, "Full grep result stored at: ") != null);
    try testing.expect(std.mem.indexOf(u8, capped, spill_retrieval_hint) != null);
    try testing.expect(std.mem.endsWith(u8, capped, ")"));

    const spill_path = try std.fs.path.join(arena, &.{ tools.spill, "grep-results-0.txt" });
    const spilled = try tools.readFileAbsolute(spill_path);
    try testing.expect(std.mem.indexOf(u8, spilled, "Found 300 matches") != null);
    try testing.expectEqual(@as(usize, 300), std.mem.count(u8, spilled, "Line "));

    const long_line = try arena.alloc(u8, 2500);
    @memset(long_line, 'q');
    const long_content = try std.fmt.allocPrint(arena, "hit{s}\n", .{long_line});
    _ = try tools.writeFile("longline.txt", long_content);
    const previewed = try expectSuccess(try callGrep(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "hit" } },
        .{ "include", .{ .string = "longline.txt" } },
    })));
    try testing.expect(std.mem.indexOf(u8, previewed, "hitqqq") != null);
    try testing.expect(std.mem.indexOf(u8, previewed, " (line truncated)") != null);
    try testing.expect(std.mem.indexOf(u8, previewed, long_line) == null);
}

test "glob matches basenames at any depth and sorts newest first" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    _ = try tools.writeFile("src/old.zig", "old");
    _ = try tools.writeFile("src/deep/new.zig", "new");
    _ = try tools.writeFile("docs/readme.md", "doc");
    try tools.setMtime("src/old.zig", 1_000);
    try tools.setMtime("src/deep/new.zig", 3_000);
    _ = try tools.writeFile("middle.zig", "mid");
    try tools.setMtime("middle.zig", 2_000);

    const found = try expectSuccess(try callGlob(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "*.zig" } },
    })));
    const new_path = try std.fs.path.join(arena, &.{ "src", "deep", "new.zig" });
    const old_path = try std.fs.path.join(arena, &.{ "src", "old.zig" });
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "{s}\nmiddle.zig\n{s}", .{ new_path, old_path }),
        found,
    );

    const anchored = try expectSuccess(try callGlob(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "src/*.zig" } },
    })));
    try testing.expectEqualStrings(old_path, anchored);

    const none = try expectSuccess(try callGlob(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "*.rs" } },
    })));
    try testing.expectEqualStrings(render.glob.no_files, none);
}

test "glob caps at 100 paths and spills the complete sorted list" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    for (0..120) |index| {
        const name = try std.fmt.allocPrint(arena, "many dir/f{d:0>3}.txt", .{index});
        _ = try tools.writeFile(name, "x");
    }

    const capped = try expectSuccess(try callGlob(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "*.txt" } },
    })));
    try testing.expect(std.mem.indexOf(u8, capped, "(Showing 100 of 120 paths. Full sorted result stored at: ") != null);
    try testing.expect(std.mem.indexOf(u8, capped, spill_retrieval_hint) != null);

    const spill_path = try std.fs.path.join(arena, &.{ tools.spill, "glob-results-0.txt" });
    const spilled = try tools.readFileAbsolute(spill_path);
    try testing.expectEqual(@as(usize, 120), std.mem.count(u8, spilled, ".txt"));
}

test "a 64 KiB write and read round-trips without leaking" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    var content: std.ArrayListUnmanaged(u8) = .empty;
    for (0..2048) |index| {
        try content.appendSlice(arena, try std.fmt.allocPrint(arena, "line {d:0>4} of the big file payload\n", .{index}));
    }
    try testing.expect(content.items.len >= 64 * 1024);

    _ = try expectSuccess(try callWrite(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = "big file.txt" } },
        .{ "content", .{ .string = content.items } },
    })));
    try testing.expectEqual(content.items.len, (try tools.readFile("big file.txt")).len);

    const first = try expectSuccess(try callRead(&tools.builtins, arena, try argsFilePath(arena, "big file.txt")));
    try testing.expect(std.mem.indexOf(u8, first, "1: line 0000") != null);
    try testing.expect(std.mem.indexOf(u8, first, "(Output capped. Showing lines 1-") != null);
}

test "a path argument anchors grep and glob to a subtree" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    _ = try tools.writeFile("sub/inside.txt", "needle\n");
    _ = try tools.writeFile("outside.txt", "needle\n");

    const grep = try expectSuccess(try callGrep(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "needle" } },
        .{ "path", .{ .string = "sub" } },
    })));
    const inside_path = try std.fs.path.join(arena, &.{ "sub", "inside.txt" });
    try testing.expectEqualStrings(
        try std.fmt.allocPrint(arena, "Found 1 match\n\n{s}\nLine 1: needle", .{inside_path}),
        grep,
    );

    const glob = try expectSuccess(try callGlob(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "*.txt" } },
        .{ "path", .{ .string = "sub" } },
    })));
    try testing.expectEqualStrings(inside_path, glob);
}

// Upstream: dsh-v0.2.2-rc.1 packages/fs/fs-local/src/fsio.ts expandHomePrefix.
test "expandHomePrefix expands only a leading tilde" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const home = "/home/example";

    const Case = struct { input: []const u8, expected: []const u8 };
    const cases = [_]Case{
        .{ .input = "~", .expected = home },
        .{ .input = "~/", .expected = home ++ "/" },
        .{ .input = "~/a", .expected = home ++ "/a" },
        .{ .input = "~/a/b.txt", .expected = home ++ "/a/b.txt" },
        .{ .input = "a/~/b", .expected = "a/~/b" },
        .{ .input = "~/a/~/b", .expected = home ++ "/a/~/b" },
        .{ .input = "~user", .expected = "~user" },
        .{ .input = "~user/a", .expected = "~user/a" },
        .{ .input = "", .expected = "" },
        .{ .input = "/abs/path", .expected = "/abs/path" },
        .{ .input = "rel/path", .expected = "rel/path" },
    };
    for (cases) |case| {
        try testing.expectEqualStrings(case.expected, try expandHomePrefix(arena, case.input, home));
    }

    // A backslash prefix is Windows-only; POSIX keeps it literal.
    if (comptime builtin.os.tag == .windows) {
        try testing.expectEqualStrings(home ++ "\\a", try expandHomePrefix(arena, "~\\a", home));
        try testing.expectEqualStrings(home, try expandHomePrefix(arena, "~", home));
    } else {
        try testing.expectEqualStrings("~\\a", try expandHomePrefix(arena, "~\\a", home));
    }

    // An empty home leaves every input literal instead of making it root-relative.
    try testing.expectEqualStrings("~/a", try expandHomePrefix(arena, "~/a", ""));
}

fn testHomeEnvName() []const u8 {
    return if (comptime builtin.os.tag == .windows) "USERPROFILE" else "HOME";
}

test "file tools expand a leading tilde against the runtime home" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    // A fabricated home inside the workspace, so the expansion is observable and
    // the read stays inside the boundary.
    const home = try std.fs.path.join(arena, &.{ tools.base, "fake home" });
    try fs_compat.makePath(home);
    const note = try std.fs.path.join(arena, &.{ home, "note.txt" });
    {
        const file = try fs_compat.createPath(note, .{ .truncate = true });
        defer file.close();
        try file.writeAll("home note\n");
    }

    const env_name = testHomeEnvName();
    var guard = try platform.TestEnvGuard.captureAndClear(testing.allocator, &.{env_name});
    defer guard.deinit();
    try platform.setProcessEnv(testing.allocator, env_name, home);

    const cwd = try std.fs.path.resolve(arena, &.{tools.builtins.cwd});
    try testing.expectEqualStrings(home, try resolvePath(arena, cwd, "~"));
    try testing.expectEqualStrings(note, try resolvePath(arena, cwd, "~/note.txt"));
    // Mid-path `~` and `~user` stay cwd-relative literals.
    try testing.expectEqualStrings(
        try std.fs.path.join(arena, &.{ cwd, "a", "~", "b" }),
        try resolvePath(arena, cwd, "a/~/b"),
    );
    try testing.expectEqualStrings(
        try std.fs.path.join(arena, &.{ cwd, "~user", "x" }),
        try resolvePath(arena, cwd, "~user/x"),
    );

    const read = try expectSuccess(try callRead(&tools.builtins, arena, try argsFilePath(arena, "~/note.txt")));
    try testing.expect(std.mem.indexOf(u8, read, "home note") != null);
}

test "an expanded home path that escapes the workspace is denied" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var outside_tmp = std.testing.tmpDir(.{});
    defer outside_tmp.cleanup();
    var tools = try TestTools.init(arena, &tmp);

    const outside_home = try compat.fs.Dir.wrap(outside_tmp.dir).realpathAlloc(arena, ".");
    const secret = try std.fs.path.join(arena, &.{ outside_home, "secret.txt" });
    {
        const file = try fs_compat.createPath(secret, .{ .truncate = true });
        defer file.close();
        try file.writeAll("outside secret\n");
    }

    const env_name = testHomeEnvName();
    var guard = try platform.TestEnvGuard.captureAndClear(testing.allocator, &.{env_name});
    defer guard.deinit();
    try platform.setProcessEnv(testing.allocator, env_name, outside_home);

    // Regression: the security gate used to receive the unexpanded "~/secret.txt",
    // which resolved inside the cwd, so the denial named the wrong path.
    const denied = try expectFailure(try callRead(&tools.builtins, arena, try argsFilePath(arena, "~/secret.txt")), "FS_SANDBOX_DENIED");
    try testing.expect(std.mem.indexOf(u8, denied, secret) != null);
    _ = try expectFailure(try callWrite(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = "~/new.txt" } },
        .{ "content", .{ .string = "nope" } },
    })), "FS_SANDBOX_DENIED");
    _ = try expectFailure(try callEdit(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "file_path", .{ .string = "~/secret.txt" } },
        .{ "old_string", .{ .string = "outside" } },
        .{ "new_string", .{ .string = "changed" } },
    })), "FS_SANDBOX_DENIED");
    _ = try expectFailure(try callGrep(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "secret" } },
        .{ "path", .{ .string = "~" } },
    })), "FS_SANDBOX_DENIED");
    _ = try expectFailure(try callGlob(&tools.builtins, arena, try objectWith(arena, &.{
        .{ "pattern", .{ .string = "*.txt" } },
        .{ "path", .{ .string = "~" } },
    })), "FS_SANDBOX_DENIED");
    try testing.expectError(error.FileNotFound, fs_compat.openPath(try std.fs.path.join(arena, &.{ outside_home, "new.txt" }), .{}));

    // allowed_paths still widens exactly the expanded home.
    tools.builtins.allowed_paths = &.{outside_home};
    _ = try expectSuccess(try callRead(&tools.builtins, arena, try argsFilePath(arena, "~/secret.txt")));
}
