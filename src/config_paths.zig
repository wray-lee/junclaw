const std = @import("std");
const builtin = @import("builtin");
const std_compat = @import("compat");
const platform = @import("platform.zig");
const env_compat = @import("env_compat.zig");

pub const junclaw_config_dir_name = ".junclaw";
pub const nullclaw_config_dir_name = ".nullclaw";
pub const junclaw_history_name = ".junclaw_history";
pub const nullclaw_history_name = ".nullclaw_history";

fn pathExists(path: []const u8) bool {
    std_compat.fs.accessAbsolute(path, .{}) catch return false;
    return true;
}

/// Pure config-dir selection: an explicit home override wins; otherwise an
/// existing `~/.junclaw` wins over an existing `~/.nullclaw`, and when
/// neither exists the new `~/.junclaw` is returned. Nothing is created,
/// copied, or deleted here.
pub fn defaultConfigDirFromInputs(
    allocator: std.mem.Allocator,
    config_home: ?[]const u8,
    home_dir: ?[]const u8,
    junclaw_exists: bool,
    nullclaw_exists: bool,
) ![]u8 {
    if (config_home) |dir| return allocator.dupe(u8, dir);
    const home = home_dir orelse return error.HomeDirNotFound;
    const leaf: []const u8 = blk: {
        if (junclaw_exists) break :blk junclaw_config_dir_name;
        if (nullclaw_exists) break :blk nullclaw_config_dir_name;
        break :blk junclaw_config_dir_name;
    };
    return std_compat.fs.path.join(allocator, &.{ home, leaf });
}

/// Filesystem-aware variant of `defaultConfigDirFromInputs` for a known home.
pub fn defaultConfigDirForHome(
    allocator: std.mem.Allocator,
    home_dir: ?[]const u8,
) ![]u8 {
    const home = home_dir orelse return error.HomeDirNotFound;
    const junclaw_path = try std_compat.fs.path.join(allocator, &.{ home, junclaw_config_dir_name });
    defer allocator.free(junclaw_path);
    const nullclaw_path = try std_compat.fs.path.join(allocator, &.{ home, nullclaw_config_dir_name });
    defer allocator.free(nullclaw_path);
    return defaultConfigDirFromInputs(
        allocator,
        null,
        home,
        pathExists(junclaw_path),
        pathExists(nullclaw_path),
    );
}

pub fn defaultConfigDir(allocator: std.mem.Allocator) ![]u8 {
    if (try env_compat.getEnvVarOwned(allocator, "JUNCLAW_HOME", "NULLCLAW_HOME")) |dir| return dir;

    // Resolve HOME even under test: keeping this call reachable preserves the
    // function's error set (callers switch on error.HomeDirNotFound). Only its
    // *result* is discarded for tests.
    const home_dir = try platform.getHomeDir(allocator);
    defer allocator.free(home_dir);

    // Tests must never resolve the developer's real `~/.junclaw`: the suite has
    // to pass with HOME redirected or with writes to the user config directory
    // blocked (AGENTS.md §3.6 — no dependence on system state). JUNCLAW_HOME /
    // NULLCLAW_HOME above still win, so tests that exercise that override keep
    // working. Same convention as cronJsonPath's test branch.
    if (comptime builtin.is_test) return testConfigDir(allocator);

    return defaultConfigDirForHome(allocator, home_dir);
}

/// Process-wide config directory for tests, created on first use.
var test_config_dir: ?[]u8 = null;

fn testConfigDir(allocator: std.mem.Allocator) ![]u8 {
    if (test_config_dir) |dir| return allocator.dupe(u8, dir);

    const tmp = try platform.getTempDir(std.heap.page_allocator);
    defer std.heap.page_allocator.free(tmp);
    // Unique per run: a fixed name would let state left behind by a previous
    // suite (daemon state, cron store) leak into this one.
    var suffix: [4]u8 = undefined;
    std_compat.crypto.random.bytes(&suffix);
    const suffix_hex = std.fmt.bytesToHex(suffix, .lower);
    const leaf = try std.fmt.allocPrint(std.heap.page_allocator, "junclaw-test-config-{s}", .{&suffix_hex});
    defer std.heap.page_allocator.free(leaf);
    const path = try std_compat.fs.path.join(std.heap.page_allocator, &.{ tmp, leaf });
    errdefer std.heap.page_allocator.free(path);
    std_compat.fs.makeDirAbsolute(path) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    test_config_dir = path;
    return allocator.dupe(u8, path);
}

pub fn pathFromConfigDir(
    allocator: std.mem.Allocator,
    config_dir: []const u8,
    leaf_name: []const u8,
) ![]u8 {
    return std_compat.fs.path.join(allocator, &.{ config_dir, leaf_name });
}

pub fn defaultWorkspaceDirFromInputs(
    allocator: std.mem.Allocator,
    workspace_dir: ?[]const u8,
    config_dir: []const u8,
) ![]u8 {
    if (workspace_dir) |dir| return allocator.dupe(u8, dir);
    return pathFromConfigDir(allocator, config_dir, "workspace");
}

pub fn defaultWorkspaceDirFromConfigDir(
    allocator: std.mem.Allocator,
    config_dir: []const u8,
) ![]u8 {
    return defaultWorkspaceDirFromInputs(allocator, null, config_dir);
}

pub fn defaultWorkspaceDir(allocator: std.mem.Allocator) ![]u8 {
    if (try env_compat.getEnvVarOwned(allocator, "JUNCLAW_WORKSPACE", "NULLCLAW_WORKSPACE")) |dir| return dir;

    const config_dir = try defaultConfigDir(allocator);
    defer allocator.free(config_dir);
    return defaultWorkspaceDirFromConfigDir(allocator, config_dir);
}

/// Resolve the REPL history path under `home_dir` by existence: an existing
/// `~/.junclaw_history` wins, an existing `~/.nullclaw_history` keeps being
/// used, and when neither exists the new path is returned. Nothing is
/// migrated, created, or deleted.
pub fn defaultHistoryPathFromHome(
    allocator: std.mem.Allocator,
    home_dir: []const u8,
) ![]u8 {
    const junclaw_path = try std_compat.fs.path.join(allocator, &.{ home_dir, junclaw_history_name });
    defer allocator.free(junclaw_path);
    if (pathExists(junclaw_path)) return allocator.dupe(u8, junclaw_path);

    const nullclaw_path = try std_compat.fs.path.join(allocator, &.{ home_dir, nullclaw_history_name });
    defer allocator.free(nullclaw_path);
    if (pathExists(nullclaw_path)) return allocator.dupe(u8, nullclaw_path);

    return allocator.dupe(u8, junclaw_path);
}

pub fn defaultHistoryPath(allocator: std.mem.Allocator) ![]u8 {
    const home_dir = try platform.getHomeDir(allocator);
    defer allocator.free(home_dir);
    return defaultHistoryPathFromHome(allocator, home_dir);
}

// ── Tests ────────────────────────────────────────────────────────

fn saveEnvForTest(allocator: std.mem.Allocator, name: []const u8) !?[]u8 {
    return env_compat.getEnvVarFromCandidates(allocator, &.{name});
}

fn setEnvForTest(allocator: std.mem.Allocator, name: []const u8, value: ?[]const u8) !void {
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

fn restoreEnvForTest(allocator: std.mem.Allocator, name: []const u8, previous: ?[]u8) void {
    setEnvForTest(allocator, name, previous) catch {};
    if (previous) |v| allocator.free(v);
}

fn makeTmpHome(allocator: std.mem.Allocator, tmp: *std.testing.TmpDir) ![]u8 {
    return std_compat.fs.Dir.wrap(tmp.dir).realpathAlloc(allocator, ".");
}

test "defaultConfigDirFromInputs prefers JUNCLAW_HOME override" {
    // Regression: JUNCLAW_HOME must be honoured as the primary override name.
    const config_dir = try defaultConfigDirFromInputs(std.testing.allocator, "/tmp/junclaw-home", "/home/ignored", false, false);
    defer std.testing.allocator.free(config_dir);

    try std.testing.expectEqualStrings("/tmp/junclaw-home", config_dir);
}

test "defaultConfigDir uses NULLCLAW_HOME when only legacy is set" {
    // Regression: existing NULLCLAW_HOME deployments keep working.
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const prev_new = try saveEnvForTest(allocator, "JUNCLAW_HOME");
    defer restoreEnvForTest(allocator, "JUNCLAW_HOME", prev_new);
    const prev_old = try saveEnvForTest(allocator, "NULLCLAW_HOME");
    defer restoreEnvForTest(allocator, "NULLCLAW_HOME", prev_old);

    try setEnvForTest(allocator, "JUNCLAW_HOME", null);
    try setEnvForTest(allocator, "NULLCLAW_HOME", "/tmp/legacy-home");

    const dir = try defaultConfigDir(allocator);
    defer allocator.free(dir);
    try std.testing.expectEqualStrings("/tmp/legacy-home", dir);
}

test "defaultConfigDir uses JUNCLAW_HOME when only primary is set" {
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const prev_new = try saveEnvForTest(allocator, "JUNCLAW_HOME");
    defer restoreEnvForTest(allocator, "JUNCLAW_HOME", prev_new);
    const prev_old = try saveEnvForTest(allocator, "NULLCLAW_HOME");
    defer restoreEnvForTest(allocator, "NULLCLAW_HOME", prev_old);

    try setEnvForTest(allocator, "JUNCLAW_HOME", "/tmp/junclaw-home");
    try setEnvForTest(allocator, "NULLCLAW_HOME", null);

    const dir = try defaultConfigDir(allocator);
    defer allocator.free(dir);
    try std.testing.expectEqualStrings("/tmp/junclaw-home", dir);
}

test "defaultConfigDir prefers JUNCLAW_HOME over NULLCLAW_HOME" {
    // Regression: when both names are exported (transition Dockerfiles), the
    // new name must win.
    if (comptime builtin.os.tag == .windows or builtin.os.tag == .wasi) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    const prev_new = try saveEnvForTest(allocator, "JUNCLAW_HOME");
    defer restoreEnvForTest(allocator, "JUNCLAW_HOME", prev_new);
    const prev_old = try saveEnvForTest(allocator, "NULLCLAW_HOME");
    defer restoreEnvForTest(allocator, "NULLCLAW_HOME", prev_old);

    try setEnvForTest(allocator, "JUNCLAW_HOME", "/tmp/junclaw-home");
    try setEnvForTest(allocator, "NULLCLAW_HOME", "/tmp/legacy-home");

    const dir = try defaultConfigDir(allocator);
    defer allocator.free(dir);
    try std.testing.expectEqualStrings("/tmp/junclaw-home", dir);
}

test "defaultConfigDirForHome keeps existing ~/.nullclaw without creating ~/.junclaw" {
    // Regression: an existing ~/.nullclaw must keep being used; resolving it
    // must never create ~/.junclaw as a side effect.
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try makeTmpHome(allocator, &tmp);
    defer allocator.free(base);
    try std_compat.fs.Dir.wrap(tmp.dir).makeDir(".nullclaw");

    const dir = try defaultConfigDirForHome(allocator, base);
    defer allocator.free(dir);

    const expected = try std_compat.fs.path.join(allocator, &.{ base, ".nullclaw" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, dir);

    const junclaw_path = try std_compat.fs.path.join(allocator, &.{ base, ".junclaw" });
    defer allocator.free(junclaw_path);
    try std.testing.expectError(error.FileNotFound, std_compat.fs.accessAbsolute(junclaw_path, .{}));
}

test "defaultConfigDirForHome uses existing ~/.junclaw" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try makeTmpHome(allocator, &tmp);
    defer allocator.free(base);
    try std_compat.fs.Dir.wrap(tmp.dir).makeDir(".junclaw");

    const dir = try defaultConfigDirForHome(allocator, base);
    defer allocator.free(dir);

    const expected = try std_compat.fs.path.join(allocator, &.{ base, ".junclaw" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, dir);
}

test "defaultConfigDirForHome prefers ~/.junclaw when both exist" {
    // Regression: with both directories present the new one must win.
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try makeTmpHome(allocator, &tmp);
    defer allocator.free(base);
    try std_compat.fs.Dir.wrap(tmp.dir).makeDir(".junclaw");
    try std_compat.fs.Dir.wrap(tmp.dir).makeDir(".nullclaw");

    const dir = try defaultConfigDirForHome(allocator, base);
    defer allocator.free(dir);

    const expected = try std_compat.fs.path.join(allocator, &.{ base, ".junclaw" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, dir);
}

test "defaultConfigDirForHome returns ~/.junclaw when neither exists" {
    // Regression: fresh installs get the new directory name.
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try makeTmpHome(allocator, &tmp);
    defer allocator.free(base);

    const dir = try defaultConfigDirForHome(allocator, base);
    defer allocator.free(dir);

    const expected = try std_compat.fs.path.join(allocator, &.{ base, ".junclaw" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, dir);
    try std.testing.expectError(error.FileNotFound, std_compat.fs.accessAbsolute(dir, .{}));
}

test "defaultConfigDir in tests never resolves the real HOME config directory" {
    // Regression for #1029: cron/session tests wrote into the developer's real
    // `~/.junclaw`, so the suite failed whenever that directory was not
    // writable (sandboxed runners, redirected HOME).
    const allocator = std.testing.allocator;

    const ambient = try env_compat.getEnvVarFromCandidates(allocator, &.{ "JUNCLAW_HOME", "NULLCLAW_HOME" });
    defer if (ambient) |value| allocator.free(value);

    const dir = try defaultConfigDir(allocator);
    defer allocator.free(dir);

    try std.testing.expect(std.fs.path.isAbsolute(dir));

    if (ambient) |override| {
        // The documented overrides still win when set.
        try std.testing.expectEqualStrings(override, dir);
        return;
    }

    const home = try platform.getHomeDir(allocator);
    defer allocator.free(home);
    for ([_][]const u8{ junclaw_config_dir_name, nullclaw_config_dir_name }) |leaf| {
        const real_config_dir = try std_compat.fs.path.join(allocator, &.{ home, leaf });
        defer allocator.free(real_config_dir);
        try std.testing.expect(!std.mem.eql(u8, dir, real_config_dir));
    }

    // The private directory exists and opens, so writers under it succeed.
    var handle = try std_compat.fs.cwd().openDir(dir, .{});
    handle.close();
}

test "defaultConfigDirFromInputs falls back to HOME/.junclaw when neither exists" {
    const config_dir = try defaultConfigDirFromInputs(std.testing.allocator, null, "/home/alice", false, false);
    defer std.testing.allocator.free(config_dir);

    const expected = try std_compat.fs.path.join(std.testing.allocator, &.{ "/home/alice", ".junclaw" });
    defer std.testing.allocator.free(expected);

    try std.testing.expectEqualStrings(expected, config_dir);
}

test "defaultConfigDirFromInputs keeps HOME/.nullclaw when only it exists" {
    const config_dir = try defaultConfigDirFromInputs(std.testing.allocator, null, "/home/alice", false, true);
    defer std.testing.allocator.free(config_dir);

    const expected = try std_compat.fs.path.join(std.testing.allocator, &.{ "/home/alice", ".nullclaw" });
    defer std.testing.allocator.free(expected);

    try std.testing.expectEqualStrings(expected, config_dir);
}

test "defaultConfigDirFromInputs reports missing home" {
    try std.testing.expectError(error.HomeDirNotFound, defaultConfigDirFromInputs(std.testing.allocator, null, null, false, false));
}

test "pathFromConfigDir appends a leaf name" {
    const path = try pathFromConfigDir(std.testing.allocator, "/tmp/junclaw-home", "config.json");
    defer std.testing.allocator.free(path);

    const expected = try std_compat.fs.path.join(std.testing.allocator, &.{ "/tmp/junclaw-home", "config.json" });
    defer std.testing.allocator.free(expected);

    try std.testing.expectEqualStrings(expected, path);
}

test "defaultWorkspaceDirFromInputs prefers JUNCLAW_WORKSPACE override" {
    const workspace_dir = try defaultWorkspaceDirFromInputs(std.testing.allocator, "/tmp/custom-workspace", "/tmp/junclaw-home");
    defer std.testing.allocator.free(workspace_dir);

    try std.testing.expectEqualStrings("/tmp/custom-workspace", workspace_dir);
}

test "defaultWorkspaceDirFromConfigDir appends workspace" {
    const workspace_dir = try defaultWorkspaceDirFromConfigDir(std.testing.allocator, "/tmp/junclaw-home");
    defer std.testing.allocator.free(workspace_dir);

    const expected = try std_compat.fs.path.join(std.testing.allocator, &.{ "/tmp/junclaw-home", "workspace" });
    defer std.testing.allocator.free(expected);

    try std.testing.expectEqualStrings(expected, workspace_dir);
}

test "defaultHistoryPathFromHome uses existing ~/.junclaw_history" {
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try makeTmpHome(allocator, &tmp);
    defer allocator.free(base);
    try std_compat.fs.Dir.wrap(tmp.dir).writeFile(.{ .sub_path = ".junclaw_history", .data = "new\n" });

    const path = try defaultHistoryPathFromHome(allocator, base);
    defer allocator.free(path);

    const expected = try std_compat.fs.path.join(allocator, &.{ base, ".junclaw_history" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, path);
}

test "defaultHistoryPathFromHome keeps existing ~/.nullclaw_history" {
    // Regression: existing history must keep being read and appended to the
    // old file instead of silently starting over at the new path.
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try makeTmpHome(allocator, &tmp);
    defer allocator.free(base);
    try std_compat.fs.Dir.wrap(tmp.dir).writeFile(.{ .sub_path = ".nullclaw_history", .data = "old\n" });

    const path = try defaultHistoryPathFromHome(allocator, base);
    defer allocator.free(path);

    const expected = try std_compat.fs.path.join(allocator, &.{ base, ".nullclaw_history" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, path);

    const junclaw_path = try std_compat.fs.path.join(allocator, &.{ base, ".junclaw_history" });
    defer allocator.free(junclaw_path);
    try std.testing.expectError(error.FileNotFound, std_compat.fs.accessAbsolute(junclaw_path, .{}));
}

test "defaultHistoryPathFromHome prefers ~/.junclaw_history when both exist" {
    // Regression: with both history files present the new one must win.
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try makeTmpHome(allocator, &tmp);
    defer allocator.free(base);
    try std_compat.fs.Dir.wrap(tmp.dir).writeFile(.{ .sub_path = ".junclaw_history", .data = "new\n" });
    try std_compat.fs.Dir.wrap(tmp.dir).writeFile(.{ .sub_path = ".nullclaw_history", .data = "old\n" });

    const path = try defaultHistoryPathFromHome(allocator, base);
    defer allocator.free(path);

    const expected = try std_compat.fs.path.join(allocator, &.{ base, ".junclaw_history" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, path);
}

test "defaultHistoryPathFromHome returns ~/.junclaw_history when neither exists" {
    // Regression: fresh installs write history to the new path.
    const allocator = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try makeTmpHome(allocator, &tmp);
    defer allocator.free(base);

    const path = try defaultHistoryPathFromHome(allocator, base);
    defer allocator.free(path);

    const expected = try std_compat.fs.path.join(allocator, &.{ base, ".junclaw_history" });
    defer allocator.free(expected);
    try std.testing.expectEqualStrings(expected, path);
    try std.testing.expectError(error.FileNotFound, std_compat.fs.accessAbsolute(path, .{}));
}
