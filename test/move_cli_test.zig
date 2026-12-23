const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const fs = std.fs;
const test_config = @import("test_config");
const util = @import("test_util.zig");
const io = util.io;

/// Resolve the move binary to an absolute path once and cache it.
var resolved_path_buf: [fs.max_path_bytes]u8 = undefined;
var resolved_path_len: ?usize = null;

fn getMoveExePath() []const u8 {
    if (resolved_path_len) |len| return resolved_path_buf[0..len];
    const result = util.realpath(test_config.move_exe_path, &resolved_path_buf) catch
        @panic("failed to resolve move binary path");
    resolved_path_len = result.len;
    return result;
}

fn runMove(cwd_dir: std.Io.Dir, args: []const []const u8) util.CliResult {
    return util.runBinary(getMoveExePath(), cwd_dir, args);
}

fn runMoveWithEnv(cwd_dir: std.Io.Dir, args: []const []const u8, env_overrides: []const util.EnvVar) util.CliResult {
    return util.runBinaryWithEnv(getMoveExePath(), cwd_dir, args, env_overrides);
}

// ============================================================================
// Basic move
// ============================================================================
test "basic file move" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "src.txt", "hello move");

    const result = runMove(tmp.dir, &.{ "src.txt", "dest.txt" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);

    // src should be gone
    try testing.expect(!util.fileExists(tmp.dir, "src.txt"));

    // dest should have the content
    const content = try util.readFile(tmp.dir, "dest.txt");
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("hello move", content);
}

// ============================================================================
// Move into directory with trailing /
// ============================================================================
test "move file into directory with trailing slash" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "file.txt", "into dir");
    try tmp.dir.createDir(io, "dest", .default_dir);

    const result = runMove(tmp.dir, &.{ "file.txt", "dest/" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);

    try testing.expect(!util.fileExists(tmp.dir, "file.txt"));
    const content = try util.readFile(tmp.dir, "dest/file.txt");
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("into dir", content);
}

// ============================================================================
// Multi-move into directory
// ============================================================================
test "move multiple files into directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "a.txt", "aaa");
    try util.writeFile(tmp.dir, "b.txt", "bbb");
    try tmp.dir.createDir(io, "dest", .default_dir);

    const result = runMove(tmp.dir, &.{ "a.txt", "b.txt", "dest/" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);

    try testing.expect(!util.fileExists(tmp.dir, "a.txt"));
    try testing.expect(!util.fileExists(tmp.dir, "b.txt"));

    const a = try util.readFile(tmp.dir, "dest/a.txt");
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("aaa", a);

    const b = try util.readFile(tmp.dir, "dest/b.txt");
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("bbb", b);
}

// ============================================================================
// --rename basic usage
// ============================================================================
test "rename flag renames file in same directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(io, "sub", .default_dir);
    try util.writeFile(tmp.dir, "sub/old.txt", "rename me");

    const result = runMove(tmp.dir, &.{ "--rename", "sub/old.txt", "new.txt" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);

    try testing.expect(!util.fileExists(tmp.dir, "sub/old.txt"));
    const content = try util.readFile(tmp.dir, "sub/new.txt");
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("rename me", content);
}

// ============================================================================
// --rename with multiple sources errors (fix #5)
// ============================================================================
test "rename flag with multiple sources errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "a.txt", "a");
    try util.writeFile(tmp.dir, "b.txt", "b");
    try tmp.dir.createDir(io, "dest", .default_dir);

    const result = runMove(tmp.dir, &.{ "--rename", "a.txt", "b.txt", "dest/" });
    defer result.deinit();
    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "--rename only works with one src path") != null);
}

// ============================================================================
// --rename with / in value errors
// ============================================================================
test "rename flag with slash in value errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "src.txt", "data");

    const result = runMove(tmp.dir, &.{ "--rename", "src.txt", "sub/new.txt" });
    defer result.deinit();
    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "--rename value may not include a '/'") != null);
}

// ============================================================================
// --silent suppresses output (fix #4)
// ============================================================================
test "silent flag suppresses move output" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "loud.txt", "data");
    try util.writeFile(tmp.dir, "quiet.txt", "data");

    // without --silent should produce output
    const loud = runMove(tmp.dir, &.{ "loud.txt", "loud_dest.txt" });
    defer loud.deinit();
    try testing.expectEqual(@as(?u8, 0), loud.code);
    try testing.expect(loud.stderr.len > 0);

    // with --silent should produce no ">" move output
    const quiet = runMove(tmp.dir, &.{ "-s", "quiet.txt", "quiet_dest.txt" });
    defer quiet.deinit();
    try testing.expectEqual(@as(?u8, 0), quiet.code);
    try testing.expect(std.mem.indexOf(u8, quiet.stderr, ">") == null);
}

test "silent flag suppresses multi-move summary" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "x.txt", "x");
    try util.writeFile(tmp.dir, "y.txt", "y");
    try tmp.dir.createDir(io, "dest", .default_dir);

    const result = runMove(tmp.dir, &.{ "-s", "x.txt", "y.txt", "dest/" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "moved") == null);
}

// ============================================================================
// --backup creates .backup~ from dest (fix #1)
// ============================================================================
test "backup flag creates backup from dest not src" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "src.txt", "new content");
    try util.writeFile(tmp.dir, "dest.txt", "old content");

    const result = runMove(tmp.dir, &.{ "--backup", "src.txt", "dest.txt" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);

    // src should be gone
    try testing.expect(!util.fileExists(tmp.dir, "src.txt"));

    // dest should have new content
    const dest_content = try util.readFile(tmp.dir, "dest.txt");
    defer testing.allocator.free(dest_content);
    try testing.expectEqualStrings("new content", dest_content);

    // backup should exist with OLD content (from dest, not src)
    const backup_content = try util.readFile(tmp.dir, "dest.txt.backup~");
    defer testing.allocator.free(backup_content);
    try testing.expectEqualStrings("old content", backup_content);
}

// ============================================================================
// src not found error
// ============================================================================
test "src not found produces error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runMove(tmp.dir, &.{ "nonexistent.txt", "dest.txt" });
    defer result.deinit();
    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "src not found") != null);
}

// ============================================================================
// src == dest error
// ============================================================================
test "src and dest same location produces error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "same.txt", "data");

    // without a clobber flag, dest-exists fires first
    const result = runMove(tmp.dir, &.{ "same.txt", "same.txt" });
    defer result.deinit();
    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "dest path exists") != null);

    // with a clobber flag, same-location check fires
    const result2 = runMove(tmp.dir, &.{ "--backup", "same.txt", "same.txt" });
    defer result2.deinit();
    try testing.expect(result2.code != null and result2.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result2.stderr, "src and dest cannot be same location") != null);
}

test "src and effective dest same location into dir errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "same.txt", "data");

    const result = runMove(tmp.dir, &.{ "--backup", "same.txt", "./" });
    defer result.deinit();
    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "src and dest cannot be same location") != null);

    const content = try util.readFile(tmp.dir, "same.txt");
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("data", content);
}

test "dangling symlink source can be moved" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "target.txt", "target");
    try tmp.dir.symLink(io, "target.txt", "dangling.link", .{});
    try tmp.dir.deleteFile(io, "target.txt");

    const result = runMove(tmp.dir, &.{ "dangling.link", "moved.link" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);

    var old_link_buffer: [fs.max_path_bytes]u8 = undefined;
    const old_link = util.readLink(tmp.dir, "dangling.link", &old_link_buffer) catch null;
    try testing.expect(old_link == null);

    var new_link_buffer: [fs.max_path_bytes]u8 = undefined;
    const new_link = try util.readLink(tmp.dir, "moved.link", &new_link_buffer);
    try testing.expectEqualStrings("target.txt", new_link);
}

test "backup clobber handles broken destination symlink" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "src.txt", "new content");
    // Create a broken symlink at dest.txt.
    try tmp.dir.symLink(io, "nonexistent_target", "dest.txt", .{});

    const result = runMove(tmp.dir, &.{ "--backup", "src.txt", "dest.txt" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);

    // src should be gone, dest should have new content.
    try testing.expect(!util.fileExists(tmp.dir, "src.txt"));
    const content = try util.readFile(tmp.dir, "dest.txt");
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("new content", content);

    // The broken symlink should have been backed up.
    var link_buffer: [fs.max_path_bytes]u8 = undefined;
    const backup_link = try util.readLink(tmp.dir, "dest.txt.backup~", &link_buffer);
    try testing.expectEqualStrings("nonexistent_target", backup_link);
}

test "trash clobber moves existing dest into isolated trash dir" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "src.txt", "new content");
    try util.writeFile(tmp.dir, "dest.txt", "old content");
    try tmp.dir.createDirPath(io, "tmp_trash/files");
    try tmp.dir.createDirPath(io, "tmp_trash/info");

    const result = runMoveWithEnv(
        tmp.dir,
        &.{ "--trash", "src.txt", "dest.txt" },
        &.{
            .{ .key = "SAFEUTILS_TRASH_DIR", .value = "tmp_trash/files" },
            .{ .key = "SAFEUTILS_TRASH_INFO_DIR", .value = "tmp_trash/info" },
        },
    );
    defer result.deinit();

    try testing.expectEqual(@as(?u8, 0), result.code);
    try testing.expect(!util.fileExists(tmp.dir, "src.txt"));

    const dest_content = try util.readFile(tmp.dir, "dest.txt");
    defer testing.allocator.free(dest_content);
    try testing.expectEqualStrings("new content", dest_content);

    const trashed = try util.readFile(tmp.dir, "tmp_trash/files/dest.txt");
    defer testing.allocator.free(trashed);
    try testing.expectEqualStrings("old content", trashed);
}

test "multi-source precheck failure prevents all moves" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "a.txt", "aaa");
    try tmp.dir.createDir(io, "dest", .default_dir);

    const result = runMove(tmp.dir, &.{ "a.txt", "missing.txt", "dest/" });
    defer result.deinit();

    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "src not found") != null);
    try testing.expect(util.fileExists(tmp.dir, "a.txt"));
    try testing.expect(!util.fileExists(tmp.dir, "dest/a.txt"));
}

// ============================================================================
// dest exists without clobber flag errors
// ============================================================================
test "dest exists without clobber flag produces error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "src.txt", "new");
    try util.writeFile(tmp.dir, "dest.txt", "old");

    const result = runMove(tmp.dir, &.{ "src.txt", "dest.txt" });
    defer result.deinit();
    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "dest path exists") != null);

    // both files should still exist (no partial move)
    try testing.expect(util.fileExists(tmp.dir, "src.txt"));
    try testing.expect(util.fileExists(tmp.dir, "dest.txt"));
}

// ============================================================================
// --help prints help text
// ============================================================================
test "help flag prints help text" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runMove(tmp.dir, &.{"-h"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "Usage: move") != null);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "--rename") != null);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "--trash") != null);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "--backup") != null);
}

// ============================================================================
// help_msg typos are fixed (fix #6)
// ============================================================================
test "help text has correct spelling" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runMove(tmp.dir, &.{"-h"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);

    // fixed typos should not appear
    try testing.expect(std.mem.indexOf(u8, result.stderr, "moveing") == null);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "Everyting") == null);

    // correct text should appear
    try testing.expect(std.mem.indexOf(u8, result.stderr, "When moving files") != null);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "paths are checked first") != null);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "clobber flags") != null);
}

// ============================================================================
// --rename error message says --rename not --remove (fix #3)
// ============================================================================
test "rename with slash in dest errors about slash not remove" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "file.txt", "data");
    try tmp.dir.createDir(io, "dest", .default_dir);

    // --rename with dest containing / should error about the slash
    const result = runMove(tmp.dir, &.{ "--rename", "file.txt", "dest/" });
    defer result.deinit();
    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "--rename value may not include") != null);
    // must NOT say --remove anywhere
    try testing.expect(std.mem.indexOf(u8, result.stderr, "--remove") == null);
}

// ============================================================================
// no args prints usage
// ============================================================================
test "no args prints usage and exits with error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runMove(tmp.dir, &.{});
    defer result.deinit();
    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "USAGE: move") != null);
}

// ============================================================================
// move directory
// ============================================================================
// ============================================================================
// multi-source bare directory dest (no trailing /) must be rejected
// ============================================================================
test "multi-source bare directory dest without trailing slash fails" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "a.txt", "aaa");
    try util.writeFile(tmp.dir, "b.txt", "bbb");
    try tmp.dir.createDir(io, "out", .default_dir);

    const result = runMove(tmp.dir, &.{ "a.txt", "b.txt", "out" });
    defer result.deinit();
    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "trailing '/'") != null);

    // No files should have been moved.
    try testing.expect(util.fileExists(tmp.dir, "a.txt"));
    try testing.expect(util.fileExists(tmp.dir, "b.txt"));
}

test "multi-source bare directory dest with clobber flag still fails" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "a.txt", "aaa");
    try util.writeFile(tmp.dir, "b.txt", "bbb");
    try tmp.dir.createDir(io, "out", .default_dir);

    const result = runMove(tmp.dir, &.{ "--backup", "a.txt", "b.txt", "out" });
    defer result.deinit();
    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "trailing '/'") != null);

    // No files should have been moved.
    try testing.expect(util.fileExists(tmp.dir, "a.txt"));
    try testing.expect(util.fileExists(tmp.dir, "b.txt"));
}

test "multi-source non-directory dest fails" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "a.txt", "aaa");
    try util.writeFile(tmp.dir, "b.txt", "bbb");
    try util.writeFile(tmp.dir, "dest.txt", "existing");

    const result = runMove(tmp.dir, &.{ "a.txt", "b.txt", "dest.txt" });
    defer result.deinit();
    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "must be a directory") != null);

    // No files should have been moved.
    try testing.expect(util.fileExists(tmp.dir, "a.txt"));
    try testing.expect(util.fileExists(tmp.dir, "b.txt"));
}

// ============================================================================
// move directory
// ============================================================================
test "move directory" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDir(io, "srcdir", .default_dir);
    try util.writeFile(tmp.dir, "srcdir/file.txt", "dir content");

    const result = runMove(tmp.dir, &.{ "srcdir", "destdir" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);

    try testing.expect(!util.dirExists(tmp.dir, "srcdir"));
    try testing.expect(util.dirExists(tmp.dir, "destdir"));
    const content = try util.readFile(tmp.dir, "destdir/file.txt");
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("dir content", content);
}

// ============================================================================
// Undo helpers
// ============================================================================
fn runMoveIsolated(cwd_dir: std.Io.Dir, args: []const []const u8) util.CliResult {
    const cwd_abs = util.realpathAlloc(cwd_dir) catch @panic("failed to resolve cwd path");
    defer testing.allocator.free(cwd_abs);
    const xdg_cache = std.fmt.allocPrint(testing.allocator, "{s}/.xdg-cache", .{cwd_abs}) catch @panic("OOM");
    defer testing.allocator.free(xdg_cache);
    const xdg_data = std.fmt.allocPrint(testing.allocator, "{s}/.xdg-data", .{cwd_abs}) catch @panic("OOM");
    defer testing.allocator.free(xdg_data);
    cwd_dir.createDirPath(io, ".xdg-data/Trash/files") catch {};
    cwd_dir.createDirPath(io, ".xdg-data/Trash/info") catch {};
    return runMoveWithEnv(cwd_dir, args, &.{
        .{ .key = "HOME", .value = cwd_abs },
        .{ .key = "XDG_CACHE_HOME", .value = xdg_cache },
        .{ .key = "XDG_DATA_HOME", .value = xdg_data },
    });
}

// ============================================================================
// --undo: basic undo restores moved file
// ============================================================================
test "undo restores a moved file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "src.txt", "undo move");

    const move_result = runMoveIsolated(tmp.dir, &.{ "src.txt", "dest.txt" });
    defer move_result.deinit();
    try testing.expectEqual(@as(?u8, 0), move_result.code);
    try testing.expect(!util.fileExists(tmp.dir, "src.txt"));

    const undo_result = runMoveIsolated(tmp.dir, &.{"--undo"});
    defer undo_result.deinit();
    try testing.expectEqual(@as(?u8, 0), undo_result.code);

    const content = try util.readFile(tmp.dir, "src.txt");
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("undo move", content);
    try testing.expect(!util.fileExists(tmp.dir, "dest.txt"));
}

// ============================================================================
// --undo: nothing to undo
// ============================================================================
test "undo with empty log prints nothing to undo" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runMoveIsolated(tmp.dir, &.{"--undo"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "nothing to undo") != null);
}

// ============================================================================
// --undo: undo with backup clobber reversal
// ============================================================================
test "undo reverses backup clobber" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "src.txt", "new content");
    try util.writeFile(tmp.dir, "dest.txt", "old content");

    const move_result = runMoveIsolated(tmp.dir, &.{ "--backup", "src.txt", "dest.txt" });
    defer move_result.deinit();
    try testing.expectEqual(@as(?u8, 0), move_result.code);

    const undo_result = runMoveIsolated(tmp.dir, &.{"--undo"});
    defer undo_result.deinit();
    try testing.expectEqual(@as(?u8, 0), undo_result.code);

    // src restored with new content.
    const src_content = try util.readFile(tmp.dir, "src.txt");
    defer testing.allocator.free(src_content);
    try testing.expectEqualStrings("new content", src_content);

    // dest restored with old content (backup reversed).
    const dest_content = try util.readFile(tmp.dir, "dest.txt");
    defer testing.allocator.free(dest_content);
    try testing.expectEqualStrings("old content", dest_content);

    // backup file should be gone.
    try testing.expect(!util.fileExists(tmp.dir, "dest.txt.backup~"));
}

// ============================================================================
// --undo: undo fails when original location is occupied
// ============================================================================
test "undo fails when original location is occupied" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "src.txt", "data");

    const move_result = runMoveIsolated(tmp.dir, &.{ "src.txt", "dest.txt" });
    defer move_result.deinit();
    try testing.expectEqual(@as(?u8, 0), move_result.code);

    // Recreate src.
    try util.writeFile(tmp.dir, "src.txt", "blocker");

    const undo_result = runMoveIsolated(tmp.dir, &.{"--undo"});
    defer undo_result.deinit();
    try testing.expect(undo_result.code != null and undo_result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, undo_result.stderr, "original path already exists") != null);
}

// ============================================================================
// --undo: undo multi-file move
// ============================================================================
test "undo restores all files from multi-move" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "a.txt", "aaa");
    try util.writeFile(tmp.dir, "b.txt", "bbb");
    try tmp.dir.createDir(io, "dest", .default_dir);

    const move_result = runMoveIsolated(tmp.dir, &.{ "a.txt", "b.txt", "dest/" });
    defer move_result.deinit();
    try testing.expectEqual(@as(?u8, 0), move_result.code);

    const undo_result = runMoveIsolated(tmp.dir, &.{"--undo"});
    defer undo_result.deinit();
    try testing.expectEqual(@as(?u8, 0), undo_result.code);

    const a = try util.readFile(tmp.dir, "a.txt");
    defer testing.allocator.free(a);
    try testing.expectEqualStrings("aaa", a);

    const b = try util.readFile(tmp.dir, "b.txt");
    defer testing.allocator.free(b);
    try testing.expectEqualStrings("bbb", b);
}

// ============================================================================
// --undo: short flag -u works
// ============================================================================
test "short flag -u works for move undo" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "short.txt", "short");

    const move_result = runMoveIsolated(tmp.dir, &.{ "short.txt", "moved.txt" });
    defer move_result.deinit();
    try testing.expectEqual(@as(?u8, 0), move_result.code);

    const undo_result = runMoveIsolated(tmp.dir, &.{"-u"});
    defer undo_result.deinit();
    try testing.expectEqual(@as(?u8, 0), undo_result.code);

    try testing.expect(util.fileExists(tmp.dir, "short.txt"));
    try testing.expect(!util.fileExists(tmp.dir, "moved.txt"));
}

test "move refuses a dest that is the src through a symlinked dir" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real");
    try util.writeFile(tmp.dir, "real/f.txt", "precious");
    try tmp.dir.symLink(io, "real", "link", .{});

    // with --trash the dest would be trashed first, which is the src itself
    const result = runMoveWithEnv(tmp.dir, &.{ "--trash", "real/f.txt", "link/f.txt" }, &.{
        .{ .key = "SAFEUTILS_TRASH_DIR", .value = "tr/files" },
        .{ .key = "SAFEUTILS_TRASH_INFO_DIR", .value = "tr/info" },
    });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "src and dest cannot be same location") != null);
    const content = try util.readFile(tmp.dir, "real/f.txt");
    defer testing.allocator.free(content);
    try testing.expectEqualStrings("precious", content);
}

// ============================================================================
// Safety: refuse moves that would clobber src itself
// ============================================================================
test "multi-source with duplicate basenames moves nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "a");
    try tmp.dir.createDirPath(io, "b");
    try tmp.dir.createDirPath(io, "d");
    try util.writeFile(tmp.dir, "a/x", "from a");
    try util.writeFile(tmp.dir, "b/x", "from b");

    const result = runMoveIsolated(tmp.dir, &.{ "-t", "a/x", "b/x", "d/" });
    defer result.deinit();

    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "same dest") != null);
    try testing.expect(util.fileExists(tmp.dir, "a/x"));
    try testing.expect(util.fileExists(tmp.dir, "b/x"));
    try testing.expect(!util.fileExists(tmp.dir, "d/x"));
}

test "trash clobber refuses when dest contains src" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try tmp.dir.createDirPath(io, "a/b");
    try util.writeFile(tmp.dir, "a/b/f", "keep me");

    const result = runMoveIsolated(tmp.dir, &.{ "-t", "a/b/f", "a" });
    defer result.deinit();

    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "dest contains src") != null);
    try testing.expect(util.fileExists(tmp.dir, "a/b/f"));
}

test "backup clobber refuses when src is the dest backup path" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "b", "dest");
    try util.writeFile(tmp.dir, "b.backup~", "src");

    const result = runMoveIsolated(tmp.dir, &.{ "-b", "b.backup~", "b" });
    defer result.deinit();

    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "backup path") != null);
    const src_content = try util.readFile(tmp.dir, "b.backup~");
    defer testing.allocator.free(src_content);
    try testing.expectEqualStrings("src", src_content);
}

test "hard linked dest is refused as the same file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "a.txt", "linked");
    try tmp.dir.hardLink("a.txt", tmp.dir, "b.txt", io, .{});

    const result = runMoveIsolated(tmp.dir, &.{ "-t", "a.txt", "b.txt" });
    defer result.deinit();

    try testing.expect(result.code != null and result.code.? != 0);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "same file") != null);
    try testing.expect(util.fileExists(tmp.dir, "a.txt"));
}

test "case-only rename on a case-insensitive fs renames without clobbering" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try util.writeFile(tmp.dir, "notes.txt", "case");
    // Skip on case-sensitive filesystems, where Notes.txt is a different path.
    if (!util.fileExists(tmp.dir, "NOTES.txt")) return error.SkipZigTest;

    const result = runMoveIsolated(tmp.dir, &.{ "-t", "notes.txt", "Notes.txt" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);
    try testing.expect(std.mem.indexOf(u8, result.stderr, "trashed") == null);

    var buffer: [256]u8 = undefined;
    var iter = tmp.dir.iterate();
    var found_name: []const u8 = "";
    while (try iter.next(io)) |entry| {
        if (std.ascii.eqlIgnoreCase(entry.name, "notes.txt")) {
            @memcpy(buffer[0..entry.name.len], entry.name);
            found_name = buffer[0..entry.name.len];
        }
    }
    try testing.expectEqualStrings("Notes.txt", found_name);
}

test "moves that would clobber a src or the cwd are refused before anything moves" {
    try util.expectRefused(runMoveIsolated, &.{
        .{ .files = &.{ "x/keep", "o/x" }, .cwd = "x", .args = &.{ "-t", "../o/x", "." }, .message = "current dir" },
        .{ .files = &.{ "x/keep", "o/x" }, .cwd = "x", .args = &.{ "-b", "../o/x", "../x" }, .message = "current dir" },
        .{ .files = &.{"f"}, .args = &.{ "-t", "f", "" }, .message = "dest is empty" },
        .{ .files = &.{ "a/f", "d/g" }, .args = &.{ "-t", "a/.", "d/" }, .message = "cannot move '.' or '..'" },
        .{ .files = &.{ "a/x", "d/g" }, .args = &.{ "a", "a/x", "d/" }, .message = "moves before it" },
        .{ .files = &.{ "x", "d/x/z" }, .args = &.{ "-t", "x", "d/x/z", "d/" }, .message = "also remove src" },
        .{ .files = &.{ "x", "d/x/z" }, .args = &.{ "-t", "d/x/z", "x", "d/" }, .message = "also remove src" },
        .{ .files = &.{ "x", "x.backup~/f" }, .args = &.{ "-b", "x.backup~/f", "x" }, .message = "backup path" },
    });
}

test "dest that holds src is refused when spelled with other letter case" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try util.writeFileWithParents(tmp.dir, "Foo/foo", "data");
    try util.writeFileWithParents(tmp.dir, "Bar.backup~", "data");
    try util.writeFileWithParents(tmp.dir, "bar", "dest");
    // Skip on case-sensitive filesystems, where these are different paths.
    if (!util.dirExists(tmp.dir, "foo")) return error.SkipZigTest;

    const inside = runMoveIsolated(tmp.dir, &.{ "-t", "Foo/foo", "foo" });
    defer inside.deinit();
    try testing.expectEqual(@as(?u8, 1), inside.code);
    try util.expectFile(tmp.dir, "Foo/foo", "data");

    const backup = runMoveIsolated(tmp.dir, &.{ "-b", "Bar.backup~", "bar" });
    defer backup.deinit();
    try testing.expectEqual(@as(?u8, 1), backup.code);
    try util.expectFile(tmp.dir, "Bar.backup~", "data");
}

test "undo restores a child and its parent moved by one command" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a/x", "a/y" }) |path| try util.writeFileWithParents(tmp.dir, path, path);
    try tmp.dir.createDir(io, "d", .default_dir);
    const move_result = runMoveIsolated(tmp.dir, &.{ "a/x", "a", "d/" });
    defer move_result.deinit();
    try testing.expectEqual(@as(?u8, 0), move_result.code);
    try util.expectFile(tmp.dir, "d/a/y", "a/y");

    const undo_result = runMoveIsolated(tmp.dir, &.{"--undo"});
    defer undo_result.deinit();
    try testing.expectEqual(@as(?u8, 0), undo_result.code);
    for ([_][]const u8{ "a/x", "a/y" }) |path| try util.expectFile(tmp.dir, path, path);
}

test "an unknown flag stops --undo" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try util.writeFile(tmp.dir, "a", "a");
    const move_result = runMoveIsolated(tmp.dir, &.{ "a", "b" });
    defer move_result.deinit();

    const undo_result = runMoveIsolated(tmp.dir, &.{ "--undo", "--bogus" });
    defer undo_result.deinit();
    try testing.expectEqual(@as(?u8, 1), undo_result.code);
    try util.expectFile(tmp.dir, "b", "a");
}

test "a trailing slash on a symlink src moves the link, and undo puts it back" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try util.writeFileWithParents(tmp.dir, "real/f", "f");
    try tmp.dir.symLink(io, "real", "link", .{});

    const move_result = runMoveIsolated(tmp.dir, &.{ "link/", "moved" });
    defer move_result.deinit();
    try testing.expectEqual(@as(?u8, 0), move_result.code);
    try util.expectFile(tmp.dir, "real/f", "f");
    const stat = try tmp.dir.statFile(io, "moved", .{ .follow_symlinks = false });
    try testing.expectEqual(std.Io.File.Kind.sym_link, stat.kind);

    const undo_result = runMoveIsolated(tmp.dir, &.{"--undo"});
    defer undo_result.deinit();
    try testing.expectEqual(@as(?u8, 0), undo_result.code);
    try util.expectFile(tmp.dir, "link/f", "f");
}

test "a move that fails after clobbering puts dest back" {
    for ([_][]const u8{ "-t", "-b" }) |flag| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        for ([_][]const u8{ "readonly/src", "dest", "dest.backup~" }) |path| try util.writeFileWithParents(tmp.dir, path, path);
        try tmp.dir.setFilePermissions(io, "readonly", .fromMode(0o500), .{});
        defer tmp.dir.setFilePermissions(io, "readonly", .fromMode(0o700), .{}) catch {};

        const result = runMoveIsolated(tmp.dir, &.{ flag, "readonly/src", "dest" });
        defer result.deinit();
        // Root ignores the mode, and then there is nothing to test.
        if (result.code == 0) return error.SkipZigTest;
        try testing.expectEqual(@as(?u8, 1), result.code);
        try testing.expect(std.mem.indexOf(u8, result.stderr, "dest was put back") != null);
        try testing.expect(std.mem.indexOf(u8, result.stderr, "move failed, AccessDenied") != null);
        for ([_][]const u8{ "readonly/src", "dest", "dest.backup~" }) |path| try util.expectFile(tmp.dir, path, path);
    }
}

test "a move of several that fails halfway says how many moved" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "a", "readonly/b", "c", "d/b" }) |path| try util.writeFileWithParents(tmp.dir, path, path);
    try tmp.dir.setFilePermissions(io, "readonly", .fromMode(0o500), .{});
    defer tmp.dir.setFilePermissions(io, "readonly", .fromMode(0o700), .{}) catch {};

    const result = runMoveIsolated(tmp.dir, &.{ "-t", "a", "readonly/b", "c", "d/" });
    defer result.deinit();
    // Root ignores the mode, and then there is nothing to test.
    if (result.code == 0) return error.SkipZigTest;
    try testing.expect(std.mem.indexOf(u8, result.stderr, "moved 1/3 files") != null);
    try util.expectFile(tmp.dir, "d/a", "a");
    try util.expectFile(tmp.dir, "d/b", "d/b");
    try util.expectFile(tmp.dir, "c", "c");
}

test "undo refuses when another item took the name of the backup" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "src", "dest" }) |path| try util.writeFile(tmp.dir, path, path);
    const move_result = runMoveIsolated(tmp.dir, &.{ "-b", "src", "dest" });
    defer move_result.deinit();
    try testing.expectEqual(@as(?u8, 0), move_result.code);
    // Made while the backup still exists, so it can't get the same inode.
    try util.writeFile(tmp.dir, "other", "other");
    try tmp.dir.rename("other", tmp.dir, "dest.backup~", io);

    const undo_result = runMoveIsolated(tmp.dir, &.{"--undo"});
    defer undo_result.deinit();
    try testing.expectEqual(@as(?u8, 1), undo_result.code);
    try testing.expect(std.mem.indexOf(u8, undo_result.stderr, "replaced by a different item") != null);
    try util.expectFile(tmp.dir, "dest", "src");
    try util.expectFile(tmp.dir, "dest.backup~", "other");
}

test "macOS: letter case does not hide an overlap between srcs and dests" {
    if (builtin.os.tag != .macos) return error.SkipZigTest;
    try util.expectRefused(runMoveIsolated, &.{
        .{ .files = &.{ "a/Foo", "b/foo", "d/keep" }, .args = &.{ "a/Foo", "b/foo", "d/" }, .message = "upper/lower case" },
        .{ .files = &.{ "a/Foo", "b/foo", "d/keep" }, .args = &.{ "-t", "a/Foo", "b/foo", "d/" }, .message = "upper/lower case" },
        .{ .files = &.{"dir/f"}, .args = &.{ "DIR", "dir/" }, .message = "into itself" },
        // Backing up dir/DIR first would leave it moved away when the move then fails.
        .{ .files = &.{"dir/dir/f"}, .args = &.{ "-b", "DIR", "dir/dir" }, .message = "into itself" },
        .{ .files = &.{ "dir/f", "d/keep" }, .args = &.{ "DIR", "dir/f", "d/" }, .message = "moves before it" },
    });
}
