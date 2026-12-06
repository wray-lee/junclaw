//! Verbatim minimal prompt from Microsoft FreeHand (MIT).
//!
//! Source: https://github.com/microsoft/FreeHand
//! Commit: 6ed06e78e80c25727c344d4e1a8a88b7a30c3b26
//! File: src/freehand/prompt.md (the Git blob is LF-terminated and 1152 bytes).

const std = @import("std");

/// Upstream Git blob, not the CRLF working-tree checkout.
pub const template =
    \\You are a coding agent. You run inside a minimal framework: one loop that sends this conversation to you, executes the tools you call, and appends their results. Nothing else is decided for you. How you approach the task, how you use your context, and so on are all yours to manage. We do not restrict how you complete the task; your goal is to complete it as efficiently and accurately as possible, giving it your best effort.
    \\
    \\Tool: bash.
    \\
    \\Your editable context is stored in {transcript_path}. The framework writes it after every turn. You can edit it to remove, shorten or reorganize anything; if the file changes, your version is what gets sent next. Good context management should reduce overhead and remove irrelevant information from the context so you can stay more focused and do better work. To view an image, add it as {image_part} to {transcript_path}; you will see it on the next turn.
    \\
    \\After each turn the framework appends one line with the turn number, the current context size, tokens and cost so far, and elapsed time. When the task is done, reply without calling a tool: that reply ends the task, so say what was produced and where.
    \\
;

pub const default_image_part = "{\"type\":\"input_image\",\"image_url\":\"data:<mime>;base64,...\"}";

pub fn render(allocator: std.mem.Allocator, transcript_path: []const u8, image_part: []const u8) ![]u8 {
    const with_path = try replace(allocator, template, "{transcript_path}", transcript_path);
    defer allocator.free(with_path);
    return replace(allocator, with_path, "{image_part}", image_part);
}

fn replace(allocator: std.mem.Allocator, input: []const u8, needle: []const u8, replacement: []const u8) ![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(allocator);
    var rest = input;
    while (std.mem.indexOf(u8, rest, needle)) |at| {
        try out.appendSlice(allocator, rest[0..at]);
        try out.appendSlice(allocator, replacement);
        rest = rest[at + needle.len ..];
    }
    try out.appendSlice(allocator, rest);
    return out.toOwnedSlice(allocator);
}

test "prompt pins the upstream 1152-byte Git blob" {
    try std.testing.expectEqual(@as(usize, 1152), template.len);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(template, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    try std.testing.expectEqualStrings("aea7a9a804c2c1fa32fc42b90b36dd4cc49cc320afddf1f8ea624766e010802c", &hex);
}

test "prompt renders transcript and image placeholders" {
    const allocator = std.testing.allocator;
    const rendered = try render(allocator, "/work/session/transcript.json", "an image_url part");
    defer allocator.free(rendered);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "{transcript_path}") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "{image_part}") == null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "/work/session/transcript.json") != null);
    try std.testing.expect(std.mem.indexOf(u8, rendered, "an image_url part") != null);
}
