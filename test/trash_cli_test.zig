const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const fs = std.fs;
const test_config = @import("test_config");
const util = @import("test_util.zig");
const io = util.io;

/// Resolve the trash binary to an absolute path once and cache it.
var resolved_path_buf: [fs.max_path_bytes]u8 = undefined;
var resolved_path_len: ?usize = null;

fn getTrashExePath() []const u8 {
    if (resolved_path_len) |len| return resolved_path_buf[0..len];
    const result = util.realpath(test_config.trash_exe_path, &resolved_path_buf) catch
        @panic("failed to resolve trash binary path");
    resolved_path_len = result.len;
    return result;
}

fn runTrash(cwd_dir: std.Io.Dir, args: []const []const u8) util.CliResult {
    return util.runBinaryWithIsolatedTrash(getTrashExePath(), cwd_dir, args);
}

fn runTrashWithEnv(cwd_dir: std.Io.Dir, args: []const []const u8, env_overrides: []const util.EnvVar) util.CliResult {
    return util.runBinaryWithEnv(getTrashExePath(), cwd_dir, args, env_overrides);
}

fn runTrashViaScript(cwd_dir: std.Io.Dir, shell_command: []const u8) !util.CliResult {
    // util-linux and BSD script take the command in different places.
    const argv: []const []const u8 = switch (builtin.os.tag) {
        .linux => &.{ "script", "-qfec", shell_command, "/dev/null" },
        else => &.{ "script", "-q", "/dev/null", "sh", "-c", shell_command },
    };
    var env_map = try testing.environ.createMap(testing.allocator);
    defer env_map.deinit();
    util.applySandboxEnv(&env_map);
    return util.runArgv(argv, cwd_dir, &env_map) catch |err| switch (err) {
        error.FileNotFound => return error.SkipZigTest,
        else => return err,
    };
}

// ============================================================================
// Basic trash
// ============================================================================
test "TEST: basic file trash removes file from cwd" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "hello.txt", "hello world");

    const result = runTrash(tmp.dir, &.{"hello.txt"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);

    // file should be gone from the source directory
    try testing.expect(!util.fileExists(tmp.dir, "hello.txt"));

    // stderr should mention the trash destination
    try testing.expect(std.mem.indexOf(u8, result.stderr, "> $trash/") != null);
}

// ============================================================================
// Trash directory
// ============================================================================
test "TEST: trash directory removes dir from cwd" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(io, "mydir", .default_dir);
    try util.writeFile(tmp.dir, "mydir/file.txt", "inside dir");

    const result = runTrash(tmp.dir, &.{"mydir"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);

    try testing.expect(!util.dirExists(tmp.dir, "mydir"));
}

// ============================================================================
// Trash nonexistent file
// ============================================================================
test "TEST: trash nonexistent file produces warning" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runTrash(tmp.dir, &.{"nonexistent.txt"});
    defer result.deinit();
    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "file not found") != null);
}

// ============================================================================
// No args prints usage
// ============================================================================
test "TEST: no args prints usage and exits with error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runTrash(tmp.dir, &.{});
    defer result.deinit();
    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "USAGE: trash") != null);
}

// ============================================================================
// --help
// ============================================================================
test "TEST: help flag prints help and exits 0" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runTrash(tmp.dir, &.{"-h"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "USAGE: trash") != null);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "--revert") != null);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "--fetch") != null);
}

// ============================================================================
// --version
// ============================================================================
test "TEST: version flag prints version and exits 0" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runTrash(tmp.dir, &.{"-v"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "trash version:") != null);
}

// ============================================================================
// Multiple files
// ============================================================================
test "TEST: trash multiple files removes all from cwd" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "a.txt", "aaa");
    try util.writeFile(tmp.dir, "b.txt", "bbb");
    try util.writeFile(tmp.dir, "c.txt", "ccc");

    const result = runTrash(tmp.dir, &.{ "a.txt", "b.txt", "c.txt" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);

    try testing.expect(!util.fileExists(tmp.dir, "a.txt"));
    try testing.expect(!util.fileExists(tmp.dir, "b.txt"));
    try testing.expect(!util.fileExists(tmp.dir, "c.txt"));

    // should report summary for multiple files
    try testing.expect(std.mem.indexOf(u8, result.stderr, "trashed 3/3") != null);
}

// ============================================================================
// --silent
// ============================================================================
test "TEST: silent flag suppresses verbose output" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "loud.txt", "data");
    try util.writeFile(tmp.dir, "quiet.txt", "data");

    // without --silent should produce "> $trash/" output
    const loud = runTrash(tmp.dir, &.{"loud.txt"});
    defer loud.deinit();
    try testing.expectEqual(@as(?u8, 0), loud.code);
    try testing.expect(std.mem.indexOf(u8, loud.stderr, "> $trash/") != null);

    // with --silent should not produce "> $trash/" output
    const quiet = runTrash(tmp.dir, &.{ "-s", "quiet.txt" });
    defer quiet.deinit();
    try testing.expectEqual(@as(?u8, 0), quiet.code);
    try testing.expect(std.mem.indexOf(u8, quiet.stderr, "> $trash/") == null);
}

// ============================================================================
// Help text typo fix: "displayed" not "displated"
// ============================================================================
test "TEST: help text has correct spelling of displayed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runTrash(tmp.dir, &.{"-h"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);

    // must not contain the old typo
    try testing.expect(std.mem.indexOf(u8, result.stderr, "displated") == null);
    // must contain the corrected word
    try testing.expect(std.mem.indexOf(u8, result.stderr, "displayed") != null);
}

// ============================================================================
// Mixed existing and nonexistent files
// ============================================================================
test "TEST: trash mix of existing and nonexistent files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "exists.txt", "data");

    const result = runTrash(tmp.dir, &.{ "exists.txt", "nope.txt" });
    defer result.deinit();
    // should exit with non-zero due to warning about missing file
    try testing.expect(result.code != null and result.code.? != 0);

    // the existing file should still have been trashed
    try testing.expect(!util.fileExists(tmp.dir, "exists.txt"));

    // stderr should mention the missing file
    try testing.expect(std.mem.indexOf(u8, result.stderr, "file not found: (nope.txt)") != null);
}

// ============================================================================
// Unknown flag
// ============================================================================
test "TEST: unknown flag produces error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runTrash(tmp.dir, &.{"--bogus"});
    defer result.deinit();
    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "unknown flag: --bogus") != null);
}

test "TEST: cli trash dir overrides destination and writes trashinfo" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "hello.txt", "hello world");
    try tmp.dir.createDirPath(io, "custom/files");
    try tmp.dir.createDirPath(io, "custom/info");

    const result = runTrash(tmp.dir, &.{
        "--trash-dir",
        "custom/files",
        "--trash-info-dir",
        "custom/info",
        "hello.txt",
    });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);
    try testing.expect(!util.fileExists(tmp.dir, "hello.txt"));

    const trashed = try util.readFile(tmp.dir, "custom/files/hello.txt");
    defer testing.allocator.free(trashed);
    try testing.expectEqualStrings("hello world", trashed);

    const info = try util.readFile(tmp.dir, "custom/info/hello.txt.trashinfo");
    defer testing.allocator.free(info);
    try testing.expect(std.mem.indexOf(u8, info, "[Trash Info]") != null);
    try testing.expect(std.mem.indexOf(u8, info, "Path=") != null);
}

test "TEST: cli trash dir overrides env trash dir" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "world.txt", "world data");
    try tmp.dir.createDirPath(io, "env/files");
    try tmp.dir.createDirPath(io, "env/info");
    try tmp.dir.createDirPath(io, "cli/files");
    try tmp.dir.createDirPath(io, "cli/info");

    const result = runTrashWithEnv(
        tmp.dir,
        &.{
            "--trash-dir",
            "cli/files",
            "--trash-info-dir",
            "cli/info",
            "world.txt",
        },
        &.{
            .{ .key = "SAFEUTILS_TRASH_DIR", .value = "env/files" },
            .{ .key = "SAFEUTILS_TRASH_INFO_DIR", .value = "env/info" },
        },
    );
    defer result.deinit();

    try testing.expectEqual(@as(?u8, 0), result.code);
    try testing.expect(util.fileExists(tmp.dir, "cli/files/world.txt"));
    try testing.expect(util.fileExists(tmp.dir, "cli/info/world.txt.trashinfo"));
    try testing.expect(!util.fileExists(tmp.dir, "env/files/world.txt"));
    try testing.expect(!util.fileExists(tmp.dir, "env/info/world.txt.trashinfo"));
}

test "TEST: trash creates a missing trash dir" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "fresh.txt", "fresh");
    const result = runTrash(tmp.dir, &.{ "--trash-dir", "new/files", "--trash-info-dir", "new/info", "fresh.txt" });
    defer result.deinit();

    try testing.expectEqual(@as(?u8, 0), result.code);
    try testing.expect(util.fileExists(tmp.dir, "new/files/fresh.txt"));
    try testing.expect(util.fileExists(tmp.dir, "new/info/fresh.txt.trashinfo"));
    try testing.expect(!util.fileExists(tmp.dir, "fresh.txt"));
}

test "TEST: env trash dir override controls trash destination" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "envonly.txt", "env only");
    try tmp.dir.createDirPath(io, "env/files");
    try tmp.dir.createDirPath(io, "env/info");

    const result = runTrashWithEnv(
        tmp.dir,
        &.{"envonly.txt"},
        &.{
            .{ .key = "SAFEUTILS_TRASH_DIR", .value = "env/files" },
            .{ .key = "SAFEUTILS_TRASH_INFO_DIR", .value = "env/info" },
        },
    );
    defer result.deinit();

    try testing.expectEqual(@as(?u8, 0), result.code);
    try testing.expect(util.fileExists(tmp.dir, "env/files/envonly.txt"));
    try testing.expect(util.fileExists(tmp.dir, "env/info/envonly.txt.trashinfo"));
}

test "TEST: env trash dir derives info sibling when info env missing" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "derived.txt", "derive info dir");
    try tmp.dir.createDirPath(io, "custom/files");
    try tmp.dir.createDirPath(io, "custom/info");

    const result = runTrashWithEnv(
        tmp.dir,
        &.{"derived.txt"},
        &.{
            .{ .key = "SAFEUTILS_TRASH_DIR", .value = "custom/files" },
        },
    );
    defer result.deinit();

    try testing.expectEqual(@as(?u8, 0), result.code);
    try testing.expect(util.fileExists(tmp.dir, "custom/files/derived.txt"));
    try testing.expect(util.fileExists(tmp.dir, "custom/info/derived.txt.trashinfo"));
}

test "TEST: invalid --trash-dir without parent errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "x.txt", "x");

    const result = runTrash(tmp.dir, &.{ "--trash-dir", "files", "x.txt" });
    defer result.deinit();

    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "--trash-dir must include a parent directory") != null);
}

test "TEST: missing --trash-dir value errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runTrash(tmp.dir, &.{"--trash-dir"});
    defer result.deinit();

    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "--trash-dir value missing") != null);
}

test "TEST: missing --trash-info-dir value errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runTrash(tmp.dir, &.{"--trash-info-dir"});
    defer result.deinit();

    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "--trash-info-dir value missing") != null);
}

test "TEST: revert restores file and removes trashinfo" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "restore.txt", "restore me");

    const trash_result = runTrash(tmp.dir, &.{"restore.txt"});
    defer trash_result.deinit();
    try testing.expectEqual(@as(?u8, 0), trash_result.code);

    const revert_result = runTrash(tmp.dir, &.{ "--revert", "restore.txt" });
    defer revert_result.deinit();
    try testing.expectEqual(@as(?u8, 0), revert_result.code);

    const restored = try util.readFile(tmp.dir, "restore.txt");
    defer testing.allocator.free(restored);
    try testing.expectEqualStrings("restore me", restored);
    try testing.expect(!util.fileExists(tmp.dir, util.trash_info_dir ++ "/restore.txt.trashinfo"));
}

test "TEST: fetch restores file into cwd and removes trashinfo" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "fetchme.txt", "fetch me");

    const trash_result = runTrash(tmp.dir, &.{"fetchme.txt"});
    defer trash_result.deinit();
    try testing.expectEqual(@as(?u8, 0), trash_result.code);

    const fetch_result = runTrash(tmp.dir, &.{ "--fetch", "fetchme.txt" });
    defer fetch_result.deinit();
    try testing.expectEqual(@as(?u8, 0), fetch_result.code);

    const fetched = try util.readFile(tmp.dir, "fetchme.txt");
    defer testing.allocator.free(fetched);
    try testing.expectEqualStrings("fetch me", fetched);
    try testing.expect(!util.fileExists(tmp.dir, util.trash_info_dir ++ "/fetchme.txt.trashinfo"));
}

test "TEST: revert restores broken symlink" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Create a broken symlink and trash it.
    try tmp.dir.symLink(io, "nonexistent_target", "broken.link", .{});

    const trash_result = runTrash(tmp.dir, &.{"broken.link"});
    defer trash_result.deinit();
    try testing.expectEqual(@as(?u8, 0), trash_result.code);
    try testing.expect(!util.fileExists(tmp.dir, "broken.link"));

    // Revert should succeed even though the symlink target does not exist.
    const revert_result = runTrash(tmp.dir, &.{ "--revert", "broken.link" });
    defer revert_result.deinit();
    try testing.expectEqual(@as(?u8, 0), revert_result.code);

    // The symlink should be restored and still point at the original target.
    var link_buffer: [fs.max_path_bytes]u8 = undefined;
    const link_target = try util.readLink(tmp.dir, "broken.link", &link_buffer);
    try testing.expectEqualStrings("nonexistent_target", link_target);
}

test "TEST: revert fails when dest already exists" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "conflict.txt", "original");

    const trash_result = runTrash(tmp.dir, &.{"conflict.txt"});
    defer trash_result.deinit();
    try testing.expectEqual(@as(?u8, 0), trash_result.code);

    // Recreate the file at the original location.
    try util.writeFile(tmp.dir, "conflict.txt", "replacement");

    const revert_result = runTrash(tmp.dir, &.{ "--revert", "conflict.txt" });
    defer revert_result.deinit();
    try testing.expect(revert_result.code != null and revert_result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, revert_result.stderr, "revert dest already exists") != null);

    // The replacement file should be untouched.
    const content = try util.readFile(tmp.dir, "conflict.txt");
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("replacement", content);
}

test "TEST: fetch fails when dest already exists in cwd" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "dup.txt", "original");

    const trash_result = runTrash(tmp.dir, &.{"dup.txt"});
    defer trash_result.deinit();
    try testing.expectEqual(@as(?u8, 0), trash_result.code);

    // Create a file with the same name in cwd.
    try util.writeFile(tmp.dir, "dup.txt", "blocker");

    const fetch_result = runTrash(tmp.dir, &.{ "--fetch", "dup.txt" });
    defer fetch_result.deinit();
    try testing.expect(fetch_result.code != null and fetch_result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, fetch_result.stderr, "fetch dest already exists") != null);

    // The blocking file should be untouched.
    const content = try util.readFile(tmp.dir, "dup.txt");
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("blocker", content);
}

test "TEST: revert errors when trashinfo is missing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "custom/files");
    try tmp.dir.createDirPath(io, "custom/info");
    try util.writeFile(tmp.dir, "custom/files/lost.txt", "lost");

    const result = runTrash(tmp.dir, &.{
        "--trash-dir",
        "custom/files",
        "--trash-info-dir",
        "custom/info",
        "--revert",
        "lost.txt",
    });
    defer result.deinit();

    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "trashinfo file not found") != null);
}

test "TEST: revert errors when trash file is missing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "custom/files");
    try tmp.dir.createDirPath(io, "custom/info");
    try util.writeFile(tmp.dir, "custom/info/lost2.txt.trashinfo", "[Trash Info]\nPath=/tmp/example\n");

    const result = runTrash(tmp.dir, &.{
        "--trash-dir",
        "custom/files",
        "--trash-info-dir",
        "custom/info",
        "--revert",
        "lost2.txt",
    });
    defer result.deinit();

    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "trash file not found") != null);
}

// ============================================================================
// Flag validation
// ============================================================================
test "TEST: mutually exclusive mode flags produce error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runTrash(tmp.dir, &.{ "--revert", "a.txt", "--fetch", "b.txt" });
    defer result.deinit();
    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "mutually exclusive") != null);
}

test "TEST: --viu-width rejects non-numeric input" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runTrash(tmp.dir, &.{ "--viu-width", "abc" });
    defer result.deinit();
    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "--viu-width requires a valid number") != null);
}

test "TEST: --fzf-preview-window rejects missing value" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runTrash(tmp.dir, &.{"--fzf-preview-window"});
    defer result.deinit();
    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "--fzf-preview-window value missing") != null);
}

test "TEST: fetch fzf oversized output returns clear error" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, ".local/share/Trash/files");
    try tmp.dir.createDirPath(io, ".local/share/Trash/info");

    try util.writeExecutable(tmp.dir, "fzf",
        \\#!/bin/sh
        \\i=0
        \\while [ $i -lt 20000 ]; do
        \\  printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\n'
        \\  i=$((i+1))
        \\done
        \\exit 0
    );

    const tmp_abs = try util.realpathAlloc(tmp.dir);
    defer testing.allocator.free(tmp_abs);
    const shell_command = try std.fmt.allocPrint(
        testing.allocator,
        "HOME={s} PATH={s}:$PATH {s} --fetch-fzf",
        .{ tmp_abs, tmp_abs, getTrashExePath() },
    );
    defer testing.allocator.free(shell_command);

    const result = runTrashViaScript(tmp.dir, shell_command) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer result.deinit();

    try testing.expect(result.code != null and result.code.? != 0);
    const saw_error = std.mem.indexOf(u8, result.stderr, "fzf selection output exceeded") != null or
        std.mem.indexOf(u8, result.stdout, "fzf selection output exceeded") != null;
    try testing.expect(saw_error);
}

// ============================================================================
// --undo: basic undo restores trashed file
// ============================================================================
test "TEST: undo restores a single trashed file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "undo_me.txt", "undo data");

    const trash_result = runTrash(tmp.dir, &.{"undo_me.txt"});
    defer trash_result.deinit();
    try testing.expectEqual(@as(?u8, 0), trash_result.code);
    try testing.expect(!util.fileExists(tmp.dir, "undo_me.txt"));

    const undo_result = runTrash(tmp.dir, &.{"--undo"});
    defer undo_result.deinit();
    try testing.expectEqual(@as(?u8, 0), undo_result.code);

    const content = try util.readFile(tmp.dir, "undo_me.txt");
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("undo data", content);

    // Trash file and trashinfo should be cleaned up.
    try testing.expect(!util.fileExists(tmp.dir, util.trash_files_dir ++ "/undo_me.txt"));
    try testing.expect(!util.fileExists(tmp.dir, util.trash_info_dir ++ "/undo_me.txt.trashinfo"));
}

// ============================================================================
// --undo: nothing to undo
// ============================================================================
test "TEST: undo with empty log prints nothing to undo" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runTrash(tmp.dir, &.{"--undo"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "nothing to undo") != null);
}

// ============================================================================
// --undo: undo multiple files from a single trash command
// ============================================================================
test "TEST: undo restores all files from one trash operation" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "a.txt", "aaa");
    try util.writeFile(tmp.dir, "b.txt", "bbb");

    const trash_result = runTrash(tmp.dir, &.{ "a.txt", "b.txt" });
    defer trash_result.deinit();
    try testing.expectEqual(@as(?u8, 0), trash_result.code);

    const undo_result = runTrash(tmp.dir, &.{"--undo"});
    defer undo_result.deinit();
    try testing.expectEqual(@as(?u8, 0), undo_result.code);

    const content_a = try util.readFile(tmp.dir, "a.txt");
    defer testing.allocator.free(content_a);
    try testing.expectEqualStrings("aaa", content_a);

    const content_b = try util.readFile(tmp.dir, "b.txt");
    defer testing.allocator.free(content_b);
    try testing.expectEqualStrings("bbb", content_b);
}

// ============================================================================
// --undo: conflict when original path already exists
// ============================================================================
test "TEST: undo fails when original path already exists" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "conflict.txt", "original");

    const trash_result = runTrash(tmp.dir, &.{"conflict.txt"});
    defer trash_result.deinit();
    try testing.expectEqual(@as(?u8, 0), trash_result.code);

    // Recreate file at original location.
    try util.writeFile(tmp.dir, "conflict.txt", "blocker");

    const undo_result = runTrash(tmp.dir, &.{"--undo"});
    defer undo_result.deinit();
    try testing.expect(undo_result.code != null and undo_result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, undo_result.stderr, "original path already exists") != null);
}

// ============================================================================
// --undo: parent directory missing
// ============================================================================
test "TEST: undo fails when parent directory is missing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(io, "subdir", .default_dir);
    try util.writeFile(tmp.dir, "subdir/deep.txt", "deep");

    const trash_result = runTrash(tmp.dir, &.{"subdir/deep.txt"});
    defer trash_result.deinit();
    try testing.expectEqual(@as(?u8, 0), trash_result.code);

    // Remove the parent directory.
    try tmp.dir.deleteDir(io, "subdir");

    const undo_result = runTrash(tmp.dir, &.{"--undo"});
    defer undo_result.deinit();
    try testing.expect(undo_result.code != null and undo_result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, undo_result.stderr, "parent directory missing") != null);
}

// ============================================================================
// --undo: mutually exclusive with --revert
// ============================================================================
test "TEST: undo is mutually exclusive with other mode flags" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runTrash(tmp.dir, &.{ "--undo", "--revert", "foo.txt" });
    defer result.deinit();
    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "mutually exclusive") != null);
}

// ============================================================================
// --undo: short flag -u works
// ============================================================================
test "TEST: short flag -u works for undo" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "short.txt", "short flag");

    const trash_result = runTrash(tmp.dir, &.{"short.txt"});
    defer trash_result.deinit();
    try testing.expectEqual(@as(?u8, 0), trash_result.code);

    const undo_result = runTrash(tmp.dir, &.{"-u"});
    defer undo_result.deinit();
    try testing.expectEqual(@as(?u8, 0), undo_result.code);

    const content = try util.readFile(tmp.dir, "short.txt");
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("short flag", content);
}

// ============================================================================
// --undo: only undoes the most recent operation
// ============================================================================
test "TEST: undo only undoes the most recent trash operation" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "first.txt", "first");
    try util.writeFile(tmp.dir, "second.txt", "second");

    // Trash first, then second (separate commands = separate undo entries).
    const trash1 = runTrash(tmp.dir, &.{"first.txt"});
    defer trash1.deinit();
    try testing.expectEqual(@as(?u8, 0), trash1.code);

    const trash2 = runTrash(tmp.dir, &.{"second.txt"});
    defer trash2.deinit();
    try testing.expectEqual(@as(?u8, 0), trash2.code);

    // Undo should restore second.txt but not first.txt.
    const undo_result = runTrash(tmp.dir, &.{"--undo"});
    defer undo_result.deinit();
    try testing.expectEqual(@as(?u8, 0), undo_result.code);

    try testing.expect(!util.fileExists(tmp.dir, "first.txt"));
    try testing.expect(util.fileExists(tmp.dir, "second.txt"));
}

// ============================================================================
// --undo: partial failure does not write undo entry
// ============================================================================
test "TEST: failed trash does not write undo entry" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Trash a mix of existing and missing files — command exits non-zero.
    try util.writeFile(tmp.dir, "good.txt", "good");
    const trash_result = runTrash(tmp.dir, &.{ "good.txt", "missing.txt" });
    defer trash_result.deinit();
    try testing.expect(trash_result.code != null and trash_result.code.? != 0);

    // Undo should report nothing to undo since the command failed.
    const undo_result = runTrash(tmp.dir, &.{"--undo"});
    defer undo_result.deinit();
    try testing.expectEqual(@as(?u8, 0), undo_result.code);
    try testing.expect(std.mem.indexOf(u8, undo_result.stderr, "nothing to undo") != null);
}

// ============================================================================
// --undo: undo directory
// ============================================================================
test "TEST: undo restores a trashed directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(io, "mydir", .default_dir);
    try util.writeFile(tmp.dir, "mydir/inner.txt", "inner");

    const trash_result = runTrash(tmp.dir, &.{"mydir"});
    defer trash_result.deinit();
    try testing.expectEqual(@as(?u8, 0), trash_result.code);
    try testing.expect(!util.dirExists(tmp.dir, "mydir"));

    const undo_result = runTrash(tmp.dir, &.{"--undo"});
    defer undo_result.deinit();
    try testing.expectEqual(@as(?u8, 0), undo_result.code);

    const content = try util.readFile(tmp.dir, "mydir/inner.txt");
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("inner", content);
}

// ============================================================================
// macOS: .trashinfo lives in $XDG_CACHE_HOME/safeutils/trash
// ============================================================================
test "TEST: macos writes trashinfo with inode to safeutils cache dir" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "info.txt", "info");

    const trash_result = runTrash(tmp.dir, &.{"info.txt"});
    defer trash_result.deinit();
    try testing.expectEqual(@as(?u8, 0), trash_result.code);

    const trashinfo = try util.readFile(tmp.dir, ".xdg-cache/safeutils/trash/info.txt.trashinfo");
    defer testing.allocator.free(trashinfo);
    try testing.expect(std.mem.startsWith(u8, trashinfo, "[Trash Info]\nPath=/"));
    try testing.expect(std.mem.indexOf(u8, trashinfo, "/info.txt\nDeletionDate=") != null);
    try testing.expect(std.mem.indexOf(u8, trashinfo, "\nX-Safeutils-Inode=") != null);
}

test "TEST: trashinfo Path is percent-encoded and revert decodes it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "my file 50%.txt", "spaced");

    const trash_result = runTrash(tmp.dir, &.{"my file 50%.txt"});
    defer trash_result.deinit();
    try testing.expectEqual(@as(?u8, 0), trash_result.code);

    const info_path = try std.fmt.allocPrint(testing.allocator, "{s}/my file 50%.txt.trashinfo", .{util.trash_info_dir});
    defer testing.allocator.free(info_path);
    const trashinfo = try util.readFile(tmp.dir, info_path);
    defer testing.allocator.free(trashinfo);
    try testing.expect(std.mem.indexOf(u8, trashinfo, "/my%20file%2050%25.txt\n") != null);

    const revert_result = runTrash(tmp.dir, &.{ "--revert", "my file 50%.txt" });
    defer revert_result.deinit();
    try testing.expectEqual(@as(?u8, 0), revert_result.code);
    try testing.expect(util.fileExists(tmp.dir, "my file 50%.txt"));
}

test "TEST: undo refuses when the trashed item was replaced under the same name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "a.txt", "first");
    const trash_result = runTrash(tmp.dir, &.{"a.txt"});
    defer trash_result.deinit();
    try testing.expectEqual(@as(?u8, 0), trash_result.code);

    // Replace the trashed item with a different file under the same trash name.
    const trashed_path = try std.fmt.allocPrint(testing.allocator, "{s}/a.txt", .{util.trash_files_dir});
    defer testing.allocator.free(trashed_path);
    // Rename a new file over it while the old one still exists, so the inode must differ.
    try util.writeFile(tmp.dir, "replacement.txt", "someone else");
    try tmp.dir.rename("replacement.txt", tmp.dir, trashed_path, io);

    const undo_result = runTrash(tmp.dir, &.{"--undo"});
    defer undo_result.deinit();
    try testing.expect(undo_result.code != null and undo_result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, undo_result.stderr, "replaced") != null);
    try testing.expect(!util.fileExists(tmp.dir, "a.txt"));
}

test "TEST: macos revert refuses stale trashinfo" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "stale.txt", "mine");

    const trash_result = runTrash(tmp.dir, &.{"stale.txt"});
    defer trash_result.deinit();
    try testing.expectEqual(@as(?u8, 0), trash_result.code);

    // Simulate Finder emptying the trash, then trashing an unrelated item with the same name.
    try tmp.dir.deleteFile(io, ".Trash/stale.txt");
    try util.writeFile(tmp.dir, ".Trash/stale.txt", "someone else");

    const revert_result = runTrash(tmp.dir, &.{ "--revert", "stale.txt" });
    defer revert_result.deinit();
    try testing.expect(revert_result.code != null and revert_result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, revert_result.stderr, "trashinfo is stale") != null);
    try testing.expect(!util.fileExists(tmp.dir, "stale.txt"));
}

// ============================================================================
// --prune
// ============================================================================
test "TEST: prune deletes trashinfo whose trash file is gone and keeps the rest" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "keep.txt", "keep");
    try util.writeFile(tmp.dir, "gone.txt", "gone");

    const trash_result = runTrash(tmp.dir, &.{ "keep.txt", "gone.txt" });
    defer trash_result.deinit();
    try testing.expectEqual(@as(?u8, 0), trash_result.code);

    // Simulate the trash file being removed outside safeutils (emptied / put back).
    try tmp.dir.deleteFile(io, util.trash_files_dir ++ "/gone.txt");
    // Unrelated files in the info dir are left alone.
    try util.writeFile(tmp.dir, util.trash_info_dir ++ "/notes.txt", "not a trashinfo");

    const prune_result = runTrash(tmp.dir, &.{"--prune"});
    defer prune_result.deinit();
    try testing.expectEqual(@as(?u8, 0), prune_result.code);
    try testing.expect(std.mem.indexOf(u8, prune_result.stderr, "pruned: gone.txt.trashinfo") != null);
    try testing.expect(std.mem.indexOf(u8, prune_result.stderr, "pruned 1 trashinfo files") != null);

    try testing.expect(!util.fileExists(tmp.dir, util.trash_info_dir ++ "/gone.txt.trashinfo"));
    try testing.expect(util.fileExists(tmp.dir, util.trash_info_dir ++ "/keep.txt.trashinfo"));
    try testing.expect(util.fileExists(tmp.dir, util.trash_info_dir ++ "/notes.txt"));

    // The surviving entry still reverts.
    const revert_result = runTrash(tmp.dir, &.{ "--revert", "keep.txt" });
    defer revert_result.deinit();
    try testing.expectEqual(@as(?u8, 0), revert_result.code);
    try testing.expect(util.fileExists(tmp.dir, "keep.txt"));
}

test "TEST: prune --silent prints nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "quiet.txt", "quiet");
    const trash_result = runTrash(tmp.dir, &.{"quiet.txt"});
    defer trash_result.deinit();
    try testing.expectEqual(@as(?u8, 0), trash_result.code);
    try tmp.dir.deleteFile(io, util.trash_files_dir ++ "/quiet.txt");

    const prune_result = runTrash(tmp.dir, &.{ "--prune", "--silent" });
    defer prune_result.deinit();
    try testing.expectEqual(@as(?u8, 0), prune_result.code);
    try testing.expect(std.mem.indexOf(u8, prune_result.stderr, "pruned") == null);
    try testing.expect(!util.fileExists(tmp.dir, util.trash_info_dir ++ "/quiet.txt.trashinfo"));
}

test "TEST: prune with missing info dir succeeds" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runTrash(tmp.dir, &.{ "--prune", "--trash-info-dir", "missing/info" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "pruned 0 trashinfo files") != null);
    try testing.expect(!util.dirExists(tmp.dir, "missing"));
}

test "TEST: prune takes no arguments" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runTrash(tmp.dir, &.{ "--prune", "a.txt" });
    defer result.deinit();
    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "--prune takes no arguments") != null);
}

test "TEST: prune is mutually exclusive with other mode flags" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runTrash(tmp.dir, &.{ "--prune", "--undo" });
    defer result.deinit();
    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "mutually exclusive") != null);
}

test "TEST: macos prune deletes stale trashinfo but keeps the trash file" {
    if (@import("builtin").os.tag != .macos) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "swap.txt", "mine");
    const trash_result = runTrash(tmp.dir, &.{"swap.txt"});
    defer trash_result.deinit();
    try testing.expectEqual(@as(?u8, 0), trash_result.code);

    // Simulate Finder emptying the trash, then trashing an unrelated item with the same name.
    try tmp.dir.deleteFile(io, ".Trash/swap.txt");
    try util.writeFile(tmp.dir, ".Trash/swap.txt", "someone else");

    const prune_result = runTrash(tmp.dir, &.{"--prune"});
    defer prune_result.deinit();
    try testing.expectEqual(@as(?u8, 0), prune_result.code);
    try testing.expect(!util.fileExists(tmp.dir, util.trash_info_dir ++ "/swap.txt.trashinfo"));
    try testing.expect(util.fileExists(tmp.dir, ".Trash/swap.txt"));
}

test "TEST: double dash ends flags so a file named like a flag can be trashed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "-foo.txt", "dash");

    const result = runTrash(tmp.dir, &.{ "--", "-foo.txt" });
    defer result.deinit();

    try testing.expectEqual(@as(?u8, 0), result.code);
    try testing.expect(!util.fileExists(tmp.dir, "-foo.txt"));
}

test "TEST: a custom trash dir gets its own info dir next to it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "c.txt", "custom");
    const result = runTrash(tmp.dir, &.{ "--trash-dir", "custom/files", "c.txt" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);
    try testing.expect(util.fileExists(tmp.dir, "custom/files/c.txt"));
    try testing.expect(util.fileExists(tmp.dir, "custom/info/c.txt.trashinfo"));
}

/// Check whether the isolated trash holds an item called `name`, dangling symlinks included.
fn expectTrashed(dir: std.Io.Dir, name: []const u8, expected: bool) !void {
    const path = try std.fs.path.join(testing.allocator, &.{ util.trash_files_dir, name });
    defer testing.allocator.free(path);
    const exists = if (dir.statFile(io, path, .{ .follow_symlinks = false })) |_| true else |_| false;
    try testing.expectEqual(expected, exists);
}

test "TEST: an item that can't be trashed does not stop the ones after it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "readonly", .default_dir);
    for ([_][]const u8{ "first", "readonly/stuck", "last" }) |name| try util.writeFile(tmp.dir, name, name);
    try tmp.dir.setFilePermissions(io, "readonly", .fromMode(0o500), .{});
    defer tmp.dir.setFilePermissions(io, "readonly", .fromMode(0o700), .{}) catch {};

    const result = runTrash(tmp.dir, &.{ "first", "readonly/stuck", "last" });
    defer result.deinit();
    // Root ignores the mode, and then there is nothing to test.
    if (result.code == 0) return error.SkipZigTest;
    try testing.expectEqual(@as(?u8, 1), result.code);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "unable to trash: (readonly/stuck)") != null);
    try util.expectFile(tmp.dir, "readonly/stuck", "readonly/stuck");
    try expectTrashed(tmp.dir, "first", true);
    try expectTrashed(tmp.dir, "last", true);
}

test "TEST: a name too long for a .trashinfo is still trashed and undone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const long_name: [250]u8 = @splat('n');
    for ([_][]const u8{ "one", &long_name, "two" }) |name| try util.writeFile(tmp.dir, name, name);

    const result = runTrash(tmp.dir, &.{ "one", &long_name, "two" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);
    try expectTrashed(tmp.dir, &long_name, true);

    const undo_result = runTrash(tmp.dir, &.{"--undo"});
    defer undo_result.deinit();
    try testing.expectEqual(@as(?u8, 0), undo_result.code);
    for ([_][]const u8{ "one", &long_name, "two" }) |name| try util.expectFile(tmp.dir, name, name);
}

test "TEST: undo restores a child and its parent trashed by one command" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "parent/sub");
    try util.writeFile(tmp.dir, "parent/sub/child", "child");
    try util.writeFile(tmp.dir, "parent/other", "other");

    const result = runTrash(tmp.dir, &.{ "parent/sub/child", "parent" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);

    const undo_result = runTrash(tmp.dir, &.{"--undo"});
    defer undo_result.deinit();
    try testing.expectEqual(@as(?u8, 0), undo_result.code);
    try util.expectFile(tmp.dir, "parent/sub/child", "child");
    try util.expectFile(tmp.dir, "parent/other", "other");
}

test "TEST: a trailing slash on a symlink trashes the link, not the dir behind it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "real", .default_dir);
    try util.writeFile(tmp.dir, "real/f", "f");
    try tmp.dir.symLink(io, "real", "link", .{});

    const result = runTrash(tmp.dir, &.{"link/"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);
    try util.expectFile(tmp.dir, "real/f", "f");
    try testing.expect(!util.dirExists(tmp.dir, "link"));

    const undo_result = runTrash(tmp.dir, &.{"--undo"});
    defer undo_result.deinit();
    try testing.expectEqual(@as(?u8, 0), undo_result.code);
    try util.expectFile(tmp.dir, "link/f", "f");
}

test "TEST: trashing . or .. is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "outer/inner");
    var inner = try tmp.dir.openDir(io, "outer/inner", .{});
    defer inner.close(io);

    for ([_][]const u8{ ".", "..", "./", "../../outer/." }) |path| {
        // A sandboxed trash outside the dirs under test, in case one of them is trashed.
        const result = runTrashWithEnv(inner, &.{path}, &.{});
        defer result.deinit();
        try testing.expectEqual(@as(?u8, 1), result.code);
        try testing.expect(std.mem.indexOf(u8, result.stderr, "refusing to trash") != null);
        try testing.expect(util.dirExists(tmp.dir, "outer/inner"));
    }
}

test "TEST: trashinfo and undo get the real place of a path with .. after a symlink" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "work");
    try tmp.dir.createDirPath(io, "other/dir");
    try tmp.dir.symLink(io, "../other/dir", "work/link", .{});
    try util.writeFile(tmp.dir, "work/f", "here");
    try util.writeFile(tmp.dir, "other/f", "other");

    const result = runTrash(tmp.dir, &.{"work/link/../f"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);
    try util.expectFile(tmp.dir, "work/f", "here");
    try testing.expect(!util.fileExists(tmp.dir, "other/f"));

    const undo_result = runTrash(tmp.dir, &.{"--undo"});
    defer undo_result.deinit();
    try testing.expectEqual(@as(?u8, 0), undo_result.code);
    try util.expectFile(tmp.dir, "other/f", "other");
}

test "TEST: revert and fetch reject extra arguments and a repeated flag" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a", "b" }) |name| try util.writeFile(tmp.dir, name, name);
    const trash_result = runTrash(tmp.dir, &.{ "a", "b" });
    defer trash_result.deinit();
    try testing.expectEqual(@as(?u8, 0), trash_result.code);

    const arg_lists = [_][]const []const u8{
        &.{ "--revert", "a", "b" },
        &.{ "--fetch", "a", "b" },
        &.{ "-r", "a", "-r", "b" },
        &.{ "-f", "a", "-f", "b" },
        &.{ "--fetch-fzf", "a" },
    };
    for (arg_lists) |args| {
        const result = runTrash(tmp.dir, args);
        defer result.deinit();
        try testing.expectEqual(@as(?u8, 1), result.code);
        try expectTrashed(tmp.dir, "a", true);
        try expectTrashed(tmp.dir, "b", true);
    }
}

test "TEST: revert says when the parent dir is missing or the path is relative" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "gone", .default_dir);
    try util.writeFile(tmp.dir, "gone/f", "f");
    const trash_result = runTrash(tmp.dir, &.{"gone/f"});
    defer trash_result.deinit();
    try tmp.dir.deleteDir(io, "gone");

    const missing = runTrash(tmp.dir, &.{ "--revert", "f" });
    defer missing.deinit();
    try testing.expectEqual(@as(?u8, 1), missing.code);
    try testing.expect(std.mem.indexOf(u8, missing.stderr, "parent directory missing") != null);

    try util.writeFile(tmp.dir, util.trash_info_dir ++ "/f.trashinfo", "[Trash Info]\nPath=f\n");
    const relative = runTrash(tmp.dir, &.{ "--revert", "f" });
    defer relative.deinit();
    try testing.expectEqual(@as(?u8, 1), relative.code);
    try testing.expect(std.mem.indexOf(u8, relative.stderr, "is not absolute") != null);
    try expectTrashed(tmp.dir, "f", true);
}

test "TEST: an empty trash dir var counts as unset" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try util.writeFile(tmp.dir, "f", "f");
    // The info dir then follows the trash dir instead of being the cwd.
    const result = runTrashWithEnv(tmp.dir, &.{ "--trash-dir", "custom/files", "f" }, &.{
        .{ .key = "SAFEUTILS_TRASH_INFO_DIR", .value = "" },
    });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);
    try testing.expect(util.fileExists(tmp.dir, "custom/info/f.trashinfo"));
}

test "TEST: fzf restores names with spaces at the ends, newlines and non-ASCII" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // The last is the narrow no-break space of a macOS screenshot name.
    const names = [_][]const u8{ " spaces ", "new\nline", "shot 10.20\u{202f}AM.png" };
    for (names) |name| try util.writeFile(tmp.dir, name, name);
    // Decoys that a trimmed or split name would restore instead.
    for ([_][]const u8{ "spaces", "new", "line" }) |name| try util.writeFile(tmp.dir, name, "decoy");
    const trash_result = runTrash(tmp.dir, &names);
    defer trash_result.deinit();
    try testing.expectEqual(@as(?u8, 0), trash_result.code);

    // Selects everything it is given.
    try util.writeExecutable(tmp.dir, "fzf", "#!/bin/sh\nexec cat\n");
    const tmp_abs = try util.realpathAlloc(tmp.dir);
    defer testing.allocator.free(tmp_abs);
    const shell_command = try std.fmt.allocPrint(
        testing.allocator,
        "PATH='{s}':$PATH SAFEUTILS_TRASH_DIR='{s}/{s}' SAFEUTILS_TRASH_INFO_DIR='{s}/{s}' '{s}' --revert-fzf",
        .{ tmp_abs, tmp_abs, util.trash_files_dir, tmp_abs, util.trash_info_dir, getTrashExePath() },
    );
    defer testing.allocator.free(shell_command);
    const result = runTrashViaScript(tmp.dir, shell_command) catch |err| switch (err) {
        error.SkipZigTest => return error.SkipZigTest,
        else => return err,
    };
    defer result.deinit();
    for (names) |name| try util.expectFile(tmp.dir, name, name);
}

test "TEST: revert and fetch take the item out of the undo history" {
    for ([_][]const u8{ "--revert", "--fetch" }) |flag| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        for ([_][]const u8{ "a", "b", "c" }) |name| try util.writeFile(tmp.dir, name, name);
        // The second command keeps c after b is taken out, the first is reached after it.
        const arg_lists = [_][]const []const u8{ &.{"a"}, &.{ "b", "c" }, &.{ flag, "b" }, &.{"--undo"}, &.{"--undo"} };
        for (arg_lists) |args| {
            const result = runTrash(tmp.dir, args);
            defer result.deinit();
            try testing.expectEqual(@as(?u8, 0), result.code);
        }
        for ([_][]const u8{ "a", "b", "c" }) |name| try util.expectFile(tmp.dir, name, name);
    }
}

test "TEST: a run that trashed only some files says it can't be undone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try util.writeFile(tmp.dir, "good", "good");
    const result = runTrash(tmp.dir, &.{ "good", "missing" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "not saved for --undo") != null);
    // Every warning is printed once.
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, result.stderr, "file not found"));
}
