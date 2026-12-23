const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Io = std.Io;

pub const io = testing.io;

/// Result from running a CLI binary in a test.
pub const CliResult = struct {
    stderr: []u8,
    stdout: []u8,
    code: ?u8,

    pub fn deinit(self: CliResult) void {
        testing.allocator.free(self.stderr);
        testing.allocator.free(self.stdout);
    }
};

pub const EnvVar = struct {
    key: []const u8,
    value: []const u8,
};

/// Runs a binary at `exe_path` with the given args inside `cwd_dir`.
/// Returns captured stdout, stderr, and exit code.
pub fn runBinary(exe_path: []const u8, cwd_dir: Io.Dir, args: []const []const u8) CliResult {
    return runBinaryWithEnv(exe_path, cwd_dir, args, &.{});
}

pub fn runBinaryWithEnv(exe_path: []const u8, cwd_dir: Io.Dir, args: []const []const u8, env_overrides: []const EnvVar) CliResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);

    argv.append(testing.allocator, exe_path) catch @panic("OOM");
    argv.appendSlice(testing.allocator, args) catch @panic("OOM");

    var env_map = testing.environ.createMap(testing.allocator) catch @panic("failed to read env map");
    defer env_map.deinit();
    // Every binary starts from a sandboxed HOME, XDG and trash so tests never write to the
    // user's real trash or undo logs. Callers' overrides are applied on top.
    applySandboxEnv(&env_map);
    for (env_overrides) |item| {
        env_map.put(item.key, item.value) catch @panic("failed to set env var");
    }

    return runArgv(argv.items, cwd_dir, &env_map) catch @panic("failed to run binary");
}

/// One sandbox per test process. It lives under the zig cache and is never cleaned up,
/// because tests from the same process share it and none of them own its lifetime.
var sandbox_path_buffer: [std.fs.max_path_bytes]u8 = undefined;
var sandbox_path_len: ?usize = null;

fn sandboxPath() []const u8 {
    if (sandbox_path_len) |len| return sandbox_path_buffer[0..len];
    var tmp = testing.tmpDir(.{});
    tmp.dir.createDirPath(io, ".Trash") catch @panic("failed to create sandbox trash dir");
    tmp.dir.createDirPath(io, ".xdg-data/Trash/files") catch @panic("failed to create sandbox trash files dir");
    tmp.dir.createDirPath(io, ".xdg-data/Trash/info") catch @panic("failed to create sandbox trash info dir");
    tmp.dir.createDirPath(io, ".xdg-cache") catch @panic("failed to create sandbox cache dir");
    const len = tmp.dir.realPath(io, &sandbox_path_buffer) catch @panic("failed to resolve sandbox path");
    tmp.dir.close(io);
    sandbox_path_len = len;
    return sandbox_path_buffer[0..len];
}

/// Point HOME, XDG and (on macOS) the trash dir at the shared sandbox.
pub fn applySandboxEnv(env_map: *std.process.Environ.Map) void {
    const sandbox = sandboxPath();
    // An exported info dir would win over the sandboxed trash dir, and the --prune
    // tests would then delete the developer's real .trashinfo files.
    _ = env_map.orderedRemove("SAFEUTILS_TRASH_INFO_DIR");
    const SandboxVar = struct { key: []const u8, sub_path: []const u8 };
    const vars = [_]SandboxVar{
        .{ .key = "HOME", .sub_path = "" },
        .{ .key = "XDG_DATA_HOME", .sub_path = "/.xdg-data" },
        .{ .key = "XDG_CACHE_HOME", .sub_path = "/.xdg-cache" },
    };
    for (vars) |item| {
        const value = std.fmt.allocPrint(testing.allocator, "{s}{s}", .{ sandbox, item.sub_path }) catch @panic("OOM");
        defer testing.allocator.free(value);
        env_map.put(item.key, value) catch @panic("failed to set env var");
    }
    if (builtin.os.tag == .macos) {
        // /usr/bin/trash ignores $HOME, so force the manual trash path into the sandbox.
        const mac_trash = std.fmt.allocPrint(testing.allocator, "{s}/.Trash", .{sandbox}) catch @panic("OOM");
        defer testing.allocator.free(mac_trash);
        env_map.put("SAFEUTILS_TRASH_DIR", mac_trash) catch @panic("failed to set env var");
    }
}

/// Spawn `argv` in `cwd_dir`, collect stdout and stderr, and wait for it to exit.
pub fn runArgv(argv: []const []const u8, cwd_dir: Io.Dir, environ_map: ?*const std.process.Environ.Map) !CliResult {
    const result = try std.process.run(testing.allocator, io, .{
        .argv = argv,
        .cwd = .{ .dir = cwd_dir },
        .environ_map = environ_map,
        .stdout_limit = .limited(64 * 1024),
        .stderr_limit = .limited(64 * 1024),
    });
    const code: ?u8 = switch (result.term) {
        .exited => |c| c,
        else => null,
    };
    return .{
        .stderr = result.stderr,
        .stdout = result.stdout,
        .code = code,
    };
}

/// trash dirs used by runBinaryWithIsolatedTrash, relative to the test cwd
pub const trash_files_dir = switch (builtin.os.tag) {
    .linux => ".xdg-data/Trash/files",
    .macos => ".Trash",
    else => @compileError("os not supported"),
};
pub const trash_info_dir = switch (builtin.os.tag) {
    .linux => ".xdg-data/Trash/info",
    .macos => ".xdg-cache/safeutils/trash",
    else => @compileError("os not supported"),
};

pub fn runBinaryWithIsolatedTrash(exe_path: []const u8, cwd_dir: Io.Dir, args: []const []const u8) CliResult {
    const cwd_abs = realpathAlloc(cwd_dir) catch @panic("failed to resolve cwd path");
    defer testing.allocator.free(cwd_abs);

    const xdg_data_home = std.fmt.allocPrint(testing.allocator, "{s}/.xdg-data", .{cwd_abs}) catch @panic("OOM");
    defer testing.allocator.free(xdg_data_home);

    const xdg_cache_home = std.fmt.allocPrint(testing.allocator, "{s}/.xdg-cache", .{cwd_abs}) catch @panic("OOM");
    defer testing.allocator.free(xdg_cache_home);

    cwd_dir.createDirPath(io, ".xdg-data/Trash/files") catch @panic("failed to create isolated trash files dir");
    cwd_dir.createDirPath(io, ".xdg-data/Trash/info") catch @panic("failed to create isolated trash info dir");
    const mac_trash_dir = std.fmt.allocPrint(testing.allocator, "{s}/.Trash", .{cwd_abs}) catch @panic("OOM");
    defer testing.allocator.free(mac_trash_dir);

    if (builtin.os.tag == .macos) {
        cwd_dir.createDirPath(io, ".Trash") catch @panic("failed to create isolated macOS trash dir");
        // /usr/bin/trash ignores $HOME and would use the real ~/.Trash, so
        // override the trash dir to force the manual (isolated) trash path.
        return runBinaryWithEnv(exe_path, cwd_dir, args, &.{
            .{ .key = "HOME", .value = cwd_abs },
            .{ .key = "XDG_DATA_HOME", .value = xdg_data_home },
            .{ .key = "XDG_CACHE_HOME", .value = xdg_cache_home },
            .{ .key = "SAFEUTILS_TRASH_DIR", .value = mac_trash_dir },
        });
    }

    return runBinaryWithEnv(exe_path, cwd_dir, args, &.{
        .{ .key = "HOME", .value = cwd_abs },
        .{ .key = "XDG_DATA_HOME", .value = xdg_data_home },
        .{ .key = "XDG_CACHE_HOME", .value = xdg_cache_home },
    });
}

/// absolute path of `dir`, caller owns the result (testing.allocator)
pub fn realpathAlloc(dir: Io.Dir) ![]u8 {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try dir.realPath(io, &buffer);
    return testing.allocator.dupe(u8, buffer[0..len]);
}

/// resolve `path` relative to the process cwd into `buffer`
pub fn realpath(path: []const u8, buffer: []u8) ![]u8 {
    const len = try Io.Dir.cwd().realPathFile(io, path, buffer);
    return buffer[0..len];
}

pub fn readLink(dir: Io.Dir, path: []const u8, buffer: []u8) ![]u8 {
    const len = try dir.readLink(io, path, buffer);
    return buffer[0..len];
}

pub fn writeFile(dir: Io.Dir, name: []const u8, content: []const u8) !void {
    try dir.writeFile(io, .{ .sub_path = name, .data = content });
}

pub fn writeExecutable(dir: Io.Dir, name: []const u8, content: []const u8) !void {
    try dir.writeFile(io, .{ .sub_path = name, .data = content, .flags = .{ .permissions = .executable_file } });
}

pub fn readFile(dir: Io.Dir, name: []const u8) ![]u8 {
    return try dir.readFileAlloc(io, name, testing.allocator, .limited(64 * 1024));
}

pub fn fileExists(dir: Io.Dir, path: []const u8) bool {
    _ = dir.statFile(io, path, .{}) catch return false;
    return true;
}

pub fn dirExists(dir: Io.Dir, path: []const u8) bool {
    const stat = dir.statFile(io, path, .{}) catch return false;
    return stat.kind == .directory;
}

/// A command line that must be refused before it changes anything.
pub const RefusalCase = struct {
    /// created with their own path as content
    files: []const []const u8,
    /// dir under the tmp dir to run in
    cwd: []const u8 = ".",
    args: []const []const u8,
    /// part of the error
    message: []const u8,
};

/// Run each case in its own tmp dir and check that it fails with the message and that every
/// file is still where it was, with the same content.
pub fn expectRefused(run: *const fn (cwd_dir: Io.Dir, args: []const []const u8) CliResult, cases: []const RefusalCase) !void {
    for (cases) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        for (case.files) |path| try writeFileWithParents(tmp.dir, path, path);
        var cwd_dir = try tmp.dir.openDir(io, case.cwd, .{});
        defer cwd_dir.close(io);

        const result = run(cwd_dir, case.args);
        defer result.deinit();
        errdefer std.debug.print("case: {s}\nstderr: {s}\n", .{ case.message, result.stderr });
        try testing.expectEqual(@as(?u8, 1), result.code);
        try testing.expect(std.mem.indexOf(u8, result.stderr, case.message) != null);
        for (case.files) |path| try expectFile(tmp.dir, path, path);
    }
}

pub fn writeFileWithParents(dir: Io.Dir, path: []const u8, content: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(io, parent);
    try writeFile(dir, path, content);
}

pub fn expectFile(dir: Io.Dir, path: []const u8, expected: []const u8) !void {
    const content = try readFile(dir, path);
    defer testing.allocator.free(content);
    try testing.expectEqualStrings(expected, content);
}
