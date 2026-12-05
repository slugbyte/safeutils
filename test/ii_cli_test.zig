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

/// run ii with its store and bin dir inside `cwd_dir`, never the real ones
fn runIi(cwd_dir: std.Io.Dir, args: []const []const u8) util.CliResult {
    return util.runBinaryWithEnv(getIiExePath(), cwd_dir, args, &.{
        .{ .key = "SAFEUTILS_II_STORE_DIR", .value = "store" },
        .{ .key = "SAFEUTILS_II_BIN_DIR", .value = "bin" },
    });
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
    \\    .{
    \\        .name = "tool",
    \\        .lang = .cmd,
    \\        .out = "out/tool",
    \\        .dev = .{ "sh", "build.sh", "tool" },
    \\        .release = .{ "sh", "build.sh", "tool" },
    \\        .@"test" = .{},
    \\    },
    \\}
    \\
;

/// write ii.zon with `targets`, a ZON list of targets
fn writeConfig(dir: std.Io.Dir, targets: []const u8) !void {
    const content = try std.fmt.allocPrint(testing.allocator, ".{{ .spec = 1, .targets = {s} }}\n", .{targets});
    defer testing.allocator.free(content);
    try util.writeFile(dir, "ii.zon", content);
}

/// write ii.re.zon with `releases`, a ZON list of releases
fn writeReleases(dir: std.Io.Dir, releases: []const u8) !void {
    const content = try std.fmt.allocPrint(testing.allocator, ".{{ .spec = 1, .releases = {s} }}\n", .{releases});
    defer testing.allocator.free(content);
    try util.writeFile(dir, "ii.re.zon", content);
}

fn setupToolRepo(dir: std.Io.Dir) !void {
    try initGitRepo(dir);
    try util.writeFile(dir, "build.sh", build_script);
    try writeConfig(dir, tool_config);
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
    try writeConfig(tmp.dir,
        \\.{
        \\    .{ .name = "alpha", .lang = .zig, .dev = .{}, .release = .{}, .@"test" = .{} },
        \\    .{ .name = "beta-long", .lang = .rust, .dev = .{"build"}, .release = .{"build"}, .@"test" = .{} },
        \\}
    );
    try writeReleases(tmp.dir,
        \\.{ .{ .name = "alpha", .version = "1.2.3", .desc = "first cut", .date = "26.01.02 03:04" } }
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
    try writeReleases(tmp.dir,
        \\.{ .{ .name = "tool", .version = "2.0.1", .desc = "big one", .date = "26.01.02 03:04" } }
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
    try writeConfig(tmp.dir, tool_config);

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
    try writeConfig(tmp.dir,
        \\.{
        \\    .{
        \\        .name = "broken",
        \\        .lang = .cmd,
        \\        .out = "out/broken",
        \\        .dev = .{ "sh", "-c", "exit 3" },
        \\        .release = .{ "sh", "-c", "exit 3" },
        \\        .@"test" = .{},
        \\    },
        \\    .{
        \\        .name = "ok",
        \\        .lang = .cmd,
        \\        .out = "out/ok",
        \\        .dev = .{ "sh", "build.sh", "ok" },
        \\        .release = .{ "sh", "build.sh", "ok" },
        \\        .@"test" = .{},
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
    try writeConfig(tmp.dir,
        \\.{
        \\    .{
        \\        .name = "ghost",
        \\        .lang = .cmd,
        \\        .out = "out/ghost",
        \\        .dev = .{"true"},
        \\        .release = .{"true"},
        \\        .@"test" = .{},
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
    try writeConfig(tmp.dir,
        \\.{
        \\    .{
        \\        .name = "gone",
        \\        .lang = .cmd,
        \\        .out = "out/gone",
        \\        .dev = .{"ii-test-no-such-tool"},
        \\        .release = .{"ii-test-no-such-tool"},
        \\        .@"test" = .{},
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
    try util.writeFile(tmp.dir, "ii.zon", ".{ .{ .name = } }");

    const result = runIi(tmp.dir, &.{});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "ii.zon:1:");
}

test "unknown and missing fields in ii.zon are errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try initGitRepo(tmp.dir);

    try writeConfig(tmp.dir,
        \\.{ .{ .name = "a", .lang = .zig, .dev = .{}, .release = .{}, .@"test" = .{}, .colour = 1 } }
    );
    const field_result = runIi(tmp.dir, &.{});
    defer field_result.deinit();
    try testing.expectEqual(@as(?u8, 1), field_result.code);
    try expectContains(field_result.stderr, "colour");

    try writeConfig(tmp.dir, ".{ .{ .name = \"a\", .lang = .zig, .dev = .{}, .release = .{} } }");
    const missing_result = runIi(tmp.dir, &.{});
    defer missing_result.deinit();
    try testing.expectEqual(@as(?u8, 1), missing_result.code);
    try expectContains(missing_result.stderr, "ii.zon:1:");
    try expectContains(missing_result.stderr, "test");

    // the old format, a bare list with no .spec
    try util.writeFile(tmp.dir, "ii.zon", ".{ .{ .name = \"a\", .lang = .zig, .dev = .{}, .release = .{}, .@\"test\" = .{} } }");
    const root_result = runIi(tmp.dir, &.{});
    defer root_result.deinit();
    try testing.expectEqual(@as(?u8, 1), root_result.code);
    try expectContains(root_result.stderr, "ii.zon:1:");
}

test "a .spec this ii does not read is an error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try initGitRepo(tmp.dir);

    try util.writeFile(tmp.dir, "ii.zon", ".{ .spec = 2, .targets = .{}, .something_new = 1 }");
    const newer = runIi(tmp.dir, &.{});
    defer newer.deinit();
    try testing.expectEqual(@as(?u8, 1), newer.code);
    try expectContains(newer.stderr, "ii.zon: .spec = 2 is from a newer ii, this one reads .spec = 1, update ii");

    try util.writeFile(tmp.dir, "ii.zon", ".{ .spec = 0, .targets = .{} }");
    const older = runIi(tmp.dir, &.{});
    defer older.deinit();
    try testing.expectEqual(@as(?u8, 1), older.code);
    try expectContains(older.stderr, "ii.zon: .spec = 0 is not supported");

    try writeConfig(tmp.dir, ".{}");
    try util.writeFile(tmp.dir, "ii.re.zon", ".{ .spec = 7, .releases = .{} }");
    const release = runIi(tmp.dir, &.{});
    defer release.deinit();
    try testing.expectEqual(@as(?u8, 1), release.code);
    try expectContains(release.stderr, "ii.re.zon: .spec = 7 is from a newer ii");
}

test "cmd and rust targets need args, cmd needs out, names are plain and unique" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try initGitRepo(tmp.dir);
    try writeConfig(tmp.dir,
        \\.{
        \\    .{ .name = "bare", .lang = .cmd, .dev = .{}, .release = .{}, .@"test" = .{} },
        \\    .{ .name = "rusty", .lang = .rust, .dev = .{}, .release = .{"build"}, .@"test" = .{} },
        \\    .{ .name = "rout", .lang = .rust, .dev = .{"build"}, .release = .{"build"}, .@"test" = .{}, .out = "x" },
        \\    .{ .name = "zout", .lang = .zig, .dev = .{}, .release = .{}, .@"test" = .{}, .out = "x" },
        \\    .{ .name = "zpre", .lang = .zig, .dev = .{ "-p", "x" }, .release = .{"--prefix"}, .@"test" = .{} },
        \\    .{ .name = "../up", .lang = .zig, .dev = .{}, .release = .{}, .@"test" = .{} },
        \\    .{ .name = "twice", .lang = .zig, .dev = .{}, .release = .{}, .@"test" = .{} },
        \\    .{ .name = "twice", .lang = .zig, .dev = .{}, .release = .{}, .@"test" = .{} },
        \\}
    );

    const result = runIi(tmp.dir, &.{});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "target bare: .lang = .cmd needs .out");
    try expectContains(result.stderr, "target bare: .lang = .cmd needs .dev args");
    try expectContains(result.stderr, "target bare: .lang = .cmd needs .release args");
    try expectContains(result.stderr, "target rusty: .lang = .rust needs .dev args");
    try expectContains(result.stderr, "target rout: .lang = .rust takes no .out");
    try expectContains(result.stderr, "target zout: .lang = .zig takes no .out");
    try expectContains(result.stderr, "target zpre: .dev can't set -p/--prefix");
    try expectContains(result.stderr, "target zpre: .release can't set -p/--prefix");
    try expectContains(result.stderr, "invalid target name '../up'");
    try expectContains(result.stderr, "target twice is listed twice");
}

test "zig and rust targets run zig build and cargo with their args" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try initGitRepo(tmp.dir);
    try tmp.dir.createDirPath(io, "fakebin");
    // fake toolchains record their args and leave the default output behind
    try util.writeExecutable(tmp.dir, "fakebin/zig",
        \\#!/bin/sh
        \\echo "$@" > zig-args.txt
        \\prefix=zig-out
        \\while [ $# -gt 0 ]; do [ "$1" = -p ] && prefix=$2; shift; done
        \\mkdir -p "$prefix/bin" && printf bin > "$prefix/bin/zz"
        \\
    );
    try util.writeExecutable(tmp.dir, "fakebin/cargo",
        \\#!/bin/sh
        \\echo "$@" > cargo-args.txt
        \\mkdir -p target/debug && printf bin > target/debug/rr
        \\echo '{"reason":"compiler-artifact","target":{"name":"rr"},"executable":null}'
        \\echo '{"reason":"compiler-artifact","target":{"name":"rr"},"executable":"'"$PWD"'/target/debug/rr"}'
        \\echo '{"reason":"build-finished","success":true}'
        \\
    );
    try writeConfig(tmp.dir,
        \\.{
        \\    .{ .name = "zz", .lang = .zig, .dev = .{}, .release = .{}, .@"test" = .{} },
        \\    .{ .name = "rr", .lang = .rust, .dev = .{ "build", "--bin", "rr" }, .release = .{"build"}, .@"test" = .{} },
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
        .{ .key = "SAFEUTILS_II_STORE_DIR", .value = "store" },
    });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 0), result.code);
    // zig gets ii's own prefix, zig-out stays empty
    try expectContains(result.stderr, "/store/out/zz-dev/bin/zz\n");
    try testing.expect(!util.dirExists(tmp.dir, "zig-out"));
    // the path cargo reported
    try expectContains(result.stderr, "/target/debug/rr\n");

    const zig_args = try util.readFile(tmp.dir, "zig-args.txt");
    defer testing.allocator.free(zig_args);
    try testing.expect(std.mem.startsWith(u8, zig_args, "build -p "));
    try expectContains(zig_args, "/store/out/zz-dev -Dii-target=zz -Dii-version=0.0.0 -Dii-desc=dev -Dii-date=");
    try expectContains(zig_args, " -Dii-dirty=");

    const cargo_args = try util.readFile(tmp.dir, "cargo-args.txt");
    defer testing.allocator.free(cargo_args);
    try testing.expectEqualStrings("build --bin rr --message-format=json-render-diagnostics\n", cargo_args);
}

test "a cargo build with several executables installs the one named like the target" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try initGitRepo(tmp.dir);
    try tmp.dir.createDirPath(io, "fakebin");
    try util.writeExecutable(tmp.dir, "fakebin/cargo",
        \\#!/bin/sh
        \\mkdir -p target/debug && printf a > target/debug/helper && printf b > target/debug/rr
        \\echo '{"reason":"compiler-artifact","target":{"name":"helper"},"executable":"'"$PWD"'/target/debug/helper"}'
        \\echo '{"reason":"compiler-artifact","target":{"name":"rr"},"executable":"'"$PWD"'/target/debug/rr"}'
        \\
    );
    try writeConfig(tmp.dir,
        \\.{
        \\    .{ .name = "rr", .lang = .rust, .dev = .{"build"}, .release = .{"build"}, .@"test" = .{} },
        \\    .{ .name = "other", .lang = .rust, .dev = .{"build"}, .release = .{"build"}, .@"test" = .{} },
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
    const env = [_]util.EnvVar{
        .{ .key = "PATH", .value = path },
        .{ .key = "SAFEUTILS_II_STORE_DIR", .value = "store" },
    };

    const named = util.runBinaryWithEnv(getIiExePath(), tmp.dir, &.{"rr"}, &env);
    defer named.deinit();
    try expectSuccess(named);
    try expectContains(named.stderr, "/target/debug/rr\n");

    const unnamed = util.runBinaryWithEnv(getIiExePath(), tmp.dir, &.{"other"}, &env);
    defer unnamed.deinit();
    try testing.expectEqual(@as(?u8, 1), unnamed.code);
    try expectContains(unnamed.stderr, "other: cargo built 2 executables and none is named other, add `--bin <bin>` to the args");
}

// ---------------------------------------------------------------- install, undo, history, list

/// bin dir and store inside a tmp dir, so tests never touch the real ones
const Isolated = struct {
    root: []u8,
    bin: []u8,
    store: []u8,
    trash: []u8,
    trash_info: []u8,

    fn init(dir: std.Io.Dir) !Isolated {
        const root = try util.realpathAlloc(dir);
        return .{
            .root = root,
            .bin = try std.fmt.allocPrint(testing.allocator, "{s}/bin", .{root}),
            .store = try std.fmt.allocPrint(testing.allocator, "{s}/store", .{root}),
            .trash = try std.fmt.allocPrint(testing.allocator, "{s}/trash", .{root}),
            .trash_info = try std.fmt.allocPrint(testing.allocator, "{s}/trash-info", .{root}),
        };
    }

    fn deinit(self: Isolated) void {
        testing.allocator.free(self.root);
        testing.allocator.free(self.bin);
        testing.allocator.free(self.store);
        testing.allocator.free(self.trash);
        testing.allocator.free(self.trash_info);
    }

    fn run(self: Isolated, cwd_dir: std.Io.Dir, args: []const []const u8) util.CliResult {
        return util.runBinaryWithEnv(getIiExePath(), cwd_dir, args, &.{
            .{ .key = "HOME", .value = self.root },
            .{ .key = "SAFEUTILS_II_BIN_DIR", .value = self.bin },
            .{ .key = "SAFEUTILS_II_STORE_DIR", .value = self.store },
            .{ .key = "SAFEUTILS_TRASH_DIR", .value = self.trash },
            .{ .key = "SAFEUTILS_TRASH_INFO_DIR", .value = self.trash_info },
        });
    }
};

fn writeRelease(dir: std.Io.Dir, version: []const u8) !void {
    const content = try std.fmt.allocPrint(testing.allocator, ".{{ .{{ .name = \"tool\", .version = \"{s}\", .desc = \"release {s}\", .date = \"26.01.02 03:04\" }} }}\n", .{ version, version });
    defer testing.allocator.free(content);
    try writeReleases(dir, content);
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

/// release the next patch of tool without prompts
fn releaseTool(iso: Isolated, dir: std.Io.Dir, extra: []const []const u8) !util.CliResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(testing.allocator);
    try argv.appendSlice(testing.allocator, &.{ "tool", "-r", "--patch", "--desc", "next", "--changelog", "- notes" });
    try argv.appendSlice(testing.allocator, extra);
    return iso.run(dir, argv.items);
}

fn expectReleased(iso: Isolated, dir: std.Io.Dir, extra: []const []const u8) !void {
    const result = try releaseTool(iso, dir, extra);
    defer result.deinit();
    try expectSuccess(result);
}

test "release installs a copy of the build and records its hash" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);

    try expectReleased(iso, tmp.dir, &.{});
    try testing.expect(!isSymlink(tmp.dir, "bin/tool"));
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 0.1.0 release");
    try testing.expect(util.dirExists(tmp.dir, "store/builds/tool"));

    const installed = try util.readFile(tmp.dir, "store/installed.zon");
    defer testing.allocator.free(installed);
    try expectContains(installed, ".spec = 1");
    try expectContains(installed, ".name = \"tool\"");
    try expectContains(installed, ".sha256 = \"");
    try expectContains(installed, ".desc = \"next\"");
    const head = try gitHead(tmp.dir);
    defer testing.allocator.free(head);
    try expectContains(installed, head);
}

test "undo steps back through versions and then removes the file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);

    try expectReleased(iso, tmp.dir, &.{});
    try expectReleased(iso, tmp.dir, &.{});
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 0.1.1 release");

    const history = iso.run(tmp.dir, &.{ "tool", "--history" });
    defer history.deinit();
    try expectSuccess(history);
    // newest first, current marked
    const newest = std.mem.indexOf(u8, history.stderr, "* 0.1.1-") orelse return error.TestExpectedContains;
    const older = std.mem.indexOf(u8, history.stderr, "  0.1.0-") orelse return error.TestExpectedContains;
    try testing.expect(newest < older);

    const undo_1 = iso.run(tmp.dir, &.{ "tool", "--undo" });
    defer undo_1.deinit();
    try expectSuccess(undo_1);
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 0.1.0 release");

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
    try testing.expect(util.dirExists(tmp.dir, "store/builds/tool"));
}

test "a file ii did not install blocks the release unless --trash or --backup" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try tmp.dir.createDirPath(io, "bin");
    try util.writeExecutable(tmp.dir, "bin/tool", "#!/bin/sh\necho original\n");
    const head = try gitHead(tmp.dir);
    defer testing.allocator.free(head);

    // refused before anything is built or committed
    const refused = try releaseTool(iso, tmp.dir, &.{});
    defer refused.deinit();
    try testing.expectEqual(@as(?u8, 1), refused.code);
    try expectContains(refused.stderr, "exists and ii did not install it there (use --trash or --backup)");
    try expectGitUnchanged(tmp.dir, head);
    try expectInstalledOutput(tmp.dir, "bin/tool", "original");

    try expectReleased(iso, tmp.dir, &.{"--backup"});
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 0.1.0 release");
    try expectInstalledOutput(tmp.dir, "bin/tool.backup~", "original");

    // a symlink, like an install from an older ii, is foreign too
    try tmp.dir.deleteFile(io, "bin/tool");
    try tmp.dir.symLink(io, "tool.backup~", "bin/tool", .{});
    try expectReleased(iso, tmp.dir, &.{"--trash"});
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 0.1.1 release");
    try testing.expect(!isSymlink(tmp.dir, "bin/tool"));
    try testing.expect(util.dirExists(tmp.dir, "trash"));
}

test "a failed release build leaves the bin dir alone" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupRepoWithConfig(tmp.dir, toolConfigWithRelease(
        \\"sh", "-c", "exit 1"
    , ""));
    try tmp.dir.createDirPath(io, "bin");
    try util.writeExecutable(tmp.dir, "bin/tool", "#!/bin/sh\necho original\n");

    const result = try releaseTool(iso, tmp.dir, &.{"--trash"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "tool: build failed");
    try expectInstalledOutput(tmp.dir, "bin/tool", "original");
    try testing.expect(!util.fileExists(tmp.dir, "store/installed.zon"));
}

test "dev install goes to <name>-dev, allows uncommitted changes, and keeps each build" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try util.writeFile(tmp.dir, "wip.txt", "wip");

    const first = iso.run(tmp.dir, &.{ "tool", "--dev" });
    defer first.deinit();
    try expectSuccess(first);
    try expectInstalledOutput(tmp.dir, "bin/tool-dev", "tool 0.0.0 dev");
    try testing.expect(!util.fileExists(tmp.dir, "bin/tool"));

    // same code, same build: nothing new in the history
    const same = iso.run(tmp.dir, &.{ "tool", "-d" });
    defer same.deinit();
    try expectSuccess(same);

    // changed code, a second build right after the first
    try util.writeFile(tmp.dir, "build.sh", "sh build-real.sh \"$@\"; echo 'echo changed' >> \"out/$1\"\n");
    try util.writeFile(tmp.dir, "build-real.sh", build_script);
    const second = iso.run(tmp.dir, &.{ "tool", "--dev" });
    defer second.deinit();
    try expectSuccess(second);

    const history = iso.run(tmp.dir, &.{ "tool", "--history", "--dev" });
    defer history.deinit();
    try expectSuccess(history);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, history.stderr, " dev-"));

    const undo = iso.run(tmp.dir, &.{ "tool", "-ud" });
    defer undo.deinit();
    try expectSuccess(undo);
    try expectInstalledOutput(tmp.dir, "bin/tool-dev", "tool 0.0.0 dev");

    const undo_again = iso.run(tmp.dir, &.{ "tool", "-ud" });
    defer undo_again.deinit();
    try expectSuccess(undo_again);
    try testing.expect(!util.fileExists(tmp.dir, "bin/tool-dev"));
}

test "undo and history work by name from outside the repo" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try expectReleased(iso, tmp.dir, &.{});

    var other = testing.tmpDir(.{});
    defer other.cleanup();
    try runCommand(other.dir, &.{ "git", "init", "-q" });
    // a broken ii.zon where undo runs does not matter
    try util.writeFile(other.dir, "ii.zon", ".{ .broken = ");

    const history = iso.run(other.dir, &.{ "tool", "--history" });
    defer history.deinit();
    try expectSuccess(history);
    try expectContains(history.stderr, "* 0.1.0-");

    const undo = iso.run(other.dir, &.{ "tool", "--undo" });
    defer undo.deinit();
    try expectSuccess(undo);
    try testing.expect(!util.fileExists(tmp.dir, "bin/tool"));

    const missing = iso.run(other.dir, &.{ "nope", "--history" });
    defer missing.deinit();
    try testing.expectEqual(@as(?u8, 1), missing.code);
    try expectContains(missing.stderr, "nope: not installed by ii");
}

test "listing targets shows what is installed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);

    const before = iso.run(tmp.dir, &.{});
    defer before.deinit();
    try expectSuccess(before);
    try expectContains(before.stderr, "  tool  cmd   unreleased\n");

    try expectReleased(iso, tmp.dir, &.{"--no-check"});
    const dev = iso.run(tmp.dir, &.{ "tool", "--dev" });
    defer dev.deinit();
    try expectSuccess(dev);

    const after = iso.run(tmp.dir, &.{});
    defer after.deinit();
    try expectSuccess(after);
    try expectContains(after.stderr, "'next'  installed: 0.1.0-");
    try expectContains(after.stderr, ", dev: dev-");
}

test "list shows everything installed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);

    try expectReleased(iso, tmp.dir, &.{});
    const install_dev = iso.run(tmp.dir, &.{ "tool", "--dev" });
    defer install_dev.deinit();
    try expectSuccess(install_dev);

    const list = iso.run(tmp.dir, &.{"--list"});
    defer list.deinit();
    try expectSuccess(list);
    try expectContains(list.stderr, "  tool      0.1.0-");
    try expectContains(list.stderr, "  tool-dev  dev-");
    try expectContains(list.stderr, iso.root);
}

test "installing over another repo's install needs --force, and undo hands it back" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try expectReleased(iso, tmp.dir, &.{});

    var other = testing.tmpDir(.{});
    defer other.cleanup();
    try setupToolRepo(other.dir);
    try writeRelease(other.dir, "9.0.0");

    const refused = try releaseTool(iso, other.dir, &.{});
    defer refused.deinit();
    try testing.expectEqual(@as(?u8, 1), refused.code);
    try expectContains(refused.stderr, "tool: already installed by target tool in");
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 0.1.0 release");

    try expectReleased(iso, other.dir, &.{"--force"});
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 9.0.1 release");

    const undo = iso.run(tmp.dir, &.{ "tool", "--undo" });
    defer undo.deinit();
    try expectSuccess(undo);
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 0.1.0 release");

    // the first repo owns it again
    try expectReleased(iso, tmp.dir, &.{});
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 0.1.1 release");
}

test "undo needs --trash or --backup for a file changed outside ii" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try expectReleased(iso, tmp.dir, &.{});
    try expectReleased(iso, tmp.dir, &.{});

    try tmp.dir.deleteFile(io, "bin/tool");
    try util.writeExecutable(tmp.dir, "bin/tool", "#!/bin/sh\necho hand made\n");

    const refused = iso.run(tmp.dir, &.{ "tool", "--undo" });
    defer refused.deinit();
    try testing.expectEqual(@as(?u8, 1), refused.code);
    try expectContains(refused.stderr, "exists and ii did not install it there (use --trash or --backup)");
    try expectInstalledOutput(tmp.dir, "bin/tool", "hand made");

    const undo = iso.run(tmp.dir, &.{ "tool", "--undo", "--backup" });
    defer undo.deinit();
    try expectSuccess(undo);
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 0.1.0 release");
    try expectInstalledOutput(tmp.dir, "bin/tool.backup~", "hand made");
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

test "install puts back the recorded release, even with a dirty tree" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try expectReleased(iso, tmp.dir, &.{});
    try util.writeFile(tmp.dir, "wip.txt", "wip");

    // still in the history: reused from the store
    try tmp.dir.deleteFile(io, "bin/tool");
    const reuse = iso.run(tmp.dir, &.{ "tool", "-i" });
    defer reuse.deinit();
    try expectSuccess(reuse);
    try expectContains(reuse.stderr, "is already in the store");
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 0.1.0 release");

    // undone until gone: built again from the tag
    const undo = iso.run(tmp.dir, &.{ "tool", "--undo" });
    defer undo.deinit();
    try expectSuccess(undo);
    try testing.expect(!util.fileExists(tmp.dir, "bin/tool"));
    const rebuild = iso.run(tmp.dir, &.{ "tool", "-i" });
    defer rebuild.deinit();
    try expectSuccess(rebuild);
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 0.1.0 release");
}

test "install builds the release from its tag, not from what is checked out" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    // ii.zon in a subdir of the repo
    try initGitRepo(tmp.dir);
    try tmp.dir.createDirPath(io, "sub");
    var sub = try tmp.dir.openDir(io, "sub", .{});
    defer sub.close(io);
    try util.writeFile(sub, "build.sh", build_script);
    try writeConfig(sub, tool_config);
    try commitAll(tmp.dir);
    try expectReleased(iso, sub, &.{});

    // unreleased changes after the tag, and no stored build to reuse
    try util.writeFile(sub, "build.sh", "sh build-real.sh \"$@\"; echo 'echo unreleased' >> \"out/$1\"\n");
    try util.writeFile(sub, "build-real.sh", build_script);
    try commitAll(tmp.dir);
    try tmp.dir.deleteTree(io, "store");
    try tmp.dir.deleteFile(io, "bin/tool");

    const install = iso.run(sub, &.{ "tool", "--install" });
    defer install.deinit();
    try expectSuccess(install);
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 0.1.0 release");

    // the temporary worktree is gone
    try testing.expect(!util.dirExists(tmp.dir, "store/worktrees/tool-v0.1.0"));
    const worktrees = try gitOutput(tmp.dir, &.{ "worktree", "list" });
    defer testing.allocator.free(worktrees);
    try testing.expect(std.mem.indexOf(u8, worktrees, "tool-v0.1.0") == null);
}

test "install needs a release with a tag" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);

    const no_release = iso.run(tmp.dir, &.{ "tool", "--install" });
    defer no_release.deinit();
    try testing.expectEqual(@as(?u8, 1), no_release.code);
    try expectContains(no_release.stderr, "tool: no release in ii.re.zon");

    try writeRelease(tmp.dir, "1.0.0");
    const no_tag = iso.run(tmp.dir, &.{ "tool", "--install" });
    defer no_tag.deinit();
    try testing.expectEqual(@as(?u8, 1), no_tag.code);
    try expectContains(no_tag.stderr, "tool: no tag tool-v1.0.0");
    try testing.expect(!util.fileExists(tmp.dir, "bin/tool"));
}

test "a bin dir spelled through a symlink is the same bin dir" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.createDirPath(io, "store");
    try tmp.dir.symLink(io, "../bin", "store/bin-link", .{});

    try expectReleased(iso, tmp.dir, &.{ "--bin-dir", "store/bin-link" });
    try expectReleased(iso, tmp.dir, &.{});
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 0.1.1 release");
}

test "releasing on a detached HEAD warns" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try runCommand(tmp.dir, &.{ "git", "checkout", "-q", "--detach" });

    const result = try releaseTool(iso, tmp.dir, &.{});
    defer result.deinit();
    try expectSuccess(result);
    try expectContains(result.stderr, "HEAD is detached");
}

test "duplicate releases in ii.re.zon are an error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try setupToolRepo(tmp.dir);
    try writeReleases(tmp.dir,
        \\.{
        \\    .{ .name = "tool", .version = "0.1.0", .desc = "a", .date = "26.01.02 03:04" },
        \\    .{ .name = "tool", .version = "0.5.0", .desc = "b", .date = "26.01.02 03:04" },
        \\}
    );
    const result = runIi(tmp.dir, &.{});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "ii.re.zon: tool is listed twice");
}

test "release flags: --set-version, --no-check, and the push hint" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);

    const set = iso.run(tmp.dir, &.{ "tool", "-r", "--set-version", "2.5.0", "--desc", "exact", "--changelog", "- notes", "--no-check" });
    defer set.deinit();
    try expectSuccess(set);
    try testing.expect(std.mem.indexOf(u8, set.stderr, "release check") == null);
    try expectContains(set.stderr, "push the release with: git push --follow-tags");
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 2.5.0 release");
    try expectGitOutput(tmp.dir, &.{ "log", "-1", "--format=%s" }, "tool 2.5.0: exact");

    const env = try util.readFile(tmp.dir, "env.txt");
    defer testing.allocator.free(env);
    try expectContains(env, "II_TARGET=tool\n");

    const lower = iso.run(tmp.dir, &.{ "tool", "-r", "--set-version", "2.4.9", "--desc", "x", "--changelog", "- notes" });
    defer lower.deinit();
    try testing.expectEqual(@as(?u8, 1), lower.code);
    try expectContains(lower.stderr, "--set-version 2.4.9 must be greater than the last release 2.5.0");
}

test "the store keeps the last 5 builds of each name" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);

    for (0..7) |_| try expectReleased(iso, tmp.dir, &.{"--no-check"});
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 0.1.6 release");

    const history = iso.run(tmp.dir, &.{ "tool", "--history" });
    defer history.deinit();
    try expectSuccess(history);
    try testing.expectEqual(@as(usize, 5), std.mem.count(u8, history.stderr, " 0.1."));
    try testing.expect(std.mem.indexOf(u8, history.stderr, "0.1.1-") == null);

    var builds = try tmp.dir.openDir(io, "store/builds/tool", .{ .iterate = true });
    defer builds.close(io);
    var count: usize = 0;
    var iter = builds.iterate();
    while (try iter.next(io)) |_| count += 1;
    try testing.expectEqual(@as(usize, 5), count);
}

test "installing into another bin dir than the last install is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try expectReleased(iso, tmp.dir, &.{"--no-check"});

    const result = try releaseTool(iso, tmp.dir, &.{ "--bin-dir", "store/other-bin" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "tool: installed in ");
    try expectContains(result.stderr, "(--undo it there until it is gone first)");
}

test "install builds with the ii.zon at the tag" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try expectReleased(iso, tmp.dir, &.{"--no-check"});

    // after the release, the release args break
    try writeConfig(tmp.dir, toolConfigWithRelease(
        \\"sh", "-c", "exit 1"
    , ""));
    try commitAll(tmp.dir);
    try tmp.dir.deleteTree(io, "store");
    try tmp.dir.deleteFile(io, "bin/tool");

    const install = iso.run(tmp.dir, &.{ "tool", "--install" });
    defer install.deinit();
    try expectSuccess(install);
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 0.1.0 release");
}

test "a rollback says so when a git hook changed files" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try util.writeExecutable(tmp.dir, ".git/hooks/pre-commit", "#!/bin/sh\necho '# hook' >> build.sh\ngit add build.sh\nexit 1\n");

    const result = try releaseTool(iso, tmp.dir, &.{"--no-check"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "files changed during the release (a git hook?)");
    try expectContains(result.stderr, "build.sh");
    // nothing is left staged
    const staged = try gitOutput(tmp.dir, &.{ "diff", "--cached", "--name-only" });
    defer testing.allocator.free(staged);
    try testing.expectEqualStrings("", staged);
}

test "a failed copy into the bin dir is not recorded" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try expectReleased(iso, tmp.dir, &.{"--no-check"});

    try runCommand(tmp.dir, &.{ "chmod", "555", "bin" });
    defer runCommand(tmp.dir, &.{ "chmod", "755", "bin" }) catch {};
    const result = try releaseTool(iso, tmp.dir, &.{"--no-check"});
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "tool: could not install");
    try runCommand(tmp.dir, &.{ "chmod", "755", "bin" });

    const history = iso.run(tmp.dir, &.{ "tool", "--history" });
    defer history.deinit();
    try expectSuccess(history);
    try expectContains(history.stderr, "* 0.1.0-");
    try testing.expect(std.mem.indexOf(u8, history.stderr, "0.1.1-") == null);
    try expectInstalledOutput(tmp.dir, "bin/tool", "tool 0.1.0 release");
}

test "conflicting and misplaced flags are errors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();

    const cases = [_]struct { args: []const []const u8, message: []const u8 }{
        .{ .args = &.{ "tool", "--release", "--undo" }, .message = "can't be combined" },
        .{ .args = &.{ "tool", "--dev", "--release" }, .message = "--dev can't be combined" },
        .{ .args = &.{ "tool", "--force" }, .message = "--force goes with --release, --install, or --dev" },
        .{ .args = &.{ "tool", "-i", "-d" }, .message = "--dev can't be combined" },
        .{ .args = &.{ "tool", "-i", "-r" }, .message = "can't be combined" },
        .{ .args = &.{"--install"}, .message = "--install needs a target" },
        .{ .args = &.{ "tool", "--trash" }, .message = "--trash and --backup go with" },
        .{ .args = &.{ "tool", "-u", "-t", "-b" }, .message = "--trash and --backup can't be combined" },
        .{ .args = &.{"--dev"}, .message = "--dev needs a target" },
        .{ .args = &.{ "tool", "-r", "--desc", "--minor" }, .message = "--desc value can't start with '-'" },
        .{ .args = &.{ "tool", "-r", "--desc", "two\nlines" }, .message = "--desc must be one line" },
        .{ .args = &.{ "tool", "--list" }, .message = "--list takes no targets" },
        .{ .args = &.{"--release"}, .message = "--release needs a target" },
        .{ .args = &.{"--bin-dir"}, .message = "--bin-dir value missing" },
        .{ .args = &.{ "tool", "--patch", "--minor", "-r" }, .message = "--major, --minor, --patch, and --set-version can't be combined" },
        .{ .args = &.{ "tool", "-r", "--set-version", "1.02.0" }, .message = "--set-version 1.02.0: the version must look like 1.2.3" },
        .{ .args = &.{ "tool", "--set-version", "1.0.0" }, .message = "go with --release" },
        .{ .args = &.{ "tool", "--no-check" }, .message = "--no-check goes with --release" },
        .{ .args = &.{ "tool", "--patch" }, .message = "--major, --minor, --patch, --set-version, --desc, and --changelog go with --release" },
        .{ .args = &.{ "tool", "--changelog", "x" }, .message = "go with --release" },
        .{ .args = &.{ "tool", "-r", "--desc", "x" }, .message = "--release needs --changelog" },
        .{ .args = &.{ "tool", "-r", "--desc", "x", "--changelog", " \n\r\n" }, .message = "--changelog can't be empty" },
        .{ .args = &.{ "tool", "-r", "--desc", "x", "--changelog", "--minor" }, .message = "--changelog value can't start with '--'" },
        .{ .args = &.{ "tool", "-r", "--desc", "x", "--changelog", "- ok\n### nope" }, .message = "--changelog must be a list of \"- \" bullets with no blank lines (continue a bullet on a line indented by two spaces), not: '### nope'" },
        .{ .args = &.{ "tool", "-r", "--desc", "x", "--changelog", "a paragraph" }, .message = "not: 'a paragraph'" },
        .{ .args = &.{ "tool", "-r", "--desc", "x", "--changelog", "- one\n\n- two" }, .message = "not: ''" },
        .{ .args = &.{ "tool", "-r", "--desc", "x", "--changelog" }, .message = "--changelog value missing" },
        .{ .args = &.{ "tool", "--desc", "x", "--dev" }, .message = "go with --release" },
        .{ .args = &.{ "tool", "-r" }, .message = "--release needs --desc" },
        .{ .args = &.{ "tool", "-r", "--minor" }, .message = "--release needs --desc" },
        .{ .args = &.{ "tool", "-r", "--desc", " " }, .message = "--desc can't be empty" },
        .{ .args = &.{ "tool", "-r", "--desc" }, .message = "--desc value missing" },
    };
    for (cases) |case| {
        const result = iso.run(tmp.dir, case.args);
        defer result.deinit();
        try testing.expectEqual(@as(?u8, 1), result.code);
        try expectContains(result.stderr, case.message);
    }
}

// ---------------------------------------------------------------- release

/// Run ii with `input` on stdin (via a file), so a test can show ii never reads it.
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

fn toolConfigWithRelease(comptime release_args: []const u8, comptime test_args: []const u8) []const u8 {
    return
    \\.{
    \\    .{
    \\        .name = "tool",
    \\        .lang = .cmd,
    \\        .out = "out/tool",
    \\        .dev = .{ "sh", "build.sh", "tool" },
    \\        .release = .{ 
    ++ release_args ++
        \\ },
        \\        .@"test" = .{ 
    ++ test_args ++
        \\ },
        \\    },
        \\}
        \\
    ;
}

fn setupRepoWithConfig(dir: std.Io.Dir, config: []const u8) !void {
    try initGitRepo(dir);
    try util.writeFile(dir, "build.sh", build_script);
    try writeConfig(dir, config);
    try commitAll(dir);
}

test "release commits, tags, builds with the commit, and installs: --desc alone gives 0.1.0" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);

    const result = try runWithInput(iso, tmp.dir, &.{ "tool", "--release", "--desc", "first cut", "--changelog", "- notes" }, "");
    defer result.deinit();
    try expectSuccess(result);
    try expectContains(result.stderr, "tool: no release yet");
    try expectContains(result.stderr, "tool version: 0.1.0\n");
    try expectContains(result.stderr, "tool: released 0.1.0");

    const release_file = try util.readFile(tmp.dir, "ii.re.zon");
    defer testing.allocator.free(release_file);
    try expectContains(release_file, ".spec = 1");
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

test "release with --desc and no version flag bumps the patch, and stdin is never read" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try writeRelease(tmp.dir, "1.2.3");

    // Input that the old prompts would have used for a different version and desc.
    const result = try runWithInput(iso, tmp.dir, &.{ "tool", "-r", "--desc", "fixes", "--changelog", "- notes" }, "9.9.9\nwrong\n");
    defer result.deinit();
    try expectSuccess(result);
    try expectContains(result.stderr, "tool: last release 1.2.3 (26.01.02 03:04) 'release 1.2.3'");
    try expectContains(result.stderr, "tool version: 1.2.4\n");
    try expectGitOutput(tmp.dir, &.{ "log", "-1", "--format=%s" }, "tool 1.2.4: fixes");
    try testing.expect(try tagExists(tmp.dir, "tool-v1.2.4"));
}

test "release flags bump the version: --major, --minor, --patch from 1.2.3" {
    const cases = [_]struct { flag: []const u8, version: []const u8 }{
        .{ .flag = "--major", .version = "2.0.0" },
        .{ .flag = "--minor", .version = "1.3.0" },
        .{ .flag = "--patch", .version = "1.2.4" },
    };
    for (cases) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const iso = try Isolated.init(tmp.dir);
        defer iso.deinit();
        try setupToolRepo(tmp.dir);
        try writeRelease(tmp.dir, "1.2.3");

        const result = try runWithInput(iso, tmp.dir, &.{ "tool", "-r", case.flag, "--desc", "no prompts", "--changelog", "- notes" }, "");
        defer result.deinit();
        try expectSuccess(result);
        const subject = try std.fmt.allocPrint(testing.allocator, "tool {s}: no prompts", .{case.version});
        defer testing.allocator.free(subject);
        try expectGitOutput(tmp.dir, &.{ "log", "-1", "--format=%s" }, subject);
    }
}

test "the first release is 0.1.0 whatever the bump flag" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);

    const major = iso.run(tmp.dir, &.{ "tool", "-r", "--major", "--desc", "first", "--changelog", "- notes" });
    defer major.deinit();
    try expectSuccess(major);
    try expectContains(major.stderr, "tool version: 0.1.0\n");
    try expectGitOutput(tmp.dir, &.{ "log", "-1", "--format=%s" }, "tool 0.1.0: first");
}

test "release without --desc changes nothing" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    const head = try gitHead(tmp.dir);
    defer testing.allocator.free(head);

    const result = try runWithInput(iso, tmp.dir, &.{ "tool", "--release", "--patch" }, "a desc on stdin\n");
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "--release needs --desc");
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

    const result = try runWithInput(iso, tmp.dir, &.{ "tool", "--release", "--desc", "x", "--changelog", "- notes" }, "");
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
        \\"sh", "-c", "exit 4"
    ));
    const head = try gitHead(tmp.dir);
    defer testing.allocator.free(head);

    const result = try runWithInput(iso, tmp.dir, &.{ "tool", "--release", "--desc", "x", "--changelog", "- notes" }, "");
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
    const original = try util.readFile(tmp.dir, "ii.re.zon");
    defer testing.allocator.free(original);
    const head = try gitHead(tmp.dir);
    defer testing.allocator.free(head);

    const result = try runWithInput(iso, tmp.dir, &.{ "tool", "--release", "--desc", "nope", "--changelog", "- notes" }, "");
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "tool: build failed");
    try expectContains(result.stderr, "tool: rolled back");
    try expectGitUnchanged(tmp.dir, head);
    try testing.expect(!try tagExists(tmp.dir, "tool-v1.0.1"));

    const after = try util.readFile(tmp.dir, "ii.re.zon");
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(original, after);
    // There was no CHANGELOG.md before the release, so the rollback deletes it.
    try testing.expect(!util.fileExists(tmp.dir, "CHANGELOG.md"));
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

    const result = try runWithInput(iso, tmp.dir, &.{ "tool", "--release", "--desc", "x", "--changelog", "- notes" }, "");
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "tool: the build changed files tracked by git, nothing was committed");
    try expectContains(result.stderr, "M README.txt");
    try expectGitOutput(tmp.dir, &.{ "rev-parse", "HEAD" }, head);
    try testing.expect(!util.fileExists(tmp.dir, "ii.re.zon"));
    try testing.expect(!util.fileExists(tmp.dir, "CHANGELOG.md"));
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

    const result = try runWithInput(iso, tmp.dir, &.{ "tool", "--release", "--desc", "x", "--changelog", "- notes" }, "");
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
        \\    .{
        \\        .name = "aa",
        \\        .lang = .cmd,
        \\        .out = "out/aa",
        \\        .dev = .{ "sh", "build.sh", "aa" },
        \\        .release = .{ "sh", "build.sh", "aa" },
        \\        .@"test" = .{},
        \\    },
        \\    .{
        \\        .name = "bb",
        \\        .lang = .cmd,
        \\        .out = "out/bb",
        \\        .dev = .{ "sh", "-c", "exit 1" },
        \\        .release = .{ "sh", "-c", "exit 1" },
        \\        .@"test" = .{},
        \\    },
        \\    .{
        \\        .name = "cc",
        \\        .lang = .cmd,
        \\        .out = "out/cc",
        \\        .dev = .{ "sh", "build.sh", "cc" },
        \\        .release = .{ "sh", "build.sh", "cc" },
        \\        .@"test" = .{},
        \\    },
        \\}
        \\
    );
    const count_before = try gitOutput(tmp.dir, &.{ "rev-list", "--count", "HEAD" });
    defer testing.allocator.free(count_before);

    const result = iso.run(tmp.dir, &.{ "aa", "bb", "cc", "--release", "--desc", "first", "--changelog", "- notes" });
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    // Every release is planned before any build.
    const last_plan = std.mem.lastIndexOf(u8, result.stderr, "cc desc: first") orelse return error.TestExpectedContains;
    const first_build = std.mem.indexOf(u8, result.stderr, "aa (release): ") orelse return error.TestExpectedContains;
    try testing.expect(last_plan < first_build);

    try expectContains(result.stderr, "aa: released 0.1.0");
    try expectContains(result.stderr, "bb: build failed");
    try expectContains(result.stderr, "skipped: cc");
    try expectGitOutput(tmp.dir, &.{ "log", "-1", "--format=%s" }, "aa 0.1.0: first");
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

// ---------------------------------------------------------------- changelog

fn expectStartsWith(haystack: []const u8, prefix: []const u8) !void {
    if (!std.mem.startsWith(u8, haystack, prefix)) {
        std.debug.print("expected to start with:\n{s}\nin:\n{s}\n", .{ prefix, haystack });
        return error.TestExpectedStartsWith;
    }
}

fn expectEndsWith(haystack: []const u8, suffix: []const u8) !void {
    if (!std.mem.endsWith(u8, haystack, suffix)) {
        std.debug.print("expected to end with:\n{s}\nin:\n{s}\n", .{ suffix, haystack });
        return error.TestExpectedEndsWith;
    }
}

test "release adds a CHANGELOG.md entry, commits it, and puts the changelog in the commit and tag body" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);

    // CRLF, trailing spaces, and outer blank lines get normalized.
    const changelog = "\r\n- one  \r\n- two\t\n  continued\n\n";
    const result = try runWithInput(iso, tmp.dir, &.{ "tool", "--release", "--desc", "first cut", "--changelog", changelog }, "");
    defer result.deinit();
    try expectSuccess(result);

    const body = "- one\n- two\n  continued";
    const file = try util.readFile(tmp.dir, "CHANGELOG.md");
    defer testing.allocator.free(file);
    try expectStartsWith(file, "# Changelog\n\n## tool 0.1.0 -- ");
    try expectEndsWith(file, "\n\n> first cut\n\n" ++ body ++ "\n");

    try expectGitOutput(tmp.dir, &.{ "show", "--name-only", "--format=", "HEAD" }, "CHANGELOG.md\nii.re.zon");
    try expectGitOutput(tmp.dir, &.{ "status", "--porcelain" }, "");
    try expectGitOutput(tmp.dir, &.{ "log", "-1", "--format=%s" }, "tool 0.1.0: first cut");
    try expectGitOutput(tmp.dir, &.{ "log", "-1", "--format=%b" }, body);
    try expectGitOutput(tmp.dir, &.{ "tag", "-l", "--format=%(contents)", "tool-v0.1.0" }, "tool 0.1.0: first cut\n\n" ++ body);
}

test "a release inserts its entry above the newest one and keeps hand edits" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    const original = "# Changelog\n\nhand written intro\n\n## tool 1.2.3 -- 26.01.02 03:04\n\nrelease 1.2.3\n\nold notes, fixed by hand\n";
    try util.writeFile(tmp.dir, "CHANGELOG.md", original);
    try writeRelease(tmp.dir, "1.2.3");

    const result = try runWithInput(iso, tmp.dir, &.{ "tool", "-r", "--desc", "fixes", "--changelog", "- new notes" }, "");
    defer result.deinit();
    try expectSuccess(result);

    const file = try util.readFile(tmp.dir, "CHANGELOG.md");
    defer testing.allocator.free(file);
    try expectStartsWith(file, "# Changelog\n\nhand written intro\n\n## tool 1.2.4 -- ");
    try expectEndsWith(file, "\n\n> fixes\n\n- new notes\n\n" ++ original["# Changelog\n\nhand written intro\n\n".len..]);
}

test "releasing two targets adds an entry per commit, newest first" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupRepoWithConfig(tmp.dir,
        \\.{
        \\    .{ .name = "aa", .lang = .cmd, .out = "out/aa", .dev = .{ "sh", "build.sh", "aa" }, .release = .{ "sh", "build.sh", "aa" }, .@"test" = .{} },
        \\    .{ .name = "bb", .lang = .cmd, .out = "out/bb", .dev = .{ "sh", "build.sh", "bb" }, .release = .{ "sh", "build.sh", "bb" }, .@"test" = .{} },
        \\}
        \\
    );

    const result = iso.run(tmp.dir, &.{ "aa", "bb", "--release", "--desc", "first", "--changelog", "- notes" });
    defer result.deinit();
    try expectSuccess(result);

    const file = try util.readFile(tmp.dir, "CHANGELOG.md");
    defer testing.allocator.free(file);
    const bb_index = std.mem.indexOf(u8, file, "## bb 0.1.0 -- ") orelse return error.TestExpectedContains;
    const aa_index = std.mem.indexOf(u8, file, "## aa 0.1.0 -- ") orelse return error.TestExpectedContains;
    try testing.expect(bb_index < aa_index);

    // The aa commit holds only the aa entry.
    const aa_file = try gitOutput(tmp.dir, &.{ "show", "aa-v0.1.0:CHANGELOG.md" });
    defer testing.allocator.free(aa_file);
    try testing.expect(std.mem.indexOf(u8, aa_file, "## bb ") == null);
    try expectContains(aa_file, "## aa 0.1.0 -- ");
}

test "a rollback puts back the CHANGELOG.md that was there" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    // Builds while the commit is pending, fails once it is real.
    try setupRepoWithConfig(tmp.dir, toolConfigWithRelease(
        \\"sh", "-c", "test \"$II_COMMIT\" = pending && sh build.sh tool"
    , ""));
    const original = "# Changelog\n\n## tool 1.0.0 -- 26.01.02 03:04\n\nrelease 1.0.0\n\nnotes\n";
    try util.writeFile(tmp.dir, "CHANGELOG.md", original);
    try writeRelease(tmp.dir, "1.0.0");
    const head = try gitHead(tmp.dir);
    defer testing.allocator.free(head);

    const result = try runWithInput(iso, tmp.dir, &.{ "tool", "--release", "--desc", "nope", "--changelog", "- notes" }, "");
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "tool: rolled back, ii.re.zon, CHANGELOG.md, and git are as they were");
    try expectGitUnchanged(tmp.dir, head);

    const after = try util.readFile(tmp.dir, "CHANGELOG.md");
    defer testing.allocator.free(after);
    try testing.expectEqualStrings(original, after);
}

test "an ignored CHANGELOG.md stops the release before anything is committed" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const iso = try Isolated.init(tmp.dir);
    defer iso.deinit();
    try setupToolRepo(tmp.dir);
    try util.writeFile(tmp.dir, ".gitignore", "env.txt\nout/\nbin/\nstore/\ninput.txt\nCHANGELOG.md\n");
    try commitAll(tmp.dir);
    const head = try gitHead(tmp.dir);
    defer testing.allocator.free(head);

    const result = try runWithInput(iso, tmp.dir, &.{ "tool", "--release", "--desc", "x", "--changelog", "- notes" }, "");
    defer result.deinit();
    try testing.expectEqual(@as(?u8, 1), result.code);
    try expectContains(result.stderr, "CHANGELOG.md is ignored by git, but releases commit it");
    try expectGitUnchanged(tmp.dir, head);
    try testing.expect(!util.fileExists(tmp.dir, "CHANGELOG.md"));
}
