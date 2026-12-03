const std = @import("std");
const testing = std.testing;
const fs = std.fs;
const test_config = @import("test_config");
const util = @import("test_util.zig");
const io = util.io;

var resolved_path_buf: [fs.max_path_bytes]u8 = undefined;
var resolved_path_len: ?usize = null;

fn getIiExePath() []const u8 {
    if (resolved_path_len) |len| return resolved_path_buf[0..len];
    const exe_path = @field(test_config, "ii_exe_path");
    const result = util.realpath(exe_path, &resolved_path_buf) catch
        @panic("failed to resolve ii binary path");
    resolved_path_len = result.len;
    return result;
}

fn runIi(cwd_dir: std.Io.Dir, args: []const []const u8) util.CliResult {
    return util.runBinary(getIiExePath(), cwd_dir, args);
}

fn runCommand(cwd_dir: std.Io.Dir, args: []const []const u8) !void {
    const result = try util.runArgv(args, cwd_dir, null);
    defer result.deinit();
    if (result.code == null or result.code.? != 0) return error.TestUnexpectedResult;
}

fn gitHead(cwd_dir: std.Io.Dir) ![]u8 {
    const result = try util.runArgv(&.{ "git", "rev-parse", "HEAD" }, cwd_dir, null);
    testing.allocator.free(result.stderr);
    errdefer testing.allocator.free(result.stdout);
    if (result.code == null or result.code.? != 0) return error.TestUnexpectedResult;
    const trimmed_len = std.mem.trimEnd(u8, result.stdout, "\n").len;
    return testing.allocator.realloc(result.stdout, trimmed_len);
}

/// git repo whose ignored files (build output) do not count as dirty
fn initGitRepo(dir: std.Io.Dir) !void {
    try runCommand(dir, &.{ "git", "init", "-q" });
    try runCommand(dir, &.{ "git", "config", "user.name", "ii test" });
    try runCommand(dir, &.{ "git", "config", "user.email", "ii@test.invalid" });
    try runCommand(dir, &.{ "git", "config", "commit.gpgsign", "false" });
    try runCommand(dir, &.{ "git", "config", "tag.gpgsign", "false" });
    try util.writeFile(dir, ".gitignore", "env.txt\nout/\nzig-out/\ntarget/\n*-args.txt\nfakebin/\nbin/\nstore/\nelsewhere/\ninput.txt\n");
}

fn commitAll(dir: std.Io.Dir) !void {
    try runCommand(dir, &.{ "git", "add", "-A" });
    try runCommand(dir, &.{ "git", "commit", "-qm", "seed" });
}

/// writes the II_* env it was run with to env.txt and makes out/<name>, a
/// script that prints "<name> <II_VERSION> <II_VARIANT>" as they were at build time
const build_script =
    \\env | grep '^II_' | sort > env.txt
    \\mkdir -p out
    \\printf '#!/bin/sh\necho "%s %s %s"\n' "$1" "$II_VERSION" "$II_VARIANT" > "out/$1"
    \\chmod +x "out/$1"
    \\
;

const tool_config =
    \\.{
    \\    .targets = .{
    \\        .tool = .{
    \\            .lang = .cmd,
    \\            .out = "out/tool",
    \\            .variants = .{
    \\                .dev = .{ .args = .{ "sh", "build.sh", "tool" } },
    \\                .release = .{ .args = .{ "sh", "build.sh", "tool" } },
    \\            },
    \\        },
    \\    },
    \\}
    \\
;

fn setupToolRepo(dir: std.Io.Dir) !void {
    try initGitRepo(dir);
    try util.writeFile(dir, "build.sh", build_script);
    try util.writeFile(dir, "ii.zon", tool_config);
    try commitAll(dir);
}

fn expectContains(haystack: []const u8, needle: []const u8) !void {
    if (std.mem.indexOf(u8, haystack, needle) == null) {
        std.debug.print("expected to find:\n{s}\nin:\n{s}\n", .{ needle, haystack });
        return error.TestExpectedContains;
    }
}

test "help flag prints help text" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runIi(tmp.dir, &.{"-h"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);
    try expectContains(result.stderr, "Usage: ii");
}

test "unknown flag is an error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const result = runIi(tmp.dir, &.{"--nope"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "unknown long flag: --nope");
}

test "missing ii.zon is an error and the search stops at the git root" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try initGitRepo(tmp.dir);

    const result = runIi(tmp.dir, &.{});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "no ii.zon found");
}

test "lists targets with their release" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try initGitRepo(tmp.dir);
    try util.writeFile(tmp.dir, "ii.zon",
        \\.{
        \\    .targets = .{
        \\        .alpha = .{ .lang = .zig },
        \\        .@"beta-long" = .{ .lang = .rust },
        \\    },
        \\}
    );
    try util.writeFile(tmp.dir, "ii-release.zon",
        \\.{ .alpha = .{ .version = "1.2.3", .desc = "first cut", .date = "26.01.02 03:04" } }
    );

    const result = runIi(tmp.dir, &.{});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);
    try expectContains(result.stderr, "  alpha      zig   1.2.3 (26.01.02 03:04) 'first cut'\n");
    try expectContains(result.stderr, "  beta-long  rust  unreleased\n");
}

test "finds ii.zon from a subdir" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try setupToolRepo(tmp.dir);
    try tmp.dir.createDirPath(io, "deep/sub");
    var sub = try tmp.dir.openDir(io, "deep/sub", .{});
    defer sub.close(io);

    const result = runIi(sub, &.{"tool"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);
    // build runs from the ii.zon dir, not the cwd
    try testing.expect(util.fileExists(tmp.dir, "out/tool"));
    try testing.expect(!util.fileExists(sub, "out/tool"));
}

test "dev build passes II_ env and reports the output" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try setupToolRepo(tmp.dir);

    const result = runIi(tmp.dir, &.{"tool"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);
    try expectContains(result.stderr, "tool (dev): sh build.sh tool\n");
    try expectContains(result.stderr, "tool (dev) > out/tool\n");

    const env = try util.readFile(tmp.dir, "env.txt");
    defer testing.allocator.free(env);
    const head = try gitHead(tmp.dir);
    defer testing.allocator.free(head);
    const commit_line = try std.fmt.allocPrint(testing.allocator, "II_COMMIT={s}\n", .{head});
    defer testing.allocator.free(commit_line);

    try expectContains(env, commit_line);
    try expectContains(env, "II_DESC=dev\n");
    try expectContains(env, "II_DIRTY=0\n");
    try expectContains(env, "II_VARIANT=dev\n");
    try expectContains(env, "II_VERSION=0.0.0\n");
    try expectContains(env, "II_DATE=");
}

test "dev build uses the released version" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try setupToolRepo(tmp.dir);
    try util.writeFile(tmp.dir, "ii-release.zon",
        \\.{ .tool = .{ .version = "2.0.1", .desc = "big one", .date = "26.01.02 03:04" } }
    );
    try commitAll(tmp.dir);

    const result = runIi(tmp.dir, &.{"tool"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);

    const env = try util.readFile(tmp.dir, "env.txt");
    defer testing.allocator.free(env);
    try expectContains(env, "II_VERSION=2.0.1\n");
    try expectContains(env, "II_DESC=dev\n");
}

test "uncommitted changes set II_DIRTY=1" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try setupToolRepo(tmp.dir);
    try util.writeFile(tmp.dir, "new.txt", "wip");

    const result = runIi(tmp.dir, &.{"tool"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);

    const env = try util.readFile(tmp.dir, "env.txt");
    defer testing.allocator.free(env);
    try expectContains(env, "II_DIRTY=1\n");
}

test "outside a git repo the commit is unknown" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // tmp dirs live inside this repo's .zig-cache, so make the tmp dir its own
    // repo root without a HEAD commit
    try runCommand(tmp.dir, &.{ "git", "init", "-q" });
    try util.writeFile(tmp.dir, "build.sh", build_script);
    try util.writeFile(tmp.dir, "ii.zon", tool_config);

    const result = runIi(tmp.dir, &.{"tool"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);

    const env = try util.readFile(tmp.dir, "env.txt");
    defer testing.allocator.free(env);
    try expectContains(env, "II_COMMIT=unknown\n");
    try expectContains(env, "II_DIRTY=0\n");
}

test "a failed build stops and skips the remaining targets" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try initGitRepo(tmp.dir);
    try util.writeFile(tmp.dir, "build.sh", build_script);
    try util.writeFile(tmp.dir, "ii.zon",
        \\.{
        \\    .targets = .{
        \\        .broken = .{
        \\            .lang = .cmd,
        \\            .out = "out/broken",
        \\            .variants = .{
        \\                .dev = .{ .args = .{ "sh", "-c", "exit 3" } },
        \\                .release = .{ .args = .{ "sh", "-c", "exit 3" } },
        \\            },
        \\        },
        \\        .ok = .{
        \\            .lang = .cmd,
        \\            .out = "out/ok",
        \\            .variants = .{
        \\                .dev = .{ .args = .{ "sh", "build.sh", "ok" } },
        \\                .release = .{ .args = .{ "sh", "build.sh", "ok" } },
        \\            },
        \\        },
        \\    },
        \\}
    );
    try commitAll(tmp.dir);

    const result = runIi(tmp.dir, &.{ "broken", "ok" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "broken: build failed ('sh' exited with status 3)");
    try expectContains(result.stderr, "skipped: ok");
    try testing.expect(!util.fileExists(tmp.dir, "out/ok"));
}

test "an unknown target builds nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try setupToolRepo(tmp.dir);

    const result = runIi(tmp.dir, &.{ "tool", "nope" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "unknown target: nope (targets: tool)");
    try testing.expect(!util.fileExists(tmp.dir, "env.txt"));
}

test "a build that leaves no output is an error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try initGitRepo(tmp.dir);
    try util.writeFile(tmp.dir, "ii.zon",
        \\.{
        \\    .targets = .{
        \\        .ghost = .{
        \\            .lang = .cmd,
        \\            .out = "out/ghost",
        \\            .variants = .{ .dev = .{ .args = .{"true"} }, .release = .{ .args = .{"true"} } },
        \\        },
        \\    },
        \\}
    );
    try commitAll(tmp.dir);

    const result = runIi(tmp.dir, &.{"ghost"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "ghost: build finished but out/ghost was not found");
}

test "a missing build tool is an error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try initGitRepo(tmp.dir);
    try util.writeFile(tmp.dir, "ii.zon",
        \\.{
        \\    .targets = .{
        \\        .gone = .{
        \\            .lang = .cmd,
        \\            .out = "out/gone",
        \\            .variants = .{
        \\                .dev = .{ .args = .{"ii-test-no-such-tool"} },
        \\                .release = .{ .args = .{"ii-test-no-such-tool"} },
        \\            },
        \\        },
        \\    },
        \\}
    );

    const result = runIi(tmp.dir, &.{"gone"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "gone: 'ii-test-no-such-tool' not found");
}

test "zon syntax errors report the location" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try initGitRepo(tmp.dir);
    try util.writeFile(tmp.dir, "ii.zon", ".{ .targets = .{ .a = } }");

    const result = runIi(tmp.dir, &.{});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "ii.zon:1:");
}

test "unknown fields in ii.zon are errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try initGitRepo(tmp.dir);

    try util.writeFile(tmp.dir, "ii.zon", ".{ .targets = .{ .a = .{ .lang = .zig, .colour = 1 } } }");
    const field_result = runIi(tmp.dir, &.{});
    defer field_result.deinit();
    try testing.expectEqual(@as(?u8, 1), field_result.code);
    try expectContains(field_result.stderr, "colour");

    try util.writeFile(tmp.dir, "ii.zon", ".{ .targetz = .{} }");
    const root_result = runIi(tmp.dir, &.{});
    defer root_result.deinit();
    try testing.expectEqual(@as(?u8, 1), root_result.code);
    try expectContains(root_result.stderr, "ii.zon:1:5: error: unknown field 'targetz', expected 'targets'");
}

test "cmd targets need args and out, and names must be plain" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try initGitRepo(tmp.dir);
    try util.writeFile(tmp.dir, "ii.zon",
        \\.{
        \\    .targets = .{
        \\        .bare = .{ .lang = .cmd },
        \\        .@"../up" = .{ .lang = .zig },
        \\    },
        \\}
    );

    const result = runIi(tmp.dir, &.{});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "target bare: .lang = .cmd needs .out");
    try expectContains(result.stderr, "target bare: .lang = .cmd needs .variants.dev.args");
    try expectContains(result.stderr, "target bare: .lang = .cmd needs .variants.release.args");
    try expectContains(result.stderr, "invalid target name '../up'");
}

test "zig and rust targets run zig build and cargo build with default args" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try initGitRepo(tmp.dir);
    try tmp.dir.createDirPath(io, "fakebin");
    // fake toolchains record their args and leave the default output behind
    try util.writeExecutable(tmp.dir, "fakebin/zig",
        \\#!/bin/sh
        \\echo "$@" > zig-args.txt
        \\mkdir -p zig-out/bin && printf bin > zig-out/bin/zz
        \\
    );
    try util.writeExecutable(tmp.dir, "fakebin/cargo",
        \\#!/bin/sh
        \\echo "$@" > cargo-args.txt
        \\mkdir -p target/debug && printf bin > target/debug/rr
        \\
    );
    try util.writeFile(tmp.dir, "ii.zon",
        \\.{
        \\    .targets = .{
        \\        .zz = .{ .lang = .zig },
        \\        .rr = .{ .lang = .rust },
        \\    },
        \\}
    );
    try commitAll(tmp.dir);

    var fakebin_dir = try tmp.dir.openDir(io, "fakebin", .{});
    defer fakebin_dir.close(io);
    const fakebin = try util.realpathAlloc(fakebin_dir);
    defer testing.allocator.free(fakebin);
    var env_map = try testing.environ.createMap(testing.allocator);
    defer env_map.deinit();
    const path = try std.fmt.allocPrint(testing.allocator, "{s}:{s}", .{ fakebin, env_map.get("PATH") orelse "/usr/bin:/bin" });
    defer testing.allocator.free(path);

    const result = util.runBinaryWithEnv(getIiExePath(), tmp.dir, &.{ "zz", "rr" }, &.{
        .{ .key = "PATH", .value = path },
    });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);
    try expectContains(result.stderr, "zz (dev) > zig-out/bin/zz\n");
    try expectContains(result.stderr, "rr (dev) > target/debug/rr\n");

    const zig_args = try util.readFile(tmp.dir, "zig-args.txt");
    defer testing.allocator.free(zig_args);
    try testing.expectEqualStrings("build\n", zig_args);

    const cargo_args = try util.readFile(tmp.dir, "cargo-args.txt");
    defer testing.allocator.free(cargo_args);
    try testing.expectEqualStrings("build --bin rr\n", cargo_args);
}

// ---------------------------------------------------------------- install, undo, history, list

/// bin dir and store inside a tmp dir, so tests never touch the real ones
const Isolated = struct {
    root: []u8,
    bin: []u8,
    store: []u8,

    fn init(dir: std.Io.Dir) !Isolated {
        const root = try util.realpathAlloc(dir);
        return .{
            .root = root,
            .bin = try std.fmt.allocPrint(testing.allocator, "{s}/bin", .{root}),
            .store = try std.fmt.allocPrint(testing.allocator, "{s}/store", .{root}),
        };
    }

    fn deinit(self: Isolated) void {
        testing.allocator.free(self.root);
        testing.allocator.free(self.bin);
        testing.allocator.free(self.store);
    }

    fn run(self: Isolated, cwd_dir: std.Io.Dir, args: []const []const u8) util.CliResult {
        return util.runBinaryWithEnv(getIiExePath(), cwd_dir, args, &.{
            .{ .key = "HOME", .value = self.root },
            .{ .key = "SAFEUTILS_II_BIN_DIR", .value = self.bin },
            .{ .key = "SAFEUTILS_II_STORE_DIR", .value = self.store },
        });
    }
};

fn writeRelease(dir: std.Io.Dir, version: []const u8) !void {
    const content = try std.fmt.allocPrint(testing.allocator, ".{{ .tool = .{{ .version = \"{s}\", .desc = \"release {s}\", .date = \"26.01.02 03:04\" }} }}\n", .{ version, version });
    defer testing.allocator.free(content);
    try util.writeFile(dir, "ii-release.zon", content);
    try commitAll(dir);
}

/// stdout of running an installed bin, trimmed
fn runInstalled(dir: std.Io.Dir, path: []const u8) ![]u8 {
    const result = try util.runArgv(&.{path}, dir, null);
    testing.allocator.free(result.stderr);
    errdefer testing.allocator.free(result.stdout);
    if (result.code == null or result.code.? != 0) return error.TestUnexpectedResult;
    const trimmed_len = std.mem.trimEnd(u8, result.stdout, "\n").len;
    return testing.allocator.realloc(result.stdout, trimmed_len);
}

fn expectInstalledOutput(dir: std.Io.Dir, path: []const u8, expected: []const u8) !void {
    const output = try runInstalled(dir, path);
    defer testing.allocator.free(output);
    try testing.expectEqualStrings(expected, output);
}

fn isSymlink(dir: std.Io.Dir, path: []const u8) bool {
    const stat = dir.statFile(io, path, .{ .follow_symlinks = false }) catch return false;
    return stat.kind == .sym_link;
}

fn expectSuccess(result: util.CliResult) !void {
    if (result.code == null or result.code.? != 0) {
        std.debug.print("ii failed ({?d}):\n{s}\n", .{ result.code, result.stderr });
        return error.TestUnexpectedResult;
    }
}

test "install links the release build from the store" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try writeRelease(tmp.dir, "1.0.0");

    const result = iso.run(tmp.dir, &.{ "tool", "--install" });
    defer result.deinit();
    try expectSuccess(result);

    const head = try gitHead(tmp.dir);
    defer testing.allocator.free(head);
    const expected_link = try std.fmt.allocPrint(testing.allocator, "{s}/tool/1.0.0-{s}/tool", .{ iso.store, head[0..8] });
    defer testing.allocator.free(expected_link);

    var link_buffer: [fs.max_path_bytes]u8 = undefined;
    try testing.expectEqualStrings(expected_link, try util.readLink(tmp.dir, "bin/tool", &link_buffer));
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 1.0.0 release");

    const env = try util.readFile(tmp.dir, "env.txt");
    defer testing.allocator.free(env);
    try expectContains(env, "II_DESC=release 1.0.0\n");
    try expectContains(env, "II_DATE=26.01.02 03:04\n");
    try expectContains(env, "II_VARIANT=release\n");

    const meta_path = try std.fmt.allocPrint(testing.allocator, "store/tool/1.0.0-{s}/meta.zon", .{head[0..8]});
    defer testing.allocator.free(meta_path);
    const meta = try util.readFile(tmp.dir, meta_path);
    defer testing.allocator.free(meta);
    try expectContains(meta, ".desc = \"release 1.0.0\"");
    try expectContains(meta, head);
}

test "install needs a release and a clean working tree" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);

    const no_release = iso.run(tmp.dir, &.{ "tool", "--install" });
    defer no_release.deinit();
    try testing.expectEqual(@as(?u8, 1), no_release.code);
    try expectContains(no_release.stderr, "tool: no release in ii-release.zon");

    try writeRelease(tmp.dir, "1.0.0");
    try util.writeFile(tmp.dir, "wip.txt", "wip");
    const dirty = iso.run(tmp.dir, &.{ "tool", "--install" });
    defer dirty.deinit();
    try testing.expectEqual(@as(?u8, 1), dirty.code);
    try expectContains(dirty.stderr, "--install needs a clean working tree");

    try testing.expect(!util.fileExists(tmp.dir, "bin/tool"));
    try testing.expect(!util.fileExists(tmp.dir, "env.txt"));
}

test "reinstalling the same release reuses the store" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try writeRelease(tmp.dir, "1.0.0");

    const first = iso.run(tmp.dir, &.{ "tool", "--install" });
    defer first.deinit();
    try expectSuccess(first);
    const second = iso.run(tmp.dir, &.{ "tool", "--install" });
    defer second.deinit();
    try expectSuccess(second);
    try expectContains(second.stderr, "is already in the store");

    const history = iso.run(tmp.dir, &.{ "tool", "--history" });
    defer history.deinit();
    try expectSuccess(history);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, history.stderr, "1.0.0-"));
}

test "undo steps back through versions and then removes the link" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);

    try writeRelease(tmp.dir, "1.0.0");
    const install_1 = iso.run(tmp.dir, &.{ "tool", "--install" });
    defer install_1.deinit();
    try expectSuccess(install_1);

    try writeRelease(tmp.dir, "1.1.0");
    const install_2 = iso.run(tmp.dir, &.{ "tool", "-i" });
    defer install_2.deinit();
    try expectSuccess(install_2);
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 1.1.0 release");

    const history = iso.run(tmp.dir, &.{ "tool", "--history" });
    defer history.deinit();
    try expectSuccess(history);
    // newest first, current marked
    const newest = std.mem.indexOf(u8, history.stderr, "* 1.1.0-") orelse return error.TestExpectedContains;
    const older = std.mem.indexOf(u8, history.stderr, "  1.0.0-") orelse return error.TestExpectedContains;
    try testing.expect(newest < older);

    const undo_1 = iso.run(tmp.dir, &.{ "tool", "--undo" });
    defer undo_1.deinit();
    try expectSuccess(undo_1);
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 1.0.0 release");

    const undo_2 = iso.run(tmp.dir, &.{ "tool", "-u" });
    defer undo_2.deinit();
    try expectSuccess(undo_2);
    try expectContains(undo_2.stderr, "removed");
    try testing.expect(!util.fileExists(tmp.dir, "bin/tool"));

    const undo_3 = iso.run(tmp.dir, &.{ "tool", "--undo" });
    defer undo_3.deinit();
    try expectSuccess(undo_3);
    try expectContains(undo_3.stderr, "tool: nothing to undo");

    // builds stay in the store
    try testing.expect(util.dirExists(tmp.dir, "store/tool"));
}

test "install keeps a file it did not put there and undo puts it back" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try writeRelease(tmp.dir, "1.0.0");
    try tmp.dir.createDirPath(io, "bin");
    try util.writeExecutable(tmp.dir, "bin/tool", "#!/bin/sh\necho original\n");

    const install = iso.run(tmp.dir, &.{ "tool", "--install" });
    defer install.deinit();
    try expectSuccess(install);
    try expectContains(install.stderr, "moved the existing");
    try testing.expect(isSymlink(tmp.dir, "bin/tool"));
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 1.0.0 release");

    const undo = iso.run(tmp.dir, &.{ "tool", "--undo" });
    defer undo.deinit();
    try expectSuccess(undo);
    try testing.expect(!isSymlink(tmp.dir, "bin/tool"));
    try expectInstalledOutput(tmp.dir, "bin/tool", "original");

    // the original is no longer tracked
    const list = iso.run(tmp.dir, &.{"--list"});
    defer list.deinit();
    try expectSuccess(list);
    try expectContains(list.stderr, "nothing installed by ii");
}

test "a failed install build leaves the bin dir alone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try initGitRepo(tmp.dir);
    try util.writeFile(tmp.dir, "ii.zon",
        \\.{
        \\    .targets = .{
        \\        .tool = .{
        \\            .lang = .cmd,
        \\            .out = "out/tool",
        \\            .variants = .{
        \\                .dev = .{ .args = .{ "sh", "-c", "exit 1" } },
        \\                .release = .{ .args = .{ "sh", "-c", "exit 1" } },
        \\            },
        \\        },
        \\    },
        \\}
    );
    try writeRelease(tmp.dir, "1.0.0");
    try tmp.dir.createDirPath(io, "bin");
    try util.writeExecutable(tmp.dir, "bin/tool", "#!/bin/sh\necho original\n");

    const result = iso.run(tmp.dir, &.{ "tool", "--install" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "tool: build failed");
    try testing.expect(!isSymlink(tmp.dir, "bin/tool"));
    try expectInstalledOutput(tmp.dir, "bin/tool", "original");
    try testing.expect(!util.fileExists(tmp.dir, "store/installed.zon"));
}

test "dev install goes to <bin>-dev and allows uncommitted changes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try util.writeFile(tmp.dir, "wip.txt", "wip");

    const result = iso.run(tmp.dir, &.{ "tool", "--install", "--dev" });
    defer result.deinit();
    try expectSuccess(result);
    try expectInstalledOutput(tmp.dir, "bin/tool-dev", "tool 0.0.0 dev");
    try testing.expect(!util.fileExists(tmp.dir, "bin/tool"));

    const history = iso.run(tmp.dir, &.{ "tool", "--history", "--dev" });
    defer history.deinit();
    try expectSuccess(history);
    try expectContains(history.stderr, "* dev-");
    try expectContains(history.stderr, "-dirty-");

    const undo = iso.run(tmp.dir, &.{ "tool", "-ud" });
    defer undo.deinit();
    try expectSuccess(undo);
    try testing.expect(!util.fileExists(tmp.dir, "bin/tool-dev"));
}

test "undo and history work by bin name from outside the repo" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try writeRelease(tmp.dir, "1.0.0");
    const install = iso.run(tmp.dir, &.{ "tool", "--install" });
    defer install.deinit();
    try expectSuccess(install);

    var other = testing.tmpDir(.{});
    defer other.cleanup();
    try runCommand(other.dir, &.{ "git", "init", "-q" });

    const history = iso.run(other.dir, &.{ "tool", "--history" });
    defer history.deinit();
    try expectSuccess(history);
    try expectContains(history.stderr, "* 1.0.0-");

    const undo = iso.run(other.dir, &.{ "tool", "--undo" });
    defer undo.deinit();
    try expectSuccess(undo);
    try testing.expect(!util.fileExists(tmp.dir, "bin/tool"));

    const missing = iso.run(other.dir, &.{ "nope", "--history" });
    defer missing.deinit();
    try testing.expectEqual(@as(?u8, 1), missing.code);
    try expectContains(missing.stderr, "nope: not installed by ii");
}

test "list shows everything installed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try writeRelease(tmp.dir, "1.0.0");

    const install = iso.run(tmp.dir, &.{ "tool", "--install" });
    defer install.deinit();
    try expectSuccess(install);
    const install_dev = iso.run(tmp.dir, &.{ "tool", "--install", "--dev" });
    defer install_dev.deinit();
    try expectSuccess(install_dev);

    const list = iso.run(tmp.dir, &.{"--list"});
    defer list.deinit();
    try expectSuccess(list);
    try expectContains(list.stderr, "  tool      1.0.0-");
    try expectContains(list.stderr, "  tool-dev  dev-");
    try expectContains(list.stderr, iso.root);
}

test "installing a bin another repo installed needs --force" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try writeRelease(tmp.dir, "1.0.0");
    const install = iso.run(tmp.dir, &.{ "tool", "--install" });
    defer install.deinit();
    try expectSuccess(install);

    var other = testing.tmpDir(.{});
    defer other.cleanup();
    try setupToolRepo(other.dir);
    try writeRelease(other.dir, "9.0.0");

    const refused = iso.run(other.dir, &.{ "tool", "--install" });
    defer refused.deinit();
    try testing.expectEqual(@as(?u8, 1), refused.code);
    try expectContains(refused.stderr, "tool: already installed by target tool in");
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 1.0.0 release");

    const forced = iso.run(other.dir, &.{ "tool", "--install", "--force" });
    defer forced.deinit();
    try expectSuccess(forced);
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 9.0.0 release");
}

test "undo will not touch a bin that was changed outside ii" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try writeRelease(tmp.dir, "1.0.0");
    const install = iso.run(tmp.dir, &.{ "tool", "--install" });
    defer install.deinit();
    try expectSuccess(install);

    try tmp.dir.deleteFile(io, "bin/tool");
    try util.writeExecutable(tmp.dir, "bin/tool", "#!/bin/sh\necho hand made\n");

    const undo = iso.run(tmp.dir, &.{ "tool", "--undo" });
    defer undo.deinit();
    try testing.expectEqual(@as(?u8, 1), undo.code);
    try expectContains(undo.stderr, "was changed outside ii, not touching it");
    try expectInstalledOutput(tmp.dir, "bin/tool", "hand made");
}

test "a corrupt installed.zon is an error and is left alone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try tmp.dir.createDirPath(io, "store");
    try util.writeFile(tmp.dir, "store/installed.zon", ".{ .tool = ");

    const result = iso.run(tmp.dir, &.{"--list"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "installed.zon:1:");
    try expectContains(result.stderr, "ii will not reset it");

    const content = try util.readFile(tmp.dir, "store/installed.zon");
    defer testing.allocator.free(content);
    try testing.expectEqualStrings(".{ .tool = ", content);
}

test "conflicting and misplaced flags are errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();

    const cases = [_]struct { args: []const []const u8, message: []const u8 }{
        .{ .args = &.{ "tool", "--install", "--undo" }, .message = "can't be combined" },
        .{ .args = &.{ "tool", "--dev" }, .message = "--dev goes with" },
        .{ .args = &.{ "tool", "--force" }, .message = "--force goes with --install" },
        .{ .args = &.{ "tool", "--list" }, .message = "--list takes no targets" },
        .{ .args = &.{"--install"}, .message = "--install needs a target" },
        .{ .args = &.{"--bin-dir"}, .message = "--bin-dir value missing" },
    };
    for (cases) |case| {
        const result = iso.run(tmp.dir, case.args);
        defer result.deinit();
        try testing.expectEqual(@as(?u8, 1), result.code);
        try expectContains(result.stderr, case.message);
    }
}

// ---------------------------------------------------------------- release

/// run ii with `input` on stdin (via a file, so prompts see a closed pipe after it)
fn runWithInput(iso: Isolated, cwd_dir: std.Io.Dir, args: []const []const u8, input: []const u8) !util.CliResult {
    try util.writeFile(cwd_dir, "input.txt", input);
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "sh", "-c", "exec \"$0\" \"$@\" < input.txt", getIiExePath() });
    try argv.appendSlice(testing.allocator, args);

    var env_map = try testing.environ.createMap(testing.allocator);
    defer env_map.deinit();
    try env_map.put("HOME", iso.root);
    try env_map.put("SAFEUTILS_II_BIN_DIR", iso.bin);
    try env_map.put("SAFEUTILS_II_STORE_DIR", iso.store);
    return util.runArgv(argv.items, cwd_dir, &env_map);
}

fn gitOutput(dir: std.Io.Dir, args: []const []const u8) ![]u8 {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.append(testing.allocator, "git");
    try argv.appendSlice(testing.allocator, args);
    const result = try util.runArgv(argv.items, dir, null);
    testing.allocator.free(result.stderr);
    errdefer testing.allocator.free(result.stdout);
    if (result.code == null or result.code.? != 0) return error.TestUnexpectedResult;
    const trimmed_len = std.mem.trimEnd(u8, result.stdout, "\n").len;
    return testing.allocator.realloc(result.stdout, trimmed_len);
}

fn expectGitOutput(dir: std.Io.Dir, args: []const []const u8, expected: []const u8) !void {
    const output = try gitOutput(dir, args);
    defer testing.allocator.free(output);
    try testing.expectEqualStrings(expected, output);
}

fn tagExists(dir: std.Io.Dir, tag: []const u8) !bool {
    const ref = try std.fmt.allocPrint(testing.allocator, "refs/tags/{s}", .{tag});
    defer testing.allocator.free(ref);
    const result = try util.runArgv(&.{ "git", "rev-parse", "-q", "--verify", ref }, dir, null);
    defer result.deinit();
    return result.code != null and result.code.? == 0;
}

/// assert nothing about git changed: same HEAD, clean tree
fn expectGitUnchanged(dir: std.Io.Dir, head_before: []const u8) !void {
    const head = try gitHead(dir);
    defer testing.allocator.free(head);
    try testing.expectEqualStrings(head_before, head);
    try expectGitOutput(dir, &.{ "status", "--porcelain" }, "");
}

fn toolConfigWithRelease(comptime release_args: []const u8, comptime extra: []const u8) []const u8 {
    return 
    \\.{
    \\    .targets = .{
    \\        .tool = .{
    \\            .lang = .cmd,
    \\            .out = "out/tool",
    \\            .variants = .{
    \\                .dev = .{ .args = .{ "sh", "build.sh", "tool" } },
    \\                .release = .{ .args = .{ 
    ++ release_args ++
        \\ } },
        \\            },
        \\
    ++ extra ++
        \\        },
        \\    },
        \\}
        \\
    ;
}

fn setupRepoWithConfig(dir: std.Io.Dir, config: []const u8) !void {
    try initGitRepo(dir);
    try util.writeFile(dir, "build.sh", build_script);
    try util.writeFile(dir, "ii.zon", config);
    try commitAll(dir);
}

test "release prompts, commits, tags, builds with the commit, and installs" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);

    const result = try runWithInput(iso, tmp.dir, &.{ "tool", "--release" }, "\nfirst cut\n");
    defer result.deinit();
    try expectSuccess(result);
    try expectContains(result.stderr, "tool: no release yet");
    try expectContains(result.stderr, "tool version [0.1.0]: ");
    try expectContains(result.stderr, "tool: released 0.1.0");

    const release_file = try util.readFile(tmp.dir, "ii-release.zon");
    defer testing.allocator.free(release_file);
    try expectContains(release_file, ".version = \"0.1.0\"");
    try expectContains(release_file, ".desc = \"first cut\"");

    const head = try gitHead(tmp.dir);
    defer testing.allocator.free(head);
    try expectGitOutput(tmp.dir, &.{ "log", "-1", "--format=%s" }, "tool 0.1.0: first cut");
    try expectGitOutput(tmp.dir, &.{ "status", "--porcelain" }, "");
    try expectGitOutput(tmp.dir, &.{ "rev-list", "-n", "1", "tool-v0.1.0" }, head);

    // the last build (the installed one) is stamped with the release commit
    const env = try util.readFile(tmp.dir, "env.txt");
    defer testing.allocator.free(env);
    const commit_line = try std.fmt.allocPrint(testing.allocator, "II_COMMIT={s}\n", .{head});
    defer testing.allocator.free(commit_line);
    try expectContains(env, commit_line);
    try expectContains(env, "II_DESC=first cut\n");

    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 0.1.0 release");
}

test "release defaults to the next patch and re-asks for bad versions" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try writeRelease(tmp.dir, "1.2.3");

    const result = try runWithInput(iso, tmp.dir, &.{ "tool", "-r" }, "1.0.0\nabc\n\n\nfixes\n");
    defer result.deinit();
    try expectSuccess(result);
    try expectContains(result.stderr, "tool: last release 1.2.3 (26.01.02 03:04) 'release 1.2.3'");
    try expectContains(result.stderr, "tool version [1.2.4]: ");
    try expectContains(result.stderr, "the version must be greater than 1.2.3");
    try expectContains(result.stderr, "the version must look like 1.2.3");
    try expectContains(result.stderr, "a short description is needed");
    try expectGitOutput(tmp.dir, &.{ "log", "-1", "--format=%s" }, "tool 1.2.4: fixes");
    try testing.expect(try tagExists(tmp.dir, "tool-v1.2.4"));
}

test "release without a desc changes nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    const head = try gitHead(tmp.dir);
    defer testing.allocator.free(head);

    const result = try runWithInput(iso, tmp.dir, &.{ "tool", "--release" }, "2.0.0\n");
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "tool: no desc given");
    try expectGitUnchanged(tmp.dir, head);
    try testing.expect(!util.fileExists(tmp.dir, "env.txt"));
}

test "release needs a clean working tree" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try util.writeFile(tmp.dir, "wip.txt", "wip");

    const result = try runWithInput(iso, tmp.dir, &.{ "tool", "--release" }, "\nx\n");
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "--release needs a clean working tree");
    try testing.expect(std.mem.indexOf(u8, result.stderr, "version") == null);
}

test "a failed check build or test commits nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupRepoWithConfig(tmp.dir, toolConfigWithRelease(
        \\"sh", "build.sh", "tool"
    ,
        \\            .test_args = .{ "sh", "-c", "exit 4" },
    ));
    const head = try gitHead(tmp.dir);
    defer testing.allocator.free(head);

    const result = try runWithInput(iso, tmp.dir, &.{ "tool", "--release" }, "\nx\n");
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "tool (test): sh -c 'exit 4'");
    try expectContains(result.stderr, "tool: test failed ('sh' exited with status 4)");
    try expectGitUnchanged(tmp.dir, head);
    try testing.expect(!try tagExists(tmp.dir, "tool-v0.1.0"));
    try testing.expect(!util.fileExists(tmp.dir, "bin/tool"));

    // the tests saw the pending stamp
    const env = try util.readFile(tmp.dir, "env.txt");
    defer testing.allocator.free(env);
    try expectContains(env, "II_COMMIT=pending\n");
}

test "a failed real build rolls back the release commit and tag" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    // builds while the commit is pending, fails once it is real
    try setupRepoWithConfig(tmp.dir, toolConfigWithRelease(
        \\"sh", "-c", "test \"$II_COMMIT\" = pending && sh build.sh tool"
    , ""));
    try writeRelease(tmp.dir, "1.0.0");
    const original = try util.readFile(tmp.dir, "ii-release.zon");
    defer testing.allocator.free(original);
    const head = try gitHead(tmp.dir);
    defer testing.allocator.free(head);

    const result = try runWithInput(iso, tmp.dir, &.{ "tool", "--release" }, "\nnope\n");
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "tool: build failed");
    try expectContains(result.stderr, "tool: rolled back");
    try expectGitUnchanged(tmp.dir, head);
    try testing.expect(!try tagExists(tmp.dir, "tool-v1.0.1"));

    const after = try util.readFile(tmp.dir, "ii-release.zon");
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(original, after);
    try testing.expect(!util.fileExists(tmp.dir, "bin/tool"));
}

test "a build that changes tracked files stops the release" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try util.writeFile(tmp.dir, "README.txt", "readme\n");
    try setupRepoWithConfig(tmp.dir, toolConfigWithRelease(
        \\"sh", "-c", "sh build.sh tool && echo generated >> README.txt"
    , ""));
    const head = try gitHead(tmp.dir);
    defer testing.allocator.free(head);

    const result = try runWithInput(iso, tmp.dir, &.{ "tool", "--release" }, "\nx\n");
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "tool: the build changed files tracked by git, nothing was committed");
    try expectContains(result.stderr, "M README.txt");
    try expectGitOutput(tmp.dir, &.{ "rev-parse", "HEAD" }, head);
    try testing.expect(!util.fileExists(tmp.dir, "ii-release.zon"));
}

test "an existing tag stops the release before building" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try runCommand(tmp.dir, &.{ "git", "tag", "tool-v0.1.0" });
    const head = try gitHead(tmp.dir);
    defer testing.allocator.free(head);

    const result = try runWithInput(iso, tmp.dir, &.{ "tool", "--release" }, "\nx\n");
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "tool: tag tool-v0.1.0 already exists");
    try expectGitUnchanged(tmp.dir, head);
    try testing.expect(!util.fileExists(tmp.dir, "env.txt"));
}

test "releasing several targets commits each and stops at a failure" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupRepoWithConfig(tmp.dir,
        \\.{
        \\    .targets = .{
        \\        .aa = .{
        \\            .lang = .cmd,
        \\            .out = "out/aa",
        \\            .variants = .{ .dev = .{ .args = .{ "sh", "build.sh", "aa" } }, .release = .{ .args = .{ "sh", "build.sh", "aa" } } },
        \\        },
        \\        .bb = .{
        \\            .lang = .cmd,
        \\            .out = "out/bb",
        \\            .variants = .{ .dev = .{ .args = .{ "sh", "-c", "exit 1" } }, .release = .{ .args = .{ "sh", "-c", "exit 1" } } },
        \\        },
        \\        .cc = .{
        \\            .lang = .cmd,
        \\            .out = "out/cc",
        \\            .variants = .{ .dev = .{ .args = .{ "sh", "build.sh", "cc" } }, .release = .{ .args = .{ "sh", "build.sh", "cc" } } },
        \\        },
        \\    },
        \\}
        \\
    );
    const count_before = try gitOutput(tmp.dir, &.{ "rev-list", "--count", "HEAD" });
    defer testing.allocator.free(count_before);

    const result = try runWithInput(iso, tmp.dir, &.{ "aa", "bb", "cc", "--release" }, "\nfirst a\n\nfirst b\n\nfirst c\n");
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    // every prompt comes before any build
    const last_prompt = std.mem.lastIndexOf(u8, result.stderr, "cc desc: ") orelse return error.TestExpectedContains;
    const first_build = std.mem.indexOf(u8, result.stderr, "aa (release): ") orelse return error.TestExpectedContains;
    try testing.expect(last_prompt < first_build);

    try expectContains(result.stderr, "aa: released 0.1.0");
    try expectContains(result.stderr, "bb: build failed");
    try expectContains(result.stderr, "skipped: cc");
    try expectGitOutput(tmp.dir, &.{ "log", "-1", "--format=%s" }, "aa 0.1.0: first a");
    try testing.expect(try tagExists(tmp.dir, "aa-v0.1.0"));
    try testing.expect(!try tagExists(tmp.dir, "bb-v0.1.0"));
    try expectInstalledOutput(tmp.dir, "bin/aa", "aa 0.1.0 release");
    try testing.expect(!util.fileExists(tmp.dir, "bin/cc"));

    const count_after = try gitOutput(tmp.dir, &.{ "rev-list", "--count", "HEAD" });
    defer testing.allocator.free(count_after);
    const before = try std.fmt.parseInt(u32, count_before, 10);
    const after = try std.fmt.parseInt(u32, count_after, 10);
    try testing.expectEqual(before + 1, after);
}
