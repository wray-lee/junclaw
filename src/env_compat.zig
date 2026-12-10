//! Shared JUNCLAW_* (primary) / NULLCLAW_* (legacy) environment lookup.
//! Depends only on `std` and `compat` so every module can use it without
//! creating import cycles. An empty-string value counts as "set": only
//! `error.EnvironmentVariableNotFound` falls through to the next name.

const std = @import("std");
const builtin = @import("builtin");
const compat = @import("compat");

fn lookup(allocator: std.mem.Allocator, name: []const u8) !?[]u8 {
    return compat.process.getEnvVarOwned(allocator, name) catch |err| switch (err) {
        error.EnvironmentVariableNotFound => null,
        else => return err,
    };
}

/// Return the value of `primary` when it is set (even when empty), otherwise
/// the value of `legacy` when it is set, otherwise null.
/// Caller owns the returned slice.
pub fn getEnvVarOwned(
    allocator: std.mem.Allocator,
    primary: []const u8,
    legacy: []const u8,
) !?[]u8 {
    if (try lookup(allocator, primary)) |value| return value;
    return lookup(allocator, legacy);
}

/// Return the value of the first set candidate (even when empty), in order.
/// Caller owns the returned slice.
pub fn getEnvVarFromCandidates(
    allocator: std.mem.Allocator,
    names: []const []const u8,
) !?[]u8 {
    for (names) |name| {
        if (try lookup(allocator, name)) |value| return value;
    }
    return null;
}

// ── Tests ────────────────────────────────────────────────────────

const test_primary = "JUNCLAW_ENVCOMPAT_TEST_PRIMARY";
const test_legacy = "NULLCLAW_ENVCOMPAT_TEST_LEGACY";
const test_third = "JUNCLAW_ENVCOMPAT_TEST_THIRD";

fn saveTestEnv(allocator: std.mem.Allocator, name: []const u8) !?[]u8 {
    return lookup(allocator, name);
}

fn setTestEnv(allocator: std.mem.Allocator, name: []const u8, value: ?[]const u8) !void {
    const c = @cImport({
        @cInclude("stdlib.h");
    });
    const name_z = try allocator.dupeZ(u8, name);
    defer allocator.free(name_z);
    if (value) |v| {
        const value_z = try allocator.dupeZ(u8, v);
        defer allocator.free(value_z);
        try std.testing.expectEqual(@as(c_int, 0), c.setenv(name_z.ptr, value_z.ptr, 1));
    } else {
        _ = c.unsetenv(name_z.ptr);
    }
}

fn restoreTestEnv(allocator: std.mem.Allocator, name: []const u8, previous: ?[]u8) void {
    setTestEnv(allocator, name, previous) catch {};
    if (previous) |v| allocator.free(v);
}

test "getEnvVarOwned falls back to legacy when only legacy is set" {
    // Regression: NULLCLAW_* deployments must keep working after the rename.
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const prev_primary = try saveTestEnv(allocator, test_primary);
    defer restoreTestEnv(allocator, test_primary, prev_primary);
    const prev_legacy = try saveTestEnv(allocator, test_legacy);
    defer restoreTestEnv(allocator, test_legacy, prev_legacy);

    try setTestEnv(allocator, test_primary, null);
    try setTestEnv(allocator, test_legacy, "legacy-value");

    const value = (try getEnvVarOwned(allocator, test_primary, test_legacy)).?;
    defer allocator.free(value);
    try std.testing.expectEqualStrings("legacy-value", value);
}

test "getEnvVarOwned returns primary when only primary is set" {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const prev_primary = try saveTestEnv(allocator, test_primary);
    defer restoreTestEnv(allocator, test_primary, prev_primary);
    const prev_legacy = try saveTestEnv(allocator, test_legacy);
    defer restoreTestEnv(allocator, test_legacy, prev_legacy);

    try setTestEnv(allocator, test_primary, "primary-value");
    try setTestEnv(allocator, test_legacy, null);

    const value = (try getEnvVarOwned(allocator, test_primary, test_legacy)).?;
    defer allocator.free(value);
    try std.testing.expectEqualStrings("primary-value", value);
}

test "getEnvVarOwned prefers primary when both are set" {
    // Regression: JUNCLAW_* must win over NULLCLAW_* when both are exported
    // (Dockerfiles write both names during the transition).
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const prev_primary = try saveTestEnv(allocator, test_primary);
    defer restoreTestEnv(allocator, test_primary, prev_primary);
    const prev_legacy = try saveTestEnv(allocator, test_legacy);
    defer restoreTestEnv(allocator, test_legacy, prev_legacy);

    try setTestEnv(allocator, test_primary, "primary-value");
    try setTestEnv(allocator, test_legacy, "legacy-value");

    const value = (try getEnvVarOwned(allocator, test_primary, test_legacy)).?;
    defer allocator.free(value);
    try std.testing.expectEqualStrings("primary-value", value);
}

test "getEnvVarOwned treats empty primary as set" {
    // Regression: an empty JUNCLAW_* value must not fall through to the legacy
    // name; shell-style empty-skipping would silently change test behaviour.
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const prev_primary = try saveTestEnv(allocator, test_primary);
    defer restoreTestEnv(allocator, test_primary, prev_primary);
    const prev_legacy = try saveTestEnv(allocator, test_legacy);
    defer restoreTestEnv(allocator, test_legacy, prev_legacy);

    try setTestEnv(allocator, test_primary, "");
    try setTestEnv(allocator, test_legacy, "legacy-value");

    const value = (try getEnvVarOwned(allocator, test_primary, test_legacy)).?;
    defer allocator.free(value);
    try std.testing.expectEqualStrings("", value);
}

test "getEnvVarOwned returns null when neither is set" {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const prev_primary = try saveTestEnv(allocator, test_primary);
    defer restoreTestEnv(allocator, test_primary, prev_primary);
    const prev_legacy = try saveTestEnv(allocator, test_legacy);
    defer restoreTestEnv(allocator, test_legacy, prev_legacy);

    try setTestEnv(allocator, test_primary, null);
    try setTestEnv(allocator, test_legacy, null);

    const value = try getEnvVarOwned(allocator, test_primary, test_legacy);
    defer if (value) |v| allocator.free(v);
    try std.testing.expect(value == null);
}

test "getEnvVarFromCandidates returns the first set candidate" {
    // Regression: candidate chains (for example web-token lookup) must keep
    // their documented order, with empty values counting as set.
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const prev_primary = try saveTestEnv(allocator, test_primary);
    defer restoreTestEnv(allocator, test_primary, prev_primary);
    const prev_legacy = try saveTestEnv(allocator, test_legacy);
    defer restoreTestEnv(allocator, test_legacy, prev_legacy);
    const prev_third = try saveTestEnv(allocator, test_third);
    defer restoreTestEnv(allocator, test_third, prev_third);

    try setTestEnv(allocator, test_primary, null);
    try setTestEnv(allocator, test_legacy, "legacy-value");
    try setTestEnv(allocator, test_third, "third-value");

    const value = (try getEnvVarFromCandidates(allocator, &.{ test_primary, test_legacy, test_third })).?;
    defer allocator.free(value);
    try std.testing.expectEqualStrings("legacy-value", value);

    try setTestEnv(allocator, test_primary, "");
    const empty = (try getEnvVarFromCandidates(allocator, &.{ test_primary, test_legacy, test_third })).?;
    defer allocator.free(empty);
    try std.testing.expectEqualStrings("", empty);

    try setTestEnv(allocator, test_primary, null);
    try setTestEnv(allocator, test_legacy, null);
    try setTestEnv(allocator, test_third, null);
    const none = try getEnvVarFromCandidates(allocator, &.{ test_primary, test_legacy, test_third });
    defer if (none) |v| allocator.free(v);
    try std.testing.expect(none == null);
}
