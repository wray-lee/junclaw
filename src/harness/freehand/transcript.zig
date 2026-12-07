const std = @import("std");
const compat = @import("compat");
const path_security = @import("../../tools/path_security.zig");
const fs_compat = @import("../../fs_compat.zig");
const providers = @import("../../providers/root.zig");
const redaction = @import("../../redaction.zig");
const file_common = @import("../../tools/file_common.zig");
const session_store = @import("../dsh_native/session_store.zig");

pub const MAX_TRANSCRIPT_BYTES: usize = 4 * 1024 * 1024;
const MAX_IMAGE_BYTES: usize = 5 * 1024 * 1024;
const image_prefix = "data:image/";

pub const Role = enum { user, assistant, tool };

/// Owns one session's editable transcript. Paths are derived only from the
/// host's data root and session key; the model never supplies them.
pub const Store = struct {
    allocator: std.mem.Allocator,
    redactor: ?*redaction.Redactor,
    session_dir: []const u8,
    transcript_path: []const u8,
    last_good_path: []const u8,
    item_arena: std.heap.ArenaAllocator,
    items: std.ArrayListUnmanaged(std.json.Value) = .empty,
    saved_sha: ?[32]u8 = null,
    saved_len: usize = 0,
    edited_pending: bool = false,

    pub fn init(allocator: std.mem.Allocator, data_root: []const u8, session_key: []const u8, redactor: ?*redaction.Redactor) !Store {
        const segment = try session_store.encodeSegmentAlloc(allocator, if (session_key.len == 0) "default" else session_key);
        defer allocator.free(segment);
        try fs_compat.makePath(data_root);
        const raw_dir = try std.fs.path.join(allocator, &.{ data_root, segment });
        defer allocator.free(raw_dir);
        try fs_compat.makePath(raw_dir);
        const canonical_root = try fs_compat.realpathAllocPath(allocator, data_root);
        defer allocator.free(canonical_root);
        const session_dir = try fs_compat.realpathAllocPath(allocator, raw_dir);
        errdefer allocator.free(session_dir);
        if (!std.mem.eql(u8, session_dir, canonical_root) and !path_security.pathStartsWith(session_dir, canonical_root))
            return error.SessionDirectoryEscaped;
        const transcript_path = try std.fs.path.join(allocator, &.{ session_dir, "transcript.json" });
        errdefer allocator.free(transcript_path);
        const last_good_path = try std.fs.path.join(allocator, &.{ session_dir, "transcript.last_good.json" });
        errdefer allocator.free(last_good_path);
        return .{
            .allocator = allocator,
            .redactor = redactor,
            .session_dir = session_dir,
            .transcript_path = transcript_path,
            .last_good_path = last_good_path,
            .item_arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *Store) void {
        self.items.deinit(self.allocator);
        self.item_arena.deinit();
        self.allocator.free(self.last_good_path);
        self.allocator.free(self.transcript_path);
        self.allocator.free(self.session_dir);
    }

    pub fn exists(self: *const Store) !bool {
        fs_compat.accessPath(self.transcript_path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }

    /// Load an existing transcript at startup without marking it as an edit.
    pub fn loadExisting(self: *Store) !bool {
        const raw = readChecked(self, self.transcript_path) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        defer self.allocator.free(raw);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        switch (try self.validatedItems(raw, arena.allocator())) {
            .invalid => return error.InvalidTranscript,
            .valid => {},
        }
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        try self.adoptRaw(raw, false);
        self.saved_sha = digest;
        self.saved_len = self.items.items.len;
        return true;
    }

    /// Returns a model-facing note when the file changed. Invalid edits are
    /// remembered by SHA so the same bad bytes are not rejected on every call.
    pub fn loadIfEdited(self: *Store, note_allocator: std.mem.Allocator) !?[]u8 {
        const raw = readChecked(self, self.transcript_path) catch |err| switch (err) {
            error.FileNotFound => return null,
            // An oversized edit is a rejected edit, not a fatal turn error.
            error.TranscriptTooLarge => return try std.fmt.allocPrint(
                note_allocator,
                "[harness] transcript.json was edited but was rejected (it exceeds {d} bytes); the previous transcript is used.",
                .{MAX_TRANSCRIPT_BYTES},
            ),
            else => return err,
        };
        defer self.allocator.free(raw);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        if (self.saved_sha) |saved| if (std.mem.eql(u8, &saved, &digest)) return null;
        var scratch = std.heap.ArenaAllocator.init(self.allocator);
        defer scratch.deinit();
        const validated = try self.validatedItems(raw, scratch.allocator());
        switch (validated) {
            .invalid => |reason| {
                self.saved_sha = digest;
                return try std.fmt.allocPrint(note_allocator, "[harness] transcript.json was edited but was rejected ({s}); the previous transcript is used.", .{reason});
            },
            .valid => {},
        }
        const edited = validated.valid;
        const before = self.saved_len;
        const tail = if (before <= self.items.items.len) self.items.items[before..] else self.items.items;
        var combined: std.json.Array = .init(scratch.allocator());
        defer combined.deinit();
        try combined.appendSlice(edited);
        try combined.appendSlice(tail);
        if (validateItems(combined.items, scratch.allocator())) |reason| {
            self.saved_sha = digest;
            return try std.fmt.allocPrint(note_allocator, "[harness] transcript.json was edited but was rejected ({s}); the previous transcript is used.", .{reason});
        }
        var merged_root: std.json.ObjectMap = .empty;
        try merged_root.put(scratch.allocator(), "items", .{ .array = combined });
        const merged = try std.json.Stringify.valueAlloc(scratch.allocator(), std.json.Value{ .object = merged_root }, .{});
        try self.adoptRaw(merged, true);
        self.saved_sha = digest;
        self.saved_len = edited.len;
        const kept = if (tail.len == 0) "" else "; the current-turn tail was preserved";
        return try std.fmt.allocPrint(note_allocator, "[harness] loaded your edited transcript.json ({d} -> {d} items{s}).", .{ before, edited.len, kept });
    }

    pub fn save(self: *Store, good: bool) !void {
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        var redacted: std.json.Array = .init(allocator);
        for (self.items.items) |item| try redacted.append(try redactValue(allocator, item, self.redactor));
        var root: std.json.ObjectMap = .empty;
        try root.put(allocator, "items", .{ .array = redacted });
        const raw = try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = root }, .{ .whitespace = .indent_2 });
        if (raw.len > MAX_TRANSCRIPT_BYTES) return error.TranscriptTooLarge;
        try checkWritablePath(self, self.transcript_path);
        try fs_compat.writeFileAtomicSecure(self.transcript_path, raw);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(raw, &digest, .{});
        self.saved_sha = digest;
        self.saved_len = self.items.items.len;
        if (good and !self.edited_pending) {
            try checkWritablePath(self, self.last_good_path);
            try fs_compat.writeFileAtomicSecure(self.last_good_path, raw);
        }
    }

    pub fn revertToLastGood(self: *Store) !void {
        const raw = try readChecked(self, self.last_good_path);
        defer self.allocator.free(raw);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        switch (try self.validatedItems(raw, arena.allocator())) {
            .invalid => return error.InvalidLastGood,
            .valid => {},
        }
        try self.adoptRaw(raw, false);
        self.edited_pending = false;
        // Write the restored items directly rather than through save(true), which
        // would copy the rejected edited bytes into last_good, overwriting this file.
        var restore_arena = std.heap.ArenaAllocator.init(self.allocator);
        defer restore_arena.deinit();
        const allocator = restore_arena.allocator();
        var redacted: std.json.Array = .init(allocator);
        for (self.items.items) |item| try redacted.append(try redactValue(allocator, item, self.redactor));
        var root: std.json.ObjectMap = .empty;
        try root.put(allocator, "items", .{ .array = redacted });
        const written = try std.json.Stringify.valueAlloc(allocator, std.json.Value{ .object = root }, .{ .whitespace = .indent_2 });
        if (written.len > MAX_TRANSCRIPT_BYTES) return error.TranscriptTooLarge;
        try checkWritablePath(self, self.transcript_path);
        try fs_compat.writeFileAtomicSecure(self.transcript_path, written);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(written, &digest, .{});
        self.saved_sha = digest;
        self.saved_len = self.items.items.len;
    }

    /// The API accepted the edited prefix; subsequent saves may update last_good.
    pub fn markAccepted(self: *Store) void {
        self.edited_pending = false;
    }

    pub fn reset(self: *Store) void {
        self.items.clearRetainingCapacity();
        _ = self.item_arena.reset(.free_all);
        self.saved_sha = null;
        self.saved_len = 0;
        self.edited_pending = false;
        fs_compat.deletePath(self.transcript_path) catch {};
        fs_compat.deletePath(self.last_good_path) catch {};
    }

    pub fn appendText(self: *Store, role: Role, text: []const u8) !void {
        const allocator = self.item_arena.allocator();
        const cleaned = try self.redactText(allocator, text);
        var object: std.json.ObjectMap = .empty;
        try object.put(allocator, "role", .{ .string = @tagName(role) });
        try object.put(allocator, "content", .{ .string = cleaned });
        try self.items.append(self.allocator, .{ .object = object });
    }

    pub fn appendNote(self: *Store, text: []const u8) !void {
        try self.appendText(.user, text);
    }

    pub fn appendAssistant(self: *Store, text: []const u8, calls: []const providers.ToolCall) !void {
        const allocator = self.item_arena.allocator();
        const cleaned = try self.redactText(allocator, text);
        var object: std.json.ObjectMap = .empty;
        try object.put(allocator, "role", .{ .string = "assistant" });
        try object.put(allocator, "content", .{ .string = cleaned });
        if (calls.len > 0) {
            var array: std.json.Array = .init(allocator);
            for (calls) |call| {
                var tool: std.json.ObjectMap = .empty;
                try tool.put(allocator, "id", .{ .string = try self.redactText(allocator, call.id) });
                try tool.put(allocator, "name", .{ .string = try self.redactText(allocator, call.name) });
                try tool.put(allocator, "arguments", .{ .string = try self.redactText(allocator, call.arguments) });
                try array.append(.{ .object = tool });
            }
            try object.put(allocator, "tool_calls", .{ .array = array });
        }
        try self.items.append(self.allocator, .{ .object = object });
    }

    pub fn appendToolResult(self: *Store, call_id: []const u8, text: []const u8) !void {
        const allocator = self.item_arena.allocator();
        var object: std.json.ObjectMap = .empty;
        try object.put(allocator, "role", .{ .string = "tool" });
        try object.put(allocator, "tool_call_id", .{ .string = try self.redactText(allocator, call_id) });
        try object.put(allocator, "content", .{ .string = try self.redactText(allocator, text) });
        try self.items.append(self.allocator, .{ .object = object });
    }

    pub fn appendParts(self: *Store, role: Role, parts: []const std.json.Value) !void {
        const allocator = self.item_arena.allocator();
        var copied: std.json.Array = .init(allocator);
        for (parts) |part| try copied.append(try redactValue(allocator, part, self.redactor));
        var object: std.json.ObjectMap = .empty;
        try object.put(allocator, "role", .{ .string = @tagName(role) });
        try object.put(allocator, "content", .{ .array = copied });
        try self.items.append(self.allocator, .{ .object = object });
    }

    fn redactText(self: *Store, allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
        const scrubbed = try providers.scrubSecretPatterns(allocator, text);
        if (self.redactor) |active| {
            defer allocator.free(scrubbed);
            return active.redact(allocator, scrubbed);
        }
        return scrubbed;
    }

    fn validatedItems(self: *Store, raw: []const u8, allocator: std.mem.Allocator) !union(enum) { valid: []const std.json.Value, invalid: []const u8 } {
        _ = self;
        if (!std.unicode.utf8ValidateSlice(raw)) return .{ .invalid = "transcript is not valid UTF-8" };
        const parsed = std.json.parseFromSliceLeaky(std.json.Value, allocator, raw, .{ .allocate = .alloc_always }) catch
            return .{ .invalid = "transcript is not valid JSON" };
        const root = switch (parsed) {
            .object => |object| object,
            else => return .{ .invalid = "expected a JSON object with an items array" },
        };
        const items = root.get("items") orelse return .{ .invalid = "missing items array" };
        const array = arrayOf(items) orelse return .{ .invalid = "items must be an array" };
        for (array) |item| if (item != .object) return .{ .invalid = "every transcript item must be an object" };
        if (validateItems(array, allocator)) |reason| return .{ .invalid = reason };
        return .{ .valid = array };
    }

    fn adoptRaw(self: *Store, raw: []const u8, pending: bool) !void {
        self.items.clearRetainingCapacity();
        _ = self.item_arena.reset(.free_all);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, self.item_arena.allocator(), raw, .{ .allocate = .alloc_always });
        const array = arrayOf(parsed.object.get("items").?) orelse return error.InvalidTranscript;
        try self.items.appendSlice(self.allocator, array);
        self.edited_pending = pending;
    }
};

fn checkWritablePath(store: *const Store, path: []const u8) !void {
    const normalized = try checkedPath(store, path);
    defer store.allocator.free(normalized);
    if (try file_common.isSymlinkPath(normalized)) return error.SymlinkRefused;
}

fn checkedPath(store: *const Store, path: []const u8) ![]const u8 {
    const normalized = try std.fs.path.resolve(store.allocator, &.{path});
    errdefer store.allocator.free(normalized);
    try checkSessionDir(store);
    const parent = std.fs.path.dirname(normalized) orelse return error.PathOutsideSession;
    if (!std.mem.eql(u8, parent, store.session_dir)) return error.PathOutsideSession;
    const base = std.fs.path.basename(normalized);
    if (!std.mem.eql(u8, base, "transcript.json") and !std.mem.eql(u8, base, "transcript.last_good.json"))
        return error.PathOutsideSession;
    return normalized;
}

fn checkSessionDir(store: *const Store) !void {
    const canonical = try fs_compat.realpathAllocPath(store.allocator, store.session_dir);
    defer store.allocator.free(canonical);
    if (!std.mem.eql(u8, canonical, store.session_dir)) return error.SessionDirectoryEscaped;
}

fn readChecked(store: *const Store, path: []const u8) ![]u8 {
    const normalized = try checkedPath(store, path);
    defer store.allocator.free(normalized);
    if (try file_common.isSymlinkPath(normalized)) return error.SymlinkRefused;
    const file = try fs_compat.openPath(normalized, .{ .follow_symlinks = false });
    defer file.close();
    const stat = try fs_compat.stat(file);
    if (stat.size > MAX_TRANSCRIPT_BYTES) return error.TranscriptTooLarge;
    if (stat.kind != .file) return error.InvalidTranscriptFile;
    // Regression: Windows reports INVALID_PARAMETER for streaming reads from
    // no-follow handles, so read the stat-sized file positionally instead.
    if (stat.size == 0) return try store.allocator.alloc(u8, 0);
    const contents = try store.allocator.alloc(u8, @intCast(stat.size));
    errdefer store.allocator.free(contents);
    const n = try file.readAllPositional(contents);
    if (n != contents.len) return error.InvalidTranscriptFile;
    return contents;
}

fn objectOf(value: std.json.Value) ?std.json.ObjectMap {
    return switch (value) {
        .object => |object| object,
        else => null,
    };
}

fn arrayOf(value: std.json.Value) ?[]const std.json.Value {
    return switch (value) {
        .array => |array| array.items,
        else => null,
    };
}

fn stringOf(value: std.json.Value) ?[]const u8 {
    return switch (value) {
        .string => |text| text,
        else => null,
    };
}

fn redactValue(allocator: std.mem.Allocator, value: std.json.Value, redactor: ?*redaction.Redactor) !std.json.Value {
    return switch (value) {
        .string => |text| blk: {
            const scrubbed = try providers.scrubSecretPatterns(allocator, text);
            defer allocator.free(scrubbed);
            break :blk .{ .string = if (redactor) |active| try active.redact(allocator, scrubbed) else try allocator.dupe(u8, scrubbed) };
        },
        .array => |array| blk: {
            var out: std.json.Array = .init(allocator);
            for (array.items) |item| try out.append(try redactValue(allocator, item, redactor));
            break :blk .{ .array = out };
        },
        .object => |object| blk: {
            const type_text = if (object.get("type")) |type_value| stringOf(type_value) orelse "" else "";
            const is_image = std.mem.eql(u8, type_text, "image_url") or std.mem.eql(u8, type_text, "input_image");
            var out: std.json.ObjectMap = .empty;
            var iter = object.iterator();
            while (iter.next()) |entry| {
                const key = try allocator.dupe(u8, entry.key_ptr.*);
                const field = entry.value_ptr.*;
                if (is_image and (std.mem.eql(u8, key, "image_url") or std.mem.eql(u8, key, "url")))
                    try out.put(allocator, key, field)
                else
                    try out.put(allocator, key, try redactValue(allocator, field, redactor));
            }
            break :blk .{ .object = out };
        },
        else => value,
    };
}

fn validateItems(items: []const std.json.Value, allocator: std.mem.Allocator) ?[]const u8 {
    var index: usize = 0;
    while (index < items.len) {
        const item = items[index];
        const role = stringOf(item.object.get("role") orelse return "item is missing role") orelse return "role must be a string";
        if (!std.mem.eql(u8, role, "user") and !std.mem.eql(u8, role, "assistant") and !std.mem.eql(u8, role, "tool"))
            return "role must be user, assistant, or tool";
        const content = item.object.get("content") orelse return "item is missing content";
        if (validateContent(content, allocator)) |reason| return reason;
        const calls_value = item.object.get("tool_calls");
        if (!std.mem.eql(u8, role, "assistant") and calls_value != null) return "tool_calls are only valid on assistant items";
        if (std.mem.eql(u8, role, "tool")) return "orphan tool result without a preceding assistant tool_call";
        const calls: []const std.json.Value = if (calls_value) |value| blk: {
            const array = arrayOf(value) orelse return "tool_calls must be an array";
            break :blk array;
        } else &.{};
        if (calls.len == 0) {
            index += 1;
            continue;
        }
        for (calls, 0..) |call, call_index| {
            if (call != .object) return "tool_call must be an object";
            const id = stringOf(call.object.get("id") orelse return "tool_call is missing id") orelse return "tool_call id must be a non-empty string";
            const name = stringOf(call.object.get("name") orelse return "tool_call is missing name") orelse return "tool_call name must be a non-empty string";
            const arguments = stringOf(call.object.get("arguments") orelse return "tool_call is missing arguments") orelse return "tool_call arguments must be a non-empty string";
            if (id.len == 0 or name.len == 0 or arguments.len == 0) return "tool_call fields must be non-empty strings";
            for (calls[0..call_index]) |prior| if (std.mem.eql(u8, stringOf(prior.object.get("id").?).?, id))
                return "duplicate tool_call id";
        }
        const result_start = index + 1;
        const result_end = result_start + calls.len;
        if (result_end > items.len) return "assistant tool_call is missing its tool result";
        for (items[result_start..result_end], 0..) |result, result_offset| {
            const result_role = if (result == .object) result.object.get("role") else null;
            if (result_role == null or stringOf(result_role.?) == null or !std.mem.eql(u8, stringOf(result_role.?).?, "tool"))
                return "assistant tool_calls must be immediately followed by matching tool results";
            const result_id = stringOf(result.object.get("tool_call_id") orelse return "tool result is missing tool_call_id") orelse
                return "tool_call_id must be a non-empty string";
            if (result_id.len == 0) return "tool_call_id must not be empty";
            var matched = false;
            for (calls) |call| if (std.mem.eql(u8, stringOf(call.object.get("id").?).?, result_id)) {
                matched = true;
                break;
            };
            if (!matched) return "tool result has no matching tool_call id";
            for (items[result_start .. result_start + result_offset]) |prior| {
                const prior_id = prior.object.get("tool_call_id").?;
                if (std.mem.eql(u8, stringOf(prior_id).?, result_id)) return "duplicate tool result id";
            }
        }
        index = result_end;
    }
    return null;
}

fn validateContent(content: std.json.Value, allocator: std.mem.Allocator) ?[]const u8 {
    return switch (content) {
        .string => null,
        .array => |array| blk: {
            for (array.items) |part| {
                const object = objectOf(part) orelse return "content parts must be objects";
                const kind = object.get("type") orelse return "content part is missing type";
                const type_text = stringOf(kind) orelse return "content part type must be a string";
                if (std.mem.eql(u8, type_text, "text")) {
                    const text = object.get("text") orelse return "text part is missing text";
                    if (stringOf(text) == null) return "text part text must be a string";
                } else if (std.mem.eql(u8, type_text, "image_url")) {
                    const image = object.get("image_url") orelse return "image_url part is missing image_url";
                    const url_object = objectOf(image) orelse return "image_url must be an object with url";
                    const url = url_object.get("url") orelse return "image_url is missing url";
                    if (validateDataImage(url, allocator)) |reason| return reason;
                } else if (std.mem.eql(u8, type_text, "input_image")) {
                    const url = object.get("image_url") orelse return "input_image part is missing image_url";
                    if (validateDataImage(url, allocator)) |reason| return reason;
                } else return "unsupported content part type";
            }
            break :blk null;
        },
        else => "content must be a string or an array of content parts",
    };
}

fn validateDataImage(value: std.json.Value, allocator: std.mem.Allocator) ?[]const u8 {
    const url = stringOf(value) orelse return "image URL must be a string";
    const mime_start = image_prefix.len;
    if (!std.mem.startsWith(u8, url, image_prefix)) return "images must be image data URIs";
    const semi = std.mem.indexOfScalarPos(u8, url, mime_start, ';') orelse return "image data URI is missing its MIME suffix";
    const mime = url[mime_start..semi];
    if (!std.mem.eql(u8, mime, "png") and !std.mem.eql(u8, mime, "jpeg") and !std.mem.eql(u8, mime, "gif") and !std.mem.eql(u8, mime, "webp"))
        return "image MIME must be png, jpeg, gif, or webp";
    const marker = ";base64,";
    if (!std.mem.startsWith(u8, url[semi..], marker)) return "image data URI must use base64";
    const encoded = url[semi + marker.len ..];
    const size = std.base64.standard.Decoder.calcSizeForSlice(encoded) catch return "image base64 is invalid";
    if (size > MAX_IMAGE_BYTES) return "decoded image exceeds 5 MiB";
    const decoded = allocator.alloc(u8, size) catch return "image decode allocation failed";
    defer allocator.free(decoded);
    std.base64.standard.Decoder.decode(decoded, encoded) catch return "image base64 is invalid";
    return null;
}

fn testStore(tmp: *std.testing.TmpDir) !Store {
    const root = try compat.fs.Dir.wrap(tmp.dir).realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(root);
    return Store.init(std.testing.allocator, root, "../session", null);
}

fn writeRaw(store: *const Store, raw: []const u8) !void {
    try fs_compat.writeFileAtomicSecure(store.transcript_path, raw);
}

test "transcript confines paths and refuses symlinks" {
    if (comptime @import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try testStore(&tmp);
    defer store.deinit();
    const outside = try std.fs.path.join(std.testing.allocator, &.{ store.session_dir, "..", "outside.json" });
    defer std.testing.allocator.free(outside);
    const original_path = store.transcript_path;
    store.transcript_path = outside;
    try std.testing.expectError(error.PathOutsideSession, store.save(true));
    const replacement = try std.fs.path.join(std.testing.allocator, &.{ store.session_dir, "transcript.json" });
    store.transcript_path = replacement;
    defer {
        store.transcript_path = original_path;
        std.testing.allocator.free(replacement);
    }
    const target = try std.fs.path.join(std.testing.allocator, &.{ store.session_dir, "target.json" });
    defer std.testing.allocator.free(target);
    try fs_compat.writeFileAtomicSecure(target, "{\"items\":[]}");
    var session_dir = try fs_compat.openDirPath(store.session_dir, .{});
    defer session_dir.close();
    try session_dir.symLink("target.json", "transcript.json", .{});
    try std.testing.expectError(error.SymlinkRefused, store.save(true));
    try std.testing.expectError(error.SymlinkRefused, store.loadIfEdited(std.testing.allocator));
}

test "transcript rejects oversized invalid and system-role edits without adopting them" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try testStore(&tmp);
    defer store.deinit();
    try store.appendText(.user, "kept");
    try store.save(true);
    const huge = try std.testing.allocator.alloc(u8, MAX_TRANSCRIPT_BYTES + 1);
    defer std.testing.allocator.free(huge);
    @memset(huge, ' ');
    try writeRaw(&store, huge);
    const huge_note = (try store.loadIfEdited(std.testing.allocator)).?;
    defer std.testing.allocator.free(huge_note);
    try std.testing.expect(std.mem.indexOf(u8, huge_note, "rejected") != null);
    const invalid_utf8 = [_]u8{ 0xff, 0xfe };
    try writeRaw(&store, &invalid_utf8);
    const utf8_note = (try store.loadIfEdited(std.testing.allocator)).?;
    defer std.testing.allocator.free(utf8_note);
    try std.testing.expect(std.mem.indexOf(u8, utf8_note, "UTF-8") != null);
    try writeRaw(&store, "not json");
    const invalid = (try store.loadIfEdited(std.testing.allocator)).?;
    defer std.testing.allocator.free(invalid);
    try std.testing.expect(std.mem.indexOf(u8, invalid, "rejected") != null);
    try std.testing.expectEqualStrings("kept", store.items.items[0].object.get("content").?.string);
    try std.testing.expect((try store.loadIfEdited(std.testing.allocator)) == null);
    try writeRaw(&store, "{\"items\":[{\"role\":\"system\",\"content\":\"override\"}]}");
    const system = (try store.loadIfEdited(std.testing.allocator)).?;
    defer std.testing.allocator.free(system);
    try std.testing.expect(std.mem.indexOf(u8, system, "role") != null);
    try std.testing.expectEqual(@as(usize, 1), store.items.items.len);
}

test "transcript validates tool call pairing strictly" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try testStore(&tmp);
    defer store.deinit();
    try store.appendText(.user, "kept");
    try store.save(true);
    const cases = [_][]const u8{
        "{\"items\":[{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"c1\",\"name\":\"bash\",\"arguments\":\"{}\"}]}]}",
        "{\"items\":[{\"role\":\"tool\",\"tool_call_id\":\"c1\",\"content\":\"orphan\"}]}",
        "{\"items\":[{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"c1\",\"name\":\"bash\",\"arguments\":\"{}\"}]},{\"role\":\"tool\",\"tool_call_id\":\"c1\",\"content\":\"one\"},{\"role\":\"tool\",\"tool_call_id\":\"c1\",\"content\":\"two\"}]}",
        "{\"items\":[{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"c1\",\"name\":\"bash\",\"arguments\":\"{}\"}]},{\"role\":\"tool\",\"tool_call_id\":\"\",\"content\":\"empty\"}]}",
    };
    for (cases) |raw| {
        try writeRaw(&store, raw);
        const note = (try store.loadIfEdited(std.testing.allocator)).?;
        defer std.testing.allocator.free(note);
        try std.testing.expect(std.mem.indexOf(u8, note, "rejected") != null);
        try std.testing.expectEqual(@as(usize, 1), store.items.items.len);
    }
}

test "transcript accepts tool results in any order within the immediate block" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try testStore(&tmp);
    defer store.deinit();
    try store.appendText(.user, "kept");
    try store.save(true);
    try writeRaw(&store, "{\"items\":[{\"role\":\"assistant\",\"content\":\"\",\"tool_calls\":[{\"id\":\"a\",\"name\":\"bash\",\"arguments\":\"{}\"},{\"id\":\"b\",\"name\":\"bash\",\"arguments\":\"{}\"}]},{\"role\":\"tool\",\"tool_call_id\":\"b\",\"content\":\"second\"},{\"role\":\"tool\",\"tool_call_id\":\"a\",\"content\":\"first\"}]}");
    const note = (try store.loadIfEdited(std.testing.allocator)).?;
    defer std.testing.allocator.free(note);
    try std.testing.expect(std.mem.indexOf(u8, note, "loaded your edited") != null);
}

test "transcript adopts a valid edit and preserves the current-turn tail" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try testStore(&tmp);
    defer store.deinit();
    try store.appendText(.user, "old");
    try store.save(true);
    try store.appendText(.assistant, "tail");
    try writeRaw(&store, "{\"items\":[{\"role\":\"user\",\"content\":\"edited\"}]}");
    const note = (try store.loadIfEdited(std.testing.allocator)).?;
    defer std.testing.allocator.free(note);
    try std.testing.expect(store.edited_pending);
    try std.testing.expectEqual(@as(usize, 2), store.items.items.len);
    try std.testing.expectEqualStrings("edited", store.items.items[0].object.get("content").?.string);
    try std.testing.expectEqualStrings("tail", store.items.items[1].object.get("content").?.string);
    try std.testing.expectEqual(@as(usize, 1), store.saved_len);
}

test "transcript accepts both image data URI forms and rejects remote images" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try testStore(&tmp);
    defer store.deinit();
    try store.appendText(.user, "kept");
    try store.save(true);
    const valid = "{\"items\":[{\"role\":\"user\",\"content\":[{\"type\":\"text\",\"text\":\"look\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,iVBORw0KGgo=\"}},{\"type\":\"input_image\",\"image_url\":\"data:image/jpeg;base64,/9j/2Q==\"}]}]}";
    try writeRaw(&store, valid);
    const note = (try store.loadIfEdited(std.testing.allocator)).?;
    defer std.testing.allocator.free(note);
    try std.testing.expect(std.mem.indexOf(u8, note, "loaded your edited") != null);
    try writeRaw(&store, "{\"items\":[{\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"https://example.com/image.png\"}]}]}");
    const remote = (try store.loadIfEdited(std.testing.allocator)).?;
    defer std.testing.allocator.free(remote);
    try std.testing.expect(std.mem.indexOf(u8, remote, "data URIs") != null);
}

test "transcript redacts secrets and PII before disk write" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var redactor = redaction.Redactor.init(std.testing.allocator, .{});
    defer redactor.deinit();
    const root = try compat.fs.Dir.wrap(tmp.dir).realpathAlloc(std.testing.allocator, ".");
    defer std.testing.allocator.free(root);
    var store = try Store.init(std.testing.allocator, root, "session", &redactor);
    defer store.deinit();
    try store.appendText(.assistant, "sk-test-secret-value user@example.com");
    try store.save(true);
    const disk = try fs_compat.readFileAlloc(compat.fs.cwd(), std.testing.allocator, store.transcript_path, MAX_TRANSCRIPT_BYTES);
    defer std.testing.allocator.free(disk);
    try std.testing.expect(std.mem.indexOf(u8, disk, "sk-test-secret-value") == null);
    try std.testing.expect(std.mem.indexOf(u8, disk, "user@example.com") == null);
    try std.testing.expect(std.mem.indexOf(u8, disk, "REDACTED") != null);
}

test "transcript last_good saves and reverts cleanly" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try testStore(&tmp);
    defer store.deinit();
    try store.appendText(.user, "accepted");
    try store.save(true);
    try store.appendText(.assistant, "uncommitted");
    try store.save(false);
    try store.revertToLastGood();
    try std.testing.expectEqual(@as(usize, 1), store.items.items.len);
    try std.testing.expectEqualStrings("accepted", store.items.items[0].object.get("content").?.string);
    try std.testing.expect(!store.edited_pending);
}

test "transcript redaction leaves image data bytes unchanged" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    var redactor = redaction.Redactor.init(std.testing.allocator, .{});
    defer redactor.deinit();
    const root = try compat.fs.Dir.wrap(tmp.dir).realpathAlloc(allocator, ".");
    var store = try Store.init(std.testing.allocator, root, "session", &redactor);
    defer store.deinit();
    const image = "data:image/png;base64,iVBORw0KGgo=";
    var text_part: std.json.ObjectMap = .empty;
    try text_part.put(allocator, "type", .{ .string = "text" });
    try text_part.put(allocator, "text", .{ .string = "user@example.com" });
    var image_part: std.json.ObjectMap = .empty;
    try image_part.put(allocator, "type", .{ .string = "input_image" });
    try image_part.put(allocator, "image_url", .{ .string = image });
    const content = [_]std.json.Value{ .{ .object = text_part }, .{ .object = image_part } };
    try store.appendParts(.user, &content);
    try store.save(true);
    const disk = try fs_compat.readFileAlloc(compat.fs.cwd(), std.testing.allocator, store.transcript_path, MAX_TRANSCRIPT_BYTES);
    defer std.testing.allocator.free(disk);
    try std.testing.expect(std.mem.indexOf(u8, disk, image) != null);
    try std.testing.expect(std.mem.indexOf(u8, disk, "user@example.com") == null);
}

test "transcript oversized edit is rejected with a note instead of ending the turn" {
    // Regression: readChecked's TranscriptTooLarge propagated out of runTurn, so an
    // oversized edit made every later turn fail instead of using the old transcript.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try testStore(&tmp);
    defer store.deinit();
    try store.appendText(.user, "kept");
    try store.save(true);
    const huge = try std.testing.allocator.alloc(u8, MAX_TRANSCRIPT_BYTES + 1);
    defer std.testing.allocator.free(huge);
    @memset(huge, ' ');
    try writeRaw(&store, huge);
    const note = (try store.loadIfEdited(std.testing.allocator)).?;
    defer std.testing.allocator.free(note);
    try std.testing.expect(std.mem.indexOf(u8, note, "rejected") != null);
    try std.testing.expect(std.mem.indexOf(u8, note, "4194304") != null);
    try std.testing.expectEqualStrings("kept", store.items.items[0].object.get("content").?.string);
    try std.testing.expect(!store.edited_pending);
}

test "transcript revert keeps the accepted items as the new last_good" {
    // Regression: revertToLastGood ended in save(true), which copied the rejected
    // edited bytes back over transcript.last_good.json, so a second rejection had
    // nothing accepted left to restore.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try testStore(&tmp);
    defer store.deinit();
    try store.appendText(.user, "accepted");
    try store.save(true);
    try writeRaw(&store, "{\"items\":[{\"role\":\"user\",\"content\":\"edited\"}]}");
    const note = (try store.loadIfEdited(std.testing.allocator)).?;
    defer std.testing.allocator.free(note);
    try std.testing.expect(store.edited_pending);
    try store.revertToLastGood();
    try std.testing.expect(!store.edited_pending);
    const good = try readChecked(&store, store.last_good_path);
    defer std.testing.allocator.free(good);
    try std.testing.expect(std.mem.indexOf(u8, good, "accepted") != null);
    try std.testing.expect(std.mem.indexOf(u8, good, "edited") == null);
    try std.testing.expectEqualStrings("accepted", store.items.items[0].object.get("content").?.string);
}

test "transcript rejects malformed shapes and remote or oversized images" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = try testStore(&tmp);
    defer store.deinit();
    try store.appendText(.user, "kept");
    try store.save(true);
    const big = try std.testing.allocator.alloc(u8, 7 * 1024 * 1024);
    defer std.testing.allocator.free(big);
    @memset(big, 'A');
    const big_url = try std.fmt.allocPrint(std.testing.allocator, "data:image/png;base64,{s}", .{big});
    defer std.testing.allocator.free(big_url);
    const cases = [_][]const u8{
        "[]",
        "{\"items\":{}}",
        "{\"items\":[1]}",
        "{\"items\":[{\"content\":\"no role\"}]}",
        "{\"items\":[{\"role\":\"user\"}]}",
        "{\"items\":[{\"role\":\"assistant\",\"content\":[{\"type\":\"text\"}]}]}",
        "{\"items\":[{\"role\":\"user\",\"content\":[{\"type\":\"audio\"}]}]}",
        "{\"items\":[{\"role\":\"user\",\"content\":[{\"type\":\"image_url\",\"image_url\":{\"url\":\"file:///etc/passwd\"}}]}]}",
        "{\"items\":[{\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"data:image/svg+xml;base64,QQ==\"}]}]}",
        "{\"items\":[{\"role\":\"user\",\"content\":[{\"type\":\"input_image\",\"image_url\":\"data:image/png;base64,@@@@\"}]}]}",
        "{\"items\":[{\"role\":\"user\",\"content\":\"x\",\"tool_calls\":[]}]}",
        "{\"items\":[{\"role\":\"assistant\",\"content\":\"x\",\"tool_calls\":{}}]}",
        "{\"items\":[{\"role\":\"assistant\",\"content\":\"x\",\"tool_calls\":[{\"name\":\"bash\",\"arguments\":\"{}\"}]}]}",
        "{\"items\":[{\"role\":\"assistant\",\"content\":\"x\",\"tool_calls\":[{\"id\":\"a\",\"name\":\"bash\",\"arguments\":\"{}\"},{\"id\":\"a\",\"name\":\"bash\",\"arguments\":\"{}\"}]},{\"role\":\"tool\",\"tool_call_id\":\"a\",\"content\":\"1\"},{\"role\":\"tool\",\"tool_call_id\":\"a\",\"content\":\"2\"}]}",
    };
    for (cases) |raw| {
        try writeRaw(&store, raw);
        const note = (try store.loadIfEdited(std.testing.allocator)).?;
        defer std.testing.allocator.free(note);
        try std.testing.expect(std.mem.indexOf(u8, note, "rejected") != null);
        try std.testing.expectEqualStrings("kept", store.items.items[0].object.get("content").?.string);
    }
    // A decoded image over 5 MiB always base64-encodes past the 4 MiB transcript
    // cap, so the size check fires first; the per-image cap is the second gate
    // for any future transcript-limit change.
    const oversized = try std.fmt.allocPrint(std.testing.allocator, "{{\"items\":[{{\"role\":\"user\",\"content\":[{{\"type\":\"input_image\",\"image_url\":\"{s}\"}}]}}]}}", .{big_url});
    defer std.testing.allocator.free(oversized);
    try writeRaw(&store, oversized);
    const note = (try store.loadIfEdited(std.testing.allocator)).?;
    defer std.testing.allocator.free(note);
    try std.testing.expect(std.mem.indexOf(u8, note, "exceeds") != null);
    try std.testing.expectEqual(@as(usize, 1), store.items.items.len);
}
