const std = @import("std");

pub const Stats = struct {
    turn: u64,
    last_context_tokens: u64,
    input_tokens: u64,
    cached_tokens: u64 = 0,
    output_tokens: u64,
    context_window: ?u64 = null,
    /// Null hides cost, matching upstream when pricing is unknown.
    cost_usd: ?f64 = null,
    started_ms: i64,
    now_ms: i64,
};

pub fn format(allocator: std.mem.Allocator, stats: Stats) ![]u8 {
    var context_buf: [32]u8 = undefined;
    var window_buf: [32]u8 = undefined;
    var input_buf: [32]u8 = undefined;
    var cached_buf: [32]u8 = undefined;
    var output_buf: [32]u8 = undefined;
    const context = grouped(&context_buf, stats.last_context_tokens);
    const window = if (stats.context_window) |value| grouped(&window_buf, value) else "";
    const input = grouped(&input_buf, stats.input_tokens);
    const cached = grouped(&cached_buf, stats.cached_tokens);
    const output = grouped(&output_buf, stats.output_tokens);
    const elapsed_minutes = @as(f64, @floatFromInt(@max(0, stats.now_ms - stats.started_ms))) / 60_000.0;
    const separator: []const u8 = if (stats.context_window != null) " / " else "";
    if (stats.cost_usd) |cost| {
        return std.fmt.allocPrint(
            allocator,
            "[harness] turn {d} | context {s}{s}{s} tokens | total in {s} (cached {s}) out {s} | ${d:.2} | {d:.1} min elapsed",
            .{ stats.turn, context, separator, window, input, cached, output, cost, elapsed_minutes },
        );
    }
    return std.fmt.allocPrint(
        allocator,
        "[harness] turn {d} | context {s}{s}{s} tokens | total in {s} (cached {s}) out {s} | {d:.1} min elapsed",
        .{ stats.turn, context, separator, window, input, cached, output, elapsed_minutes },
    );
}

fn grouped(buf: []u8, value: u64) []const u8 {
    const decimal = std.fmt.bufPrint(buf, "{d}", .{value}) catch unreachable;
    if (decimal.len <= 3) return decimal;
    const commas = (decimal.len - 1) / 3;
    const total = decimal.len + commas;
    var out = total;
    var src = decimal.len;
    var group: usize = 0;
    while (out > 0) {
        out -= 1;
        if (group == 3) {
            buf[out] = ',';
            group = 0;
        } else {
            src -= 1;
            buf[out] = decimal[src];
            group += 1;
        }
    }
    return buf[0..total];
}

test "meter groups tokens and omits unknown cost" {
    const allocator = std.testing.allocator;
    const line = try format(allocator, .{
        .turn = 12,
        .last_context_tokens = 1234567,
        .input_tokens = 2345678,
        .cached_tokens = 1234,
        .output_tokens = 56789,
        .started_ms = 1_000_000,
        .now_ms = 1_090_000,
    });
    defer allocator.free(line);
    try std.testing.expectEqualStrings("[harness] turn 12 | context 1,234,567 tokens | total in 2,345,678 (cached 1,234) out 56,789 | 1.5 min elapsed", line);
}

test "meter includes context window and cost" {
    const allocator = std.testing.allocator;
    const line = try format(allocator, .{
        .turn = 1,
        .last_context_tokens = 1000,
        .input_tokens = 1000,
        .output_tokens = 25,
        .context_window = 200000,
        .cost_usd = 1.25,
        .started_ms = 0,
        .now_ms = 30_000,
    });
    defer allocator.free(line);
    try std.testing.expectEqualStrings("[harness] turn 1 | context 1,000 / 200,000 tokens | total in 1,000 (cached 0) out 25 | $1.25 | 0.5 min elapsed", line);
}

test "meter clamps a backwards injected clock" {
    const allocator = std.testing.allocator;
    const line = try format(allocator, .{
        .turn = 1,
        .last_context_tokens = 0,
        .input_tokens = 0,
        .output_tokens = 0,
        .started_ms = 100,
        .now_ms = 50,
    });
    defer allocator.free(line);
    try std.testing.expect(std.mem.endsWith(u8, line, "0.0 min elapsed"));
}
