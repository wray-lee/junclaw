const std = @import("std");
const builtin = @import("builtin");
const compat = @import("compat");
const fs_compat = @import("../../fs_compat.zig");
const config_types = @import("../../config_types.zig");
const providers = @import("../../providers/root.zig");
const redaction = @import("../../redaction.zig");
const multimodal = @import("../../multimodal.zig");
const dispatcher = @import("../../agent/dispatcher.zig");
const cost = @import("../../cost.zig");
const port = @import("../port.zig");
const prompt_mod = @import("prompt.zig");
const meter = @import("meter.zig");
const bash_mod = @import("bash.zig");
const transcript = @import("transcript.zig");
const SecurityPolicy = @import("../../security/policy.zig").SecurityPolicy;
const file_common = @import("../../tools/file_common.zig");
const text_helpers = @import("../../providers/text_helpers.zig");

pub const Options = struct {
    provider: providers.Provider,
    data_root: []const u8,
    model: []const u8,
    policy: ?*const SecurityPolicy = null,
    allowed_paths: []const []const u8 = &.{},
    redactor: ?*redaction.Redactor = null,
    max_tool_iterations: usize = 10,
    max_tokens: ?u32 = null,
    reasoning_effort: ?[]const u8 = null,
    reasoning_mode: config_types.ReasoningMode = .off,
    context_window: ?u64 = null,
    image_ingestion: ImageIngestion = .passthrough,
    now_ms: *const fn () i64 = defaultClock,
    temperature: f64 = 0.7,
};

/// Native inbound [IMAGE:] handling, shared in shape with the dsh adapter.
pub const ImageIngestion = union(enum) {
    passthrough,
    strip,
    attach: multimodal.MultimodalConfig,
};

fn defaultClock() i64 {
    return compat.time.milliTimestamp();
}

/// One ReAct loop, one bash tool, and one model-editable JSON transcript.
/// The instance must remain at a stable address for the port VTable.
const empty_reply_note = "[harness] your previous reply was empty. Reply to the user, or call a tool if work remains.";

pub const FreehandHarness = struct {
    allocator: std.mem.Allocator,
    opts: Options,
    store: ?transcript.Store = null,
    session_key: []const u8 = "",
    workspace_dir: []const u8 = ".",
    workspace_owned: bool = false,
    started_ms: i64,
    turn_count: u64 = 0,
    input_tokens: u64 = 0,
    output_tokens: u64 = 0,
    // shortcut: providers.TokenUsage has no cached-input field, so the meter reports cached 0.
    cached_tokens: u64 = 0,
    last_context_tokens: u64 = 0,
    cost_usd: f64 = 0,
    /// False when the model has no table price; the meter then hides cost like upstream.
    cost_known: bool = true,
    interrupted: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    active_tool: std.atomic.Value(u8) = std.atomic.Value(u8).init(0),

    pub fn init(allocator: std.mem.Allocator, opts: Options) FreehandHarness {
        return .{ .allocator = allocator, .opts = opts, .started_ms = opts.now_ms() };
    }

    pub fn harness(self: *FreehandHarness) port.Harness {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }

    pub fn interruptPending(self: *const FreehandHarness) bool {
        return self.interrupted.load(.acquire);
    }

    /// Follow a host key canonicalization before the old key slice is freed.
    pub fn rebindSessionKey(self: *FreehandHarness, session_key: []const u8) !void {
        if (self.store == null) {
            try self.ensureStore(session_key);
            return;
        }
        const owned_key = try self.allocator.dupe(u8, session_key);
        errdefer self.allocator.free(owned_key);
        var next = try transcript.Store.init(
            self.allocator,
            self.opts.data_root,
            session_key,
            self.opts.redactor,
        );
        errdefer next.deinit();
        const old = &self.store.?;
        // A pre-existing canonical transcript wins. Never overwrite a newer
        // canonical session while importing the legacy copy.
        if (!try next.exists()) {
            var legacy_dir = try fs_compat.openDirPath(old.session_dir, .{});
            defer legacy_dir.close();
            for ([_][]const u8{ "transcript.json", "transcript.last_good.json" }) |name| {
                const source_path = try std.fs.path.join(self.allocator, &.{ old.session_dir, name });
                defer self.allocator.free(source_path);
                if (try file_common.isSymlinkPath(source_path)) return error.SymlinkRefused;
                const target_path = try std.fs.path.join(self.allocator, &.{ next.session_dir, name });
                defer self.allocator.free(target_path);
                const raw = try fs_compat.readFileAlloc(legacy_dir, self.allocator, name, transcript.MAX_TRANSCRIPT_BYTES);
                defer self.allocator.free(raw);
                _ = try fs_compat.writeFileAtomicSecureNoReplace(target_path, raw);
            }
        }
        _ = try next.loadExisting();
        old.deinit();
        self.store = next;
        self.allocator.free(self.session_key);
        self.session_key = owned_key;
    }

    /// The host owns the live model selection; mirror it before the next call.
    pub fn setCallConfig(
        self: *FreehandHarness,
        model: []const u8,
        reasoning_effort: ?[]const u8,
        reasoning_mode: config_types.ReasoningMode,
        max_tokens: ?u32,
        context_window: u64,
    ) void {
        self.opts.model = model;
        self.opts.reasoning_effort = reasoning_effort;
        self.opts.reasoning_mode = reasoning_mode;
        self.opts.max_tokens = max_tokens;
        self.opts.context_window = context_window;
    }

    pub fn setImageIngestion(self: *FreehandHarness, ingestion: ImageIngestion) void {
        self.opts.image_ingestion = ingestion;
    }

    const vtable = port.Harness.VTable{
        .runTurn = runTurn,
        .requestInterrupt = requestInterrupt,
        .clearInterrupt = clearInterrupt,
        .activeToolName = activeToolName,
        .restore = restore,
        .reset = reset,
        .invalidatePrompt = invalidatePrompt,
        .info = info,
        .deinit = deinit,
    };

    fn setWorkspace(self: *FreehandHarness, value: []const u8) !void {
        if (self.workspace_owned and std.mem.eql(u8, self.workspace_dir, value)) return;
        const owned = try self.allocator.dupe(u8, value);
        if (self.workspace_owned) self.allocator.free(self.workspace_dir);
        self.workspace_dir = owned;
        self.workspace_owned = true;
    }

    fn ensureStore(self: *FreehandHarness, session_key: []const u8) !void {
        if (self.store != null and std.mem.eql(u8, self.session_key, session_key)) return;
        var next = try transcript.Store.init(self.allocator, self.opts.data_root, session_key, self.opts.redactor);
        errdefer next.deinit();
        if (try next.exists()) _ = try next.loadExisting();
        const owned_key = try self.allocator.dupe(u8, session_key);
        if (self.store) |*old| old.deinit();
        self.allocator.free(self.session_key);
        self.session_key = owned_key;
        self.store = next;
    }

    fn runTurn(ptr: *anyopaque, input: port.TurnInput) anyerror!port.TurnResult {
        const self: *FreehandHarness = @ptrCast(@alignCast(ptr));
        if (input.workspace_dir) |workspace| try self.setWorkspace(workspace);
        try self.ensureStore(if (input.session_key) |key| key else if (self.session_key.len > 0) self.session_key else "default");
        if (self.interrupted.load(.acquire)) return self.result("", .interrupted, 0);
        var arena = std.heap.ArenaAllocator.init(self.allocator);
        defer arena.deinit();
        const allocator = arena.allocator();
        const store = &self.store.?;
        if (try store.loadIfEdited(allocator)) |note| try store.appendNote(note);
        try store.appendText(.user, input.user_message);
        try store.save(!store.edited_pending);
        var iterations: usize = 0;
        var retried_edit = false;
        var retried_empty = false;
        while (iterations < self.opts.max_tool_iterations) {
            if (self.interrupted.load(.acquire)) return self.result("", .interrupted, iterations);
            if (try store.loadIfEdited(allocator)) |note| try store.appendNote(note);
            try store.save(!store.edited_pending);
            const messages = try self.buildMessages(allocator);
            const specs = [_]providers.ToolSpec{bash_mod.tool_spec};
            const request = providers.ChatRequest{
                .messages = messages,
                .model = self.opts.model,
                .temperature = self.opts.temperature,
                .max_tokens = self.opts.max_tokens,
                .reasoning_effort = self.opts.reasoning_effort,
                .include_reasoning = self.opts.reasoning_mode != .off,
                .tools = &specs,
                .session_id = input.session_key,
            };
            self.turn_count += 1;
            var response = self.callModel(allocator, request, input.live_stream, input.sink) catch |err| {
                if (!retried_edit and store.edited_pending and (try self.lastGoodExists()) and
                    transcriptEditRejected(allocator, err))
                {
                    retried_edit = true;
                    try store.revertToLastGood();
                    try store.appendNote(try self.rejectionNote(allocator, err));
                    try store.save(true);
                    continue;
                }
                return err;
            };
            iterations += 1;
            store.markAccepted();
            self.recordUsage(response.usage);
            if (input.sink) |sink| sink.send(.{ .usage = .{
                .ts = compat.time.timestamp(),
                .provider = self.opts.provider.getName(),
                .model = self.opts.model,
                .usage = response.usage,
                .success = true,
            } });
            if (response.truncated) {
                response.tool_calls = &.{};
                try store.appendAssistant(response.content orelse "", &.{});
                try store.appendNote("[harness] the model response was cut off; no tool calls were executed.");
            } else {
                try store.appendAssistant(response.content orelse "", response.tool_calls);
            }
            if (self.interrupted.load(.acquire)) {
                self.active_tool.store(0, .release);
                try completeInterruptedCalls(store, response.tool_calls, 0);
                try self.finishRound(allocator);
                return self.result("", .interrupted, iterations);
            }
            if (response.tool_calls.len == 0) {
                try self.finishRound(allocator);
                // Regression: an empty completion (gemini-flash after a tool
                // round) ended the turn with a blank reply. Nudge once like the
                // native loop, then fail loudly instead of sending nothing.
                if (!response.truncated and std.mem.trim(u8, response.content orelse "", " \t\r\n").len == 0) {
                    if (!retried_empty and iterations < self.opts.max_tool_iterations) {
                        retried_empty = true;
                        try store.appendNote(empty_reply_note);
                        try store.save(!store.edited_pending);
                        continue;
                    }
                    return error.NoResponseContent;
                }
                return self.result(response.content orelse "", .completed, iterations);
            }
            for (response.tool_calls, 0..) |call, call_index| {
                self.active_tool.store(if (std.mem.eql(u8, call.name, "bash")) 1 else 0, .release);
                if (input.sink) |sink| sink.send(.{ .tool_call = .{
                    .call_id = call.id,
                    .name = call.name,
                    .arguments_json = call.arguments,
                } });
                const output: bash_mod.Result = if (std.mem.eql(u8, call.name, "bash"))
                    bash_mod.execute(allocator, .{
                        .workspace_dir = self.workspace_dir,
                        .allowed_paths = self.opts.allowed_paths,
                        .policy = self.opts.policy,
                        .redactor = self.opts.redactor,
                        .cancel = &self.interrupted,
                    }, call.arguments) catch |err| .{
                        .output = try std.fmt.allocPrint(allocator, "bash: tool call failed ({s})", .{@errorName(err)}),
                        .is_error = true,
                    }
                else
                    .{ .output = try std.fmt.allocPrint(allocator, "unknown tool {s}", .{call.name}), .is_error = true };
                self.active_tool.store(0, .release);
                try store.appendToolResult(call.id, output.output);
                if (input.sink) |sink| sink.send(.{ .tool_result = .{
                    .call_id = call.id,
                    .name = call.name,
                    .output = output.output,
                    .is_error = output.is_error,
                } });
                if (self.interrupted.load(.acquire)) {
                    try completeInterruptedCalls(store, response.tool_calls, call_index + 1);
                    break;
                }
            }
            try self.finishRound(allocator);
            if (self.interrupted.load(.acquire)) return self.result("", .interrupted, iterations);
        }
        return self.result("[harness] maximum tool iterations reached", .completed, iterations);
    }

    fn finishRound(self: *FreehandHarness, allocator: std.mem.Allocator) !void {
        const store = &self.store.?;
        if (try store.loadIfEdited(allocator)) |note| try store.appendNote(note);
        const line = try meter.format(allocator, .{
            .turn = self.turn_count,
            .last_context_tokens = self.last_context_tokens,
            .input_tokens = self.input_tokens,
            .cached_tokens = self.cached_tokens,
            .output_tokens = self.output_tokens,
            .context_window = self.opts.context_window,
            .cost_usd = if (self.cost_known) self.cost_usd else null,
            .started_ms = self.started_ms,
            .now_ms = self.opts.now_ms(),
        });
        try store.appendNote(line);
        try store.save(!store.edited_pending);
    }

    fn callModel(self: *FreehandHarness, allocator: std.mem.Allocator, request: providers.ChatRequest, live_stream: bool, sink: ?port.Sink) !providers.ChatResponse {
        providers.clearLastApiErrorDetail();
        if (live_stream and self.opts.provider.supportsStreaming() and self.opts.provider.supportsStreamingNativeToolsForModel(self.opts.model)) {
            var relay = StreamRelay{ .sink = sink, .harness = self, .allocator = allocator };
            const streamed = try self.opts.provider.streamChat(allocator, request, self.opts.model, self.opts.temperature, onChunk, @ptrCast(&relay));
            return .{
                .content = streamed.content,
                .tool_calls = streamed.tool_calls,
                .usage = streamed.usage,
                .model = streamed.model,
                .truncated = streamed.truncated,
            };
        }
        var response = if (self.opts.provider.supportsNativeTools())
            try self.opts.provider.chatWithTools(allocator, request)
        else
            try self.opts.provider.chat(allocator, request, self.opts.model, self.opts.temperature);
        if (response.tool_calls.len == 0 and !response.truncated and dispatcher.containsToolCallMarkup(response.content orelse "")) {
            const parsed = try dispatcher.parseToolCalls(allocator, response.content orelse "");
            response.content = parsed.text;
            if (parsed.calls.len > 0) {
                const calls = try allocator.alloc(providers.ToolCall, parsed.calls.len);
                for (parsed.calls, 0..) |call, i| calls[i] = .{
                    .id = try std.fmt.allocPrint(allocator, "call-{d}", .{self.turn_count * 1000 + i}),
                    .name = try allocator.dupe(u8, call.name),
                    .arguments = try allocator.dupe(u8, call.arguments_json),
                };
                response.tool_calls = calls;
            }
        }
        return response;
    }

    const StreamRelay = struct {
        sink: ?port.Sink,
        harness: *FreehandHarness,
        allocator: std.mem.Allocator,
    };
    fn onChunk(ctx: *anyopaque, chunk: providers.StreamChunk) void {
        if (chunk.is_final) return;
        const relay: *StreamRelay = @ptrCast(@alignCast(ctx));
        if (relay.sink) |sink| {
            const safe = relay.harness.redact(relay.allocator, chunk.delta) catch return;
            sink.send(.{ .delta = providers.StreamChunk.textDelta(safe) });
        }
    }

    fn buildMessages(self: *FreehandHarness, allocator: std.mem.Allocator) ![]providers.ChatMessage {
        const store = &self.store.?;
        const system = try prompt_mod.render(allocator, store.transcript_path, prompt_mod.default_image_part);
        var messages: std.ArrayListUnmanaged(providers.ChatMessage) = .empty;
        errdefer messages.deinit(allocator);
        try messages.append(allocator, .{ .role = .system, .content = system });
        const vision = self.opts.provider.supportsVisionForModel(self.opts.model);
        var last_user: ?usize = null;
        for (store.items.items, 0..) |item, item_index| {
            const role_text = item.object.get("role").?.string;
            const role = providers.Role.fromSlice(role_text) orelse continue;
            // A truncated tool result can end mid-codepoint; the provider rejects
            // the whole request on invalid UTF-8, so repair it at this boundary.
            const safe_content = try lossilyUtf8(allocator, item.object.get("content").?);
            const converted = try self.convertContent(allocator, safe_content, vision);
            if (std.mem.eql(u8, role_text, "tool")) {
                const body = try self.redact(allocator, converted.text);
                const rendered = try std.fmt.allocPrint(allocator, "[Tool results]\n<tool_result name=\"{s}\" status=\"ok\">\n{s}\n</tool_result>\n", .{ toolNameFor(store.items.items, item_index), body });
                last_user = messages.items.len;
                try messages.append(allocator, .{ .role = .user, .content = rendered, .content_parts = converted.parts });
                continue;
            }
            if (std.mem.eql(u8, role_text, "assistant")) {
                const text = try assistantHistory(allocator, converted.text, item.object.get("tool_calls"));
                try messages.append(allocator, .{ .role = .assistant, .content = try self.redact(allocator, text), .content_parts = converted.parts });
            } else {
                last_user = messages.items.len;
                try messages.append(allocator, .{ .role = role, .content = try self.redact(allocator, converted.text), .content_parts = converted.parts });
            }
        }
        if (last_user) |index| {
            var single = [_]providers.ChatMessage{messages.items[index]};
            const config: ?multimodal.MultimodalConfig = switch (self.opts.image_ingestion) {
                .passthrough => if (vision) .{ .allowed_dirs = &.{self.workspace_dir} } else null,
                .strip => null,
                .attach => |value| value,
            };
            const prepared = if (config) |value|
                try multimodal.prepareMessagesForProvider(allocator, &single, value)
            else
                try multimodal.stripImageMarkers(allocator, &single);
            messages.items[index] = prepared[0];
        }
        return messages.toOwnedSlice(allocator);
    }

    const Converted = struct { text: []const u8, parts: ?[]const providers.ContentPart = null };

    fn convertContent(self: *FreehandHarness, allocator: std.mem.Allocator, content: std.json.Value, vision: bool) !Converted {
        _ = self;
        if (content == .string) return .{ .text = content.string };
        var text: std.ArrayListUnmanaged(u8) = .empty;
        var parts: std.ArrayListUnmanaged(providers.ContentPart) = .empty;
        for (content.array.items) |part| {
            const object = switch (part) {
                .object => |value| value,
                else => return error.InvalidTranscriptContent,
            };
            const kind = object.get("type").?.string;
            if (std.mem.eql(u8, kind, "text")) {
                try text.appendSlice(allocator, object.get("text").?.string);
            } else if (!vision) {
                try text.appendSlice(allocator, "\n[image omitted because the current model does not support vision]");
            } else {
                const url = if (std.mem.eql(u8, kind, "input_image"))
                    object.get("image_url").?.string
                else
                    object.get("image_url").?.object.get("url").?.string;
                const comma = std.mem.indexOfScalar(u8, url, ',').?;
                const header = url[0..comma];
                const media = header["data:".len .. header.len - ";base64".len];
                try parts.append(allocator, .{ .image_base64 = .{ .data = url[comma + 1 ..], .media_type = media } });
            }
        }
        return .{ .text = text.items, .parts = if (parts.items.len == 0) null else parts.items };
    }

    /// Replace each invalid byte with U+FFFD; valid input is returned as-is.
    fn lossilyUtf8(allocator: std.mem.Allocator, value: std.json.Value) !std.json.Value {
        return switch (value) {
            .string => |text| blk: {
                if (std.unicode.utf8ValidateSlice(text)) break :blk .{ .string = text };
                var out: std.Io.Writer.Allocating = .init(allocator);
                errdefer out.deinit();
                var index: usize = 0;
                while (index < text.len) {
                    const len = std.unicode.utf8ByteSequenceLength(text[index]) catch 0;
                    const decoded = if (len != 0 and index + len <= text.len)
                        std.unicode.utf8Decode(text[index .. index + len]) catch null
                    else
                        null;
                    if (decoded != null) {
                        try out.writer.writeAll(text[index .. index + len]);
                        index += len;
                    } else {
                        try out.writer.writeAll("\u{FFFD}");
                        index += 1;
                    }
                }
                break :blk .{ .string = try out.toOwnedSlice() };
            },
            .array => |array| blk: {
                var out: std.json.Array = .init(allocator);
                for (array.items) |item| try out.append(try lossilyUtf8(allocator, item));
                break :blk .{ .array = out };
            },
            .object => |object| blk: {
                var out: std.json.ObjectMap = .empty;
                var iter = object.iterator();
                while (iter.next()) |entry| {
                    try out.put(allocator, entry.key_ptr.*, try lossilyUtf8(allocator, entry.value_ptr.*));
                }
                break :blk .{ .object = out };
            },
            else => value,
        };
    }

    fn assistantHistory(allocator: std.mem.Allocator, text: []const u8, calls_value: ?std.json.Value) ![]const u8 {
        var writer: std.Io.Writer.Allocating = .init(allocator);
        errdefer writer.deinit();
        try writer.writer.writeAll(text);
        if (calls_value) |value| {
            for (value.array.items) |call| {
                if (writer.writer.end > 0) try writer.writer.writeByte('\n');
                try writer.writer.writeAll("<tool_call>\n{\"name\": ");
                try std.json.Stringify.value(call.object.get("name").?.string, .{}, &writer.writer);
                try writer.writer.writeAll(", \"arguments\": ");
                try writer.writer.writeAll(call.object.get("arguments").?.string);
                try writer.writer.writeAll("}\n</tool_call>\n");
            }
        }
        return writer.toOwnedSlice();
    }

    fn toolNameFor(items: []const std.json.Value, result_index: usize) []const u8 {
        const id = items[result_index].object.get("tool_call_id").?.string;
        var i = result_index;
        while (i > 0) {
            i -= 1;
            const calls = items[i].object.get("tool_calls") orelse continue;
            for (calls.array.items) |call| if (std.mem.eql(u8, call.object.get("id").?.string, id))
                return call.object.get("name").?.string;
        }
        return "bash";
    }

    fn redact(self: *FreehandHarness, allocator: std.mem.Allocator, text: []const u8) ![]const u8 {
        const scrubbed = try providers.scrubSecretPatterns(allocator, text);
        if (self.opts.redactor) |active| return active.redact(allocator, scrubbed);
        return scrubbed;
    }

    fn recordUsage(self: *FreehandHarness, usage: providers.TokenUsage) void {
        if (cost.knownPricing(self.opts.model) == null) {
            self.cost_known = false;
        } else {
            self.cost_usd += cost.TokenUsage.fromProviders(self.opts.model, usage).cost_usd;
        }
        self.input_tokens += usage.prompt_tokens;
        self.output_tokens += usage.completion_tokens;
        self.last_context_tokens = usage.prompt_tokens;
    }

    /// Only a transient failure keeps a pending edit: a rate limit, timeout,
    /// auth or transport error says nothing about the edit. Everything else
    /// fails closed and restores last_good, because the provider stack collapses
    /// a non-2xx response into a bare status error, so an unrecognized failure is
    /// more likely to be the edited transcript itself; keeping the edit there
    /// would make every later turn fail with no way back.
    fn transcriptEditRejected(allocator: std.mem.Allocator, err: anyerror) bool {
        switch (err) {
            error.RateLimited,
            error.ContextLengthExceeded,
            error.CredentialsNotSet,
            error.TokenExpired,
            error.OutOfMemory,
            error.CurlTimeout,
            error.CurlPreSendError,
            error.CurlFailed,
            error.CurlReadError,
            error.CurlWaitError,
            error.CurlWriteError,
            error.CurlDnsError,
            error.CurlConnectError,
            error.CurlTlsError,
            => return false,
            else => {},
        }
        const snapshot = providers.snapshotLastApiErrorDetail(allocator) catch null;
        defer if (snapshot) |text| allocator.free(text);
        if (snapshot) |detail| {
            if (text_helpers.containsAsciiFold(detail, "rate") and text_helpers.containsAsciiFold(detail, "limit")) return false;
            if (text_helpers.containsAsciiFold(detail, "timeout") or text_helpers.containsAsciiFold(detail, "timed out")) return false;
            if (text_helpers.containsAsciiFold(detail, "unauthorized") or text_helpers.containsAsciiFold(detail, "invalid api key")) return false;
        }
        return true;
    }
    fn lastGoodExists(self: *FreehandHarness) !bool {
        compat.fs.accessAbsolute(self.store.?.last_good_path, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }

    fn rejectionNote(self: *FreehandHarness, allocator: std.mem.Allocator, err: anyerror) ![]const u8 {
        const snapshot = (try providers.snapshotLastApiErrorDetail(allocator)) orelse try allocator.dupe(u8, @errorName(err));
        defer allocator.free(snapshot);
        const safe = try providers.sanitizeApiError(allocator, snapshot);
        defer allocator.free(safe);
        const clean = try self.redact(allocator, safe);
        return std.fmt.allocPrint(allocator, "[harness] the API rejected your edited transcript; the last accepted transcript was restored. Error: {s}", .{clean[0..@min(clean.len, 1500)]});
    }

    fn result(self: *FreehandHarness, text: []const u8, reason: port.EndReason, turns: u64) !port.TurnResult {
        const reply = try self.allocator.dupe(u8, text);
        return .{
            .reply = reply,
            .persisted_reply = reply,
            .total_tokens = self.input_tokens + self.output_tokens,
            .turn_count = turns,
            .end_reason = reason,
        };
    }

    fn completeInterruptedCalls(store: *transcript.Store, calls: []const providers.ToolCall, first: usize) !void {
        var index = first;
        while (index < calls.len) : (index += 1) {
            try store.appendToolResult(calls[index].id, "[harness] tool call was not executed because the turn was interrupted");
        }
    }

    fn requestInterrupt(ptr: *anyopaque) void {
        const self: *FreehandHarness = @ptrCast(@alignCast(ptr));
        self.interrupted.store(true, .release);
    }
    fn clearInterrupt(ptr: *anyopaque) void {
        const self: *FreehandHarness = @ptrCast(@alignCast(ptr));
        self.interrupted.store(false, .release);
    }
    fn activeToolName(ptr: *anyopaque, allocator: std.mem.Allocator) anyerror!?[]u8 {
        const self: *FreehandHarness = @ptrCast(@alignCast(ptr));
        if (self.active_tool.load(.acquire) == 0) return null;
        return @as(?[]u8, try allocator.dupe(u8, "bash"));
    }
    fn restore(ptr: *anyopaque, input: port.RestoreInput) anyerror!void {
        const self: *FreehandHarness = @ptrCast(@alignCast(ptr));
        // The host may hand in memory it frees on return (a Session's workspace
        // string), so keep an owned copy instead of borrowing it across turns.
        if (input.workspace_dir) |workspace| try self.setWorkspace(workspace);
        try self.ensureStore(input.session_key orelse if (self.session_key.len > 0) self.session_key else "default");
        const store = &self.store.?;
        if (try store.exists()) {
            _ = try store.loadExisting();
            return;
        }
        for (input.messages) |message| {
            // Runtime commands are host directives, not conversation rows.
            if (@import("../../memory/root.zig").isRuntimeCommandRole(message.role)) continue;
            if (std.mem.eql(u8, message.role, "tool")) {
                try store.appendNote(message.content);
            } else {
                const role: transcript.Role = if (std.mem.eql(u8, message.role, "assistant")) .assistant else .user;
                try store.appendText(role, message.content);
            }
        }
        try store.save(true);
    }
    fn reset(ptr: *anyopaque) void {
        const self: *FreehandHarness = @ptrCast(@alignCast(ptr));
        if (self.store) |*store| store.reset();
        self.turn_count = 0;
        self.input_tokens = 0;
        self.output_tokens = 0;
        self.cached_tokens = 0;
        self.last_context_tokens = 0;
        self.cost_usd = 0;
        self.cost_known = true;
        self.started_ms = self.opts.now_ms();
        clearInterrupt(ptr);
    }
    fn invalidatePrompt(_: *anyopaque) void {}
    fn info(ptr: *anyopaque) port.Info {
        const self: *FreehandHarness = @ptrCast(@alignCast(ptr));
        return .{
            .provider_name = self.opts.provider.getName(),
            .model_name = self.opts.model,
            .workspace_dir = self.workspace_dir,
            .allowed_paths = self.opts.allowed_paths,
            .has_own_autonomy = self.opts.policy != null,
            .queue_mode = .off,
            .reasoning_mode = self.opts.reasoning_mode,
            .redactor = self.opts.redactor,
            .harness_kind = .freehand,
        };
    }
    fn deinit(ptr: *anyopaque, _: std.mem.Allocator) void {
        const self: *FreehandHarness = @ptrCast(@alignCast(ptr));
        if (self.store) |*store| store.deinit();
        self.store = null;
        self.allocator.free(self.session_key);
        self.session_key = "";
        if (self.workspace_owned) self.allocator.free(self.workspace_dir);
        self.workspace_dir = "";
        self.workspace_owned = false;
    }
};

const MockProvider = struct {
    responses: []const Response,
    calls: usize = 0,
    fail_next: bool = false,
    /// Anything but null makes the next `fail_count` calls fail with this
    /// error (simulates an API-side transcript rejection after an edit).
    fail_error: ?anyerror = null,
    fail_count: usize = 0,
    fail_detail: []const u8 = "status=400 message=invalid request",
    requests: [8][32768]u8 = undefined,
    request_lens: [8]usize = [_]usize{0} ** 8,
    const Response = struct {
        text: []const u8 = "",
        calls: []const providers.ToolCall = &.{},
        usage: providers.TokenUsage = .{},
    };
    const vtable = providers.Provider.VTable{
        .chatWithSystem = chatWithSystem,
        .chat = chat,
        .supportsNativeTools = supportsNativeTools,
        .getName = getName,
        .deinit = deinitFn,
    };
    fn provider(self: *MockProvider) providers.Provider {
        return .{ .ptr = @ptrCast(self), .vtable = &vtable };
    }
    fn chatWithSystem(_: *anyopaque, allocator: std.mem.Allocator, _: ?[]const u8, message: []const u8, _: []const u8, _: f64) anyerror![]const u8 {
        return allocator.dupe(u8, message);
    }
    fn chat(ptr: *anyopaque, allocator: std.mem.Allocator, req: providers.ChatRequest, _: []const u8, _: f64) anyerror!providers.ChatResponse {
        const self: *MockProvider = @ptrCast(@alignCast(ptr));
        const index = self.calls;
        self.calls += 1;
        if (index < self.requests.len) {
            var used: usize = 0;
            for (req.messages) |message| {
                const line = try std.fmt.allocPrint(allocator, "{s}:{s}\n", .{ @tagName(message.role), message.content });
                defer allocator.free(line);
                if (used >= self.requests[index].len) break;
                const n = @min(line.len, self.requests[index].len - used);
                @memcpy(self.requests[index][used..][0..n], line[0..n]);
                used += n;
            }
            self.request_lens[index] = used;
        }
        const forced: ?anyerror = if (self.fail_error) |err| err else if (self.fail_next) error.ProviderRejected else null;
        if (forced) |err| {
            if (self.fail_error != null) self.fail_count -|= 1;
            if (self.fail_count == 0) self.fail_error = null;
            self.fail_next = false;
            providers.setLastApiErrorDetail("mock", self.fail_detail);
            return err;
        }
        const response = if (index < self.responses.len) self.responses[index] else self.responses[self.responses.len - 1];
        const calls = try allocator.alloc(providers.ToolCall, response.calls.len);
        for (response.calls, 0..) |call, i| calls[i] = .{
            .id = try allocator.dupe(u8, call.id),
            .name = try allocator.dupe(u8, call.name),
            .arguments = try allocator.dupe(u8, call.arguments),
        };
        return .{ .content = try allocator.dupe(u8, response.text), .tool_calls = calls, .usage = response.usage };
    }
    fn supportsNativeTools(_: *anyopaque) bool {
        return true;
    }
    fn getName(_: *anyopaque) []const u8 {
        return "mock";
    }
    fn deinitFn(_: *anyopaque) void {}
    fn request(self: *const MockProvider, index: usize) []const u8 {
        return self.requests[index][0..self.request_lens[index]];
    }
};

fn testRoot(tmp: *std.testing.TmpDir) ![]u8 {
    return compat.fs.Dir.wrap(tmp.dir).realpathAlloc(std.testing.allocator, ".");
}

test "freehand completes a text turn and appends a meter line" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer std.testing.allocator.free(root);
    var mock = MockProvider{ .responses = &.{.{ .text = "done" }} };
    var engine = FreehandHarness.init(std.testing.allocator, .{ .provider = mock.provider(), .data_root = root, .model = "test-model", .context_window = 1000 });
    defer engine.harness().deinit(std.testing.allocator);
    const result = try engine.harness().runTurn(.{ .user_message = "hello", .session_key = "session", .workspace_dir = root });
    defer std.testing.allocator.free(result.reply);
    try std.testing.expectEqualStrings("done", result.reply);
    try std.testing.expectEqual(port.EndReason.completed, result.end_reason);
    try std.testing.expectEqual(config_types.HarnessKind.freehand, engine.harness().info().harness_kind);
    const disk = try fs_compat.readFileAlloc(compat.fs.cwd(), std.testing.allocator, engine.store.?.transcript_path, transcript.MAX_TRANSCRIPT_BYTES);
    defer std.testing.allocator.free(disk);
    try std.testing.expect(std.mem.indexOf(u8, disk, "[harness] turn 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.request(0), "hello") != null);
}

test "freehand runs bash in a tool loop" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer std.testing.allocator.free(root);
    var mock = MockProvider{ .responses = &.{
        .{ .calls = &.{.{ .id = "call-1", .name = "bash", .arguments = "{\"command\":\"printf ok\",\"description\":\"Print ok\"}" }} },
        .{ .text = "finished" },
    } };
    var engine = FreehandHarness.init(std.testing.allocator, .{ .provider = mock.provider(), .data_root = root, .model = "test-model" });
    defer engine.harness().deinit(std.testing.allocator);
    const result = try engine.harness().runTurn(.{ .user_message = "run", .session_key = "session", .workspace_dir = root });
    defer std.testing.allocator.free(result.reply);
    try std.testing.expectEqualStrings("finished", result.reply);
    try std.testing.expectEqual(@as(usize, 2), mock.calls);
    try std.testing.expect(std.mem.indexOf(u8, mock.request(1), "printf ok") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.request(1), "[exit 0,") != null);
}

test "freehand adopts a transcript edited by bash mid-turn" {
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer std.testing.allocator.free(root);
    var calls = [_]providers.ToolCall{.{ .id = "call-1", .name = "bash", .arguments = "{}" }};
    var responses = [_]MockProvider.Response{
        .{ .calls = &calls },
        .{ .text = "finished" },
    };
    var mock = MockProvider{ .responses = &responses };
    var engine = FreehandHarness.init(std.testing.allocator, .{ .provider = mock.provider(), .data_root = root, .model = "test-model" });
    defer engine.harness().deinit(std.testing.allocator);
    try engine.ensureStore("session");
    const edited = "{\"items\":[{\"role\":\"user\",\"content\":\"edited-by-bash\"}]}";
    const command = try std.fmt.allocPrint(std.testing.allocator, "printf '%s' '{s}' > {s}", .{ edited, engine.store.?.transcript_path });
    defer std.testing.allocator.free(command);
    const arguments = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .command = command, .description = "Edit transcript" }, .{});
    defer std.testing.allocator.free(arguments);
    calls[0].arguments = arguments;
    mock.responses = &responses;
    const result = try engine.harness().runTurn(.{ .user_message = "run", .session_key = "session", .workspace_dir = root });
    defer std.testing.allocator.free(result.reply);
    try std.testing.expect(std.mem.indexOf(u8, mock.request(1), "edited-by-bash") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.request(1), "loaded your edited transcript") != null);
}

test "freehand invalid transcript edit is rejected with a harness note" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer std.testing.allocator.free(root);
    var mock = MockProvider{ .responses = &.{.{ .text = "finished" }} };
    var engine = FreehandHarness.init(std.testing.allocator, .{ .provider = mock.provider(), .data_root = root, .model = "test-model" });
    defer engine.harness().deinit(std.testing.allocator);
    try engine.ensureStore("session");
    try fs_compat.writeFileAtomicSecure(engine.store.?.transcript_path, "{\"items\":[{\"role\":\"system\",\"content\":\"bad\"}]}");
    const result = try engine.harness().runTurn(.{ .user_message = "second", .session_key = "session", .workspace_dir = root });
    defer std.testing.allocator.free(result.reply);
    try std.testing.expect(std.mem.indexOf(u8, mock.request(0), "rejected") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.request(0), "bad") == null);
}

test "freehand reverts an API-rejected edit and retries once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer std.testing.allocator.free(root);
    var mock = MockProvider{ .responses = &.{.{ .text = "finished" }} };
    var engine = FreehandHarness.init(std.testing.allocator, .{ .provider = mock.provider(), .data_root = root, .model = "test-model" });
    defer engine.harness().deinit(std.testing.allocator);
    const setup = try engine.harness().runTurn(.{ .user_message = "accepted", .session_key = "session", .workspace_dir = root });
    defer std.testing.allocator.free(setup.reply);
    try fs_compat.writeFileAtomicSecure(engine.store.?.transcript_path, "{\"items\":[{\"role\":\"user\",\"content\":\"edited\"}]}");
    mock.calls = 0;
    mock.fail_next = true;
    const result = try engine.harness().runTurn(.{ .user_message = "second", .session_key = "session", .workspace_dir = root });
    defer std.testing.allocator.free(result.reply);
    try std.testing.expectEqualStrings("finished", result.reply);
    try std.testing.expectEqual(@as(usize, 2), mock.calls);
    try std.testing.expect(std.mem.indexOf(u8, mock.request(1), "last accepted transcript was restored") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.request(1), "accepted") != null);
}

test "freehand read_only policy blocks bash during a turn" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer std.testing.allocator.free(root);
    var mock = MockProvider{ .responses = &.{
        .{ .calls = &.{.{ .id = "call-1", .name = "bash", .arguments = "{\"command\":\"echo never\",\"description\":\"Print text\"}" }} },
        .{ .text = "blocked" },
    } };
    var policy = SecurityPolicy{ .autonomy = .read_only };
    var engine = FreehandHarness.init(std.testing.allocator, .{ .provider = mock.provider(), .data_root = root, .model = "test-model", .policy = &policy });
    defer engine.harness().deinit(std.testing.allocator);
    const result = try engine.harness().runTurn(.{ .user_message = "run", .session_key = "session", .workspace_dir = root });
    defer std.testing.allocator.free(result.reply);
    try std.testing.expect(std.mem.indexOf(u8, mock.request(1), "read-only") != null);
}

test "freehand interrupt stops before a tool executes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer std.testing.allocator.free(root);
    var mock = MockProvider{ .responses = &.{.{ .calls = &.{.{ .id = "call-1", .name = "bash", .arguments = "{\"command\":\"touch marker\",\"description\":\"Create marker\"}" }} }} };
    var engine = FreehandHarness.init(std.testing.allocator, .{ .provider = mock.provider(), .data_root = root, .model = "test-model" });
    defer engine.harness().deinit(std.testing.allocator);
    engine.harness().requestInterrupt();
    const result = try engine.harness().runTurn(.{ .user_message = "run", .session_key = "session", .workspace_dir = root });
    defer std.testing.allocator.free(result.reply);
    try std.testing.expectEqual(port.EndReason.interrupted, result.end_reason);
    try std.testing.expectEqual(@as(usize, 0), mock.calls);
    const marker = try std.fs.path.join(std.testing.allocator, &.{ root, "marker" });
    defer std.testing.allocator.free(marker);
    try std.testing.expectError(error.FileNotFound, compat.fs.accessAbsolute(marker, .{}));
}

test "freehand restore preserves disk state and reset removes it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer std.testing.allocator.free(root);
    var mock = MockProvider{ .responses = &.{.{ .text = "unused" }} };
    var engine = FreehandHarness.init(std.testing.allocator, .{ .provider = mock.provider(), .data_root = root, .model = "test-model" });
    defer engine.harness().deinit(std.testing.allocator);
    const messages = [_]@import("../../memory/root.zig").MessageEntry{
        .{ .role = "user", .content = "restored-user" },
        .{ .role = "assistant", .content = "restored-assistant" },
    };
    try engine.harness().restore(.{ .messages = &messages, .session_key = "session", .workspace_dir = root });
    try std.testing.expect(try engine.store.?.exists());
    try engine.harness().restore(.{ .messages = &.{}, .session_key = "session", .workspace_dir = root });
    try std.testing.expectEqual(@as(usize, 2), engine.store.?.items.items.len);
    try std.testing.expectEqualStrings("restored-user", engine.store.?.items.items[0].object.get("content").?.string);
    engine.harness().reset();
    try std.testing.expect(!try engine.store.?.exists());
    try std.testing.expectEqual(@as(usize, 0), engine.store.?.items.items.len);
    try std.testing.expectEqual(@as(u64, 0), engine.turn_count);
}

test "freehand converts both image data URI forms and strips them without vision" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer std.testing.allocator.free(root);
    var mock = MockProvider{ .responses = &.{.{ .text = "unused" }} };
    var engine = FreehandHarness.init(std.testing.allocator, .{ .provider = mock.provider(), .data_root = root, .model = "test-model" });
    defer engine.harness().deinit(std.testing.allocator);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, allocator, "[{\"type\":\"text\",\"text\":\"look\"},{\"type\":\"image_url\",\"image_url\":{\"url\":\"data:image/png;base64,iVBORw0KGgo=\"}},{\"type\":\"input_image\",\"image_url\":\"data:image/jpeg;base64,/9j/2Q==\"}]", .{});
    const vision = try engine.convertContent(allocator, parsed, true);
    try std.testing.expectEqual(@as(usize, 2), vision.parts.?.len);
    try std.testing.expectEqualStrings("image/png", vision.parts.?[0].image_base64.media_type);
    try std.testing.expectEqualStrings("image/jpeg", vision.parts.?[1].image_base64.media_type);
    const stripped = try engine.convertContent(allocator, parsed, false);
    try std.testing.expect(stripped.parts == null);
    try std.testing.expect(std.mem.indexOf(u8, stripped.text, "does not support vision") != null);
}

test "freehand harness kind round-trips its config string" {
    const kind = config_types.HarnessKind.fromSlice("freehand").?;
    try std.testing.expectEqual(config_types.HarnessKind.freehand, kind);
    try std.testing.expectEqualStrings("freehand", kind.toSlice());
}

test "freehand hides cost for a model without a known price" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer std.testing.allocator.free(root);
    var mock = MockProvider{ .responses = &.{.{ .text = "done", .usage = .{ .prompt_tokens = 10, .completion_tokens = 5 } }} };
    var engine = FreehandHarness.init(std.testing.allocator, .{ .provider = mock.provider(), .data_root = root, .model = "test-model" });
    defer engine.harness().deinit(std.testing.allocator);
    const result = try engine.harness().runTurn(.{ .user_message = "hello", .session_key = "session", .workspace_dir = root });
    defer std.testing.allocator.free(result.reply);
    const disk = try fs_compat.readFileAlloc(compat.fs.cwd(), std.testing.allocator, engine.store.?.transcript_path, transcript.MAX_TRANSCRIPT_BYTES);
    defer std.testing.allocator.free(disk);
    try std.testing.expect(std.mem.indexOf(u8, disk, "[harness] turn 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, disk, "$") == null);
}

test "freehand reports cost for a priced model" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer std.testing.allocator.free(root);
    var mock = MockProvider{ .responses = &.{.{ .text = "done", .usage = .{ .prompt_tokens = 1_000_000, .completion_tokens = 0 } }} };
    var engine = FreehandHarness.init(std.testing.allocator, .{ .provider = mock.provider(), .data_root = root, .model = "claude-3-haiku" });
    defer engine.harness().deinit(std.testing.allocator);
    const result = try engine.harness().runTurn(.{ .user_message = "hello", .session_key = "session", .workspace_dir = root });
    defer std.testing.allocator.free(result.reply);
    const disk = try fs_compat.readFileAlloc(compat.fs.cwd(), std.testing.allocator, engine.store.?.transcript_path, transcript.MAX_TRANSCRIPT_BYTES);
    defer std.testing.allocator.free(disk);
    try std.testing.expect(std.mem.indexOf(u8, disk, "$0.25") != null);
}

test "freehand a second rejected edit does not overwrite last_good" {
    // Regression: after the first revert the edited items became last_good, so a
    // rejection of the next edit restored the rejected conversation.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer std.testing.allocator.free(root);
    var mock = MockProvider{ .responses = &.{ .{ .text = "first" }, .{ .text = "second" } } };
    var engine = FreehandHarness.init(std.testing.allocator, .{ .provider = mock.provider(), .data_root = root, .model = "test-model" });
    defer engine.harness().deinit(std.testing.allocator);
    const setup = try engine.harness().runTurn(.{ .user_message = "seed", .session_key = "session", .workspace_dir = root });
    defer std.testing.allocator.free(setup.reply);

    mock.fail_error = error.ApiError;
    mock.fail_count = 2;
    const path = engine.store.?.transcript_path;
    const bad_edit = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .items = &.{.{ .role = "user", .content = "bad-edit" }} }, .{});
    defer std.testing.allocator.free(bad_edit);
    try fs_compat.writeFileAtomicSecure(path, bad_edit);
    try std.testing.expectError(error.ApiError, engine.harness().runTurn(.{ .user_message = "second", .session_key = "session", .workspace_dir = root }));
    try std.testing.expect(!engine.store.?.edited_pending);

    const worse_edit = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .items = &.{.{ .role = "user", .content = "worse-edit" }} }, .{});
    defer std.testing.allocator.free(worse_edit);
    try fs_compat.writeFileAtomicSecure(path, worse_edit);
    mock.fail_error = error.ApiError;
    mock.fail_count = 2;
    try std.testing.expectError(error.ApiError, engine.harness().runTurn(.{ .user_message = "third", .session_key = "session", .workspace_dir = root }));
    const good = try fs_compat.readFileAlloc(compat.fs.cwd(), std.testing.allocator, engine.store.?.last_good_path, transcript.MAX_TRANSCRIPT_BYTES);
    defer std.testing.allocator.free(good);
    try std.testing.expect(std.mem.indexOf(u8, good, "seed") != null);
    try std.testing.expect(std.mem.indexOf(u8, good, "bad-edit") == null);
}

test "freehand repairs invalid UTF-8 tool output before the provider call" {
    // Regression: a tool result cut mid-codepoint was sent verbatim, and strict
    // providers reject the whole request on invalid UTF-8.
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer std.testing.allocator.free(root);
    var mock = MockProvider{ .responses = &.{
        .{ .calls = &.{.{ .id = "call-1", .name = "bash", .arguments = "{\"command\":\"printf '\\\\344\\\\270'\",\"description\":\"Print a cut codepoint\"}" }} },
        .{ .text = "finished" },
    } };
    var engine = FreehandHarness.init(std.testing.allocator, .{ .provider = mock.provider(), .data_root = root, .model = "test-model" });
    defer engine.harness().deinit(std.testing.allocator);
    const result = try engine.harness().runTurn(.{ .user_message = "run", .session_key = "session", .workspace_dir = root });
    defer std.testing.allocator.free(result.reply);
    try std.testing.expect(std.unicode.utf8ValidateSlice(mock.request(1)));
    try std.testing.expect(std.mem.indexOf(u8, mock.request(1), "\u{FFFD}") != null);
}

test "freehand restore owns a borrowed workspace string" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer std.testing.allocator.free(root);
    const other = try std.fs.path.join(std.testing.allocator, &.{ root, "other" });
    defer std.testing.allocator.free(other);
    try fs_compat.makePath(other);
    var mock = MockProvider{ .responses = &.{.{ .text = "unused" }} };
    var engine = FreehandHarness.init(std.testing.allocator, .{ .provider = mock.provider(), .data_root = root, .model = "test-model" });
    defer engine.harness().deinit(std.testing.allocator);
    {
        const borrowed = try std.testing.allocator.dupe(u8, other);
        defer std.testing.allocator.free(borrowed);
        try engine.harness().restore(.{ .messages = &.{}, .session_key = "session", .workspace_dir = borrowed });
    }
    try std.testing.expect(engine.workspace_owned);
    try std.testing.expectEqualStrings(other, engine.workspace_dir);
}

test "freehand keeps an edit through a rate limit instead of reverting it" {
    // Regression: any provider failure restored last_good, so a 429 threw away
    // the model's context edit for a cause the edit had nothing to do with.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer std.testing.allocator.free(root);
    var mock = MockProvider{ .responses = &.{.{ .text = "first" }}, .fail_detail = "status=429 message=rate limited" };
    var engine = FreehandHarness.init(std.testing.allocator, .{ .provider = mock.provider(), .data_root = root, .model = "test-model" });
    defer engine.harness().deinit(std.testing.allocator);
    const setup = try engine.harness().runTurn(.{ .user_message = "seed", .session_key = "session", .workspace_dir = root });
    defer std.testing.allocator.free(setup.reply);

    const edit = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .items = &.{.{ .role = "user", .content = "kept-edit" }} }, .{});
    defer std.testing.allocator.free(edit);
    try fs_compat.writeFileAtomicSecure(engine.store.?.transcript_path, edit);
    mock.fail_error = error.RateLimited;
    mock.fail_count = 1;
    try std.testing.expectError(error.RateLimited, engine.harness().runTurn(.{ .user_message = "second", .session_key = "session", .workspace_dir = root }));
    try std.testing.expect(engine.store.?.edited_pending);
    try std.testing.expectEqualStrings("kept-edit", engine.store.?.items.items[0].object.get("content").?.string);
}

test "freehand reverts an edit when the API reports an unpaired tool result" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer std.testing.allocator.free(root);
    var mock = MockProvider{ .responses = &.{.{ .text = "first" }}, .fail_detail = "status=400 message=No tool call found for function call output with call_id orphan." };
    var engine = FreehandHarness.init(std.testing.allocator, .{ .provider = mock.provider(), .data_root = root, .model = "test-model" });
    defer engine.harness().deinit(std.testing.allocator);
    const setup = try engine.harness().runTurn(.{ .user_message = "seed", .session_key = "session", .workspace_dir = root });
    defer std.testing.allocator.free(setup.reply);

    const edit = try std.json.Stringify.valueAlloc(std.testing.allocator, .{ .items = &.{.{ .role = "user", .content = "seed" }} }, .{});
    defer std.testing.allocator.free(edit);
    try fs_compat.writeFileAtomicSecure(engine.store.?.transcript_path, edit);
    mock.fail_error = error.ApiError;
    mock.fail_count = 1;
    mock.responses = &.{.{ .text = "second" }};
    mock.calls = 0;
    const result = try engine.harness().runTurn(.{ .user_message = "second", .session_key = "session", .workspace_dir = root });
    defer std.testing.allocator.free(result.reply);
    try std.testing.expectEqualStrings("second", result.reply);
    try std.testing.expect(std.mem.indexOf(u8, mock.request(1), "last accepted transcript was restored") != null);
}

test "freehand completes parallel tool calls in a tool loop" {
    // Regression: the loop appended one tool result per iteration, so two calls
    // in one response left the second tool_call without a result, which strict
    // providers reject on the next request.
    if (comptime builtin.os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer std.testing.allocator.free(root);
    const calls = [_]providers.ToolCall{
        .{ .id = "call-1", .name = "bash", .arguments = "{\"command\":\"printf one\",\"description\":\"Print one\"}" },
        .{ .id = "call-2", .name = "bash", .arguments = "{\"command\":\"printf two\",\"description\":\"Print two\"}" },
    };
    var responses = [_]MockProvider.Response{
        .{ .calls = &calls },
        .{ .text = "finished" },
    };
    var mock = MockProvider{ .responses = &responses };
    var engine = FreehandHarness.init(std.testing.allocator, .{ .provider = mock.provider(), .data_root = root, .model = "test-model" });
    defer engine.harness().deinit(std.testing.allocator);
    const result = try engine.harness().runTurn(.{ .user_message = "run", .session_key = "session", .workspace_dir = root });
    defer std.testing.allocator.free(result.reply);
    try std.testing.expectEqualStrings("finished", result.reply);
    try std.testing.expect(std.mem.indexOf(u8, mock.request(1), "one") != null);
    try std.testing.expect(std.mem.indexOf(u8, mock.request(1), "two") != null);
}

test "freehand nudges once after an empty reply" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer std.testing.allocator.free(root);
    var mock = MockProvider{ .responses = &.{ .{ .text = " \n" }, .{ .text = "done" } } };
    var engine = FreehandHarness.init(std.testing.allocator, .{ .provider = mock.provider(), .data_root = root, .model = "test-model" });
    defer engine.harness().deinit(std.testing.allocator);
    const result = try engine.harness().runTurn(.{ .user_message = "hello", .session_key = "session", .workspace_dir = root });
    defer std.testing.allocator.free(result.reply);
    try std.testing.expectEqualStrings("done", result.reply);
    try std.testing.expect(std.mem.indexOf(u8, mock.request(1), empty_reply_note) != null);
}

test "freehand fails a turn that stays empty after the nudge" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try testRoot(&tmp);
    defer std.testing.allocator.free(root);
    var mock = MockProvider{ .responses = &.{.{ .text = "" }} };
    var engine = FreehandHarness.init(std.testing.allocator, .{ .provider = mock.provider(), .data_root = root, .model = "test-model" });
    defer engine.harness().deinit(std.testing.allocator);
    try std.testing.expectError(error.NoResponseContent, engine.harness().runTurn(.{ .user_message = "hello", .session_key = "session", .workspace_dir = root }));
    try std.testing.expectEqual(@as(usize, 2), mock.calls);
}
