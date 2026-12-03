//! Build stamp for every executable's --version and --help.
//!
//! Under `ii` (see ii.zon), the stamp comes from the II_* env vars ii sets.
//! A plain `zig build` falls back to git, the clock, and ii-release.zon:
//!   version: II_VERSION, else this exe's entry in ii-release.zon, else 0.0.0
//!   commit:  II_COMMIT, else `git rev-parse HEAD`, else "unknown"
//!   dirty:   II_DIRTY == "1", else `git status --porcelain` is not empty
//!   date:    II_DATE, else `date`
//!   desc:    II_DESC, else "dev"
const std = @import("std");
const zon_map = @import("../util/zon_map.zig");

const BuildConfig = @This();

target: std.Build.ResolvedTarget,
optimize: std.lang.Optimize,
build: *std.Build,

/// set when ii is building, then it applies to every exe in this build
env_version: ?[]const u8,
/// versions from ii-release.zon, keyed by exe name
released_versions: []const zon_map.Entry(Release),
/// full git commit hash of HEAD, "pending" during an ii release check build,
/// or "unknown" outside a git checkout
commit_id: []const u8,
/// the working tree had uncommitted or untracked changes, so HEAD is not the code that was built
dirty: bool,
description: []const u8,
date: []const u8,

const Release = struct {
    version: []const u8,
    desc: []const u8 = "",
    date: []const u8 = "",
};

pub fn init(b: *std.Build) BuildConfig {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // the stamp depends on env vars, git state, the clock, and ii-release.zon,
    // none of which zig's configure cache tracks, so poison it or every build
    // would reuse the first stamp
    b.graph.poisonCache();

    // git -C "" keeps the current dir, which is fine if the root path is empty
    const repo_root = b.root.toString(b.graph.arena) catch @panic("OOM");

    const commit_id = env(b, "II_COMMIT") orelse
        if (runStdout(b, &.{ "git", "-C", repo_root, "rev-parse", "HEAD" })) |stdout|
            std.mem.trim(u8, stdout, "\n\t ")
        else
            "unknown";

    const dirty = if (env(b, "II_DIRTY")) |value|
        std.mem.eql(u8, value, "1")
    else if (std.mem.eql(u8, commit_id, "unknown"))
        false
    else
        runStdout(b, &.{ "git", "-C", repo_root, "status", "--porcelain" }) != null;

    // TODO: make my own date formatter
    const date = env(b, "II_DATE") orelse
        runStdout(b, &.{ "date", "+%y.%m.%d %H:%M" }) orelse
        "yy.mm.dd hh:mm";

    return .{
        .build = b,
        .target = target,
        .optimize = optimize,
        .env_version = env(b, "II_VERSION"),
        .released_versions = readReleasedVersions(b, repo_root),
        .commit_id = commit_id,
        .dirty = dirty,
        .description = std.mem.trim(u8, env(b, "II_DESC") orelse "dev", "\n\t "),
        .date = std.mem.trim(u8, date, "\n\t "),
    };
}

pub fn version(self: BuildConfig, exe_name: []const u8) []const u8 {
    if (self.env_version) |value| return value;
    for (self.released_versions) |entry| {
        if (std.mem.eql(u8, entry.name, exe_name)) return entry.value.version;
    }
    return "0.0.0";
}

/// "<version> <short commit>[-dirty] (<date>) '<description>'"
pub fn versionLine(self: BuildConfig, exe_name: []const u8) []const u8 {
    const commit_short = self.commit_id[0..@min(self.commit_id.len, 8)];
    return self.build.fmt("{s} {s}{s} ({s}) '{s}'", .{
        self.version(exe_name),
        commit_short,
        if (self.dirty) "-dirty" else "",
        self.date,
        self.description,
    });
}

pub fn createBuildOptionModule(self: BuildConfig, exe_name: []const u8) *std.Build.Module {
    var config = self.build.addOptions();
    config.addOption([]const u8, "date", self.date);
    config.addOption([]const u8, "commit_id", self.commit_id);
    config.addOption(bool, "dirty", self.dirty);
    config.addOption([]const u8, "version", self.version(exe_name));
    config.addOption([]const u8, "description", self.description);
    config.addOption([]const u8, "version_line", self.versionLine(exe_name));
    return config.createModule();
}

/// a non-empty env var
fn env(b: *std.Build, key: []const u8) ?[]const u8 {
    const value = b.graph.environ_map.get(key) orelse return null;
    return if (value.len == 0) null else value;
}

/// ii-release.zon entries, or none if the file is missing or broken
/// (ii reports a broken file, the build just falls back to 0.0.0)
fn readReleasedVersions(b: *std.Build, repo_root: []const u8) []const zon_map.Entry(Release) {
    const arena = b.graph.arena;
    const path = std.fs.path.join(arena, &.{ if (repo_root.len == 0) "." else repo_root, "ii-release.zon" }) catch @panic("OOM");
    const source = std.Io.Dir.cwd().readFileAllocOptions(b.graph.io, path, arena, .limited(1024 * 1024), .of(u8), 0) catch return &.{};
    var error_message: []const u8 = "";
    return zon_map.parse(Release, .{
        .gpa = arena,
        .arena = arena,
        .source = source,
        .path = path,
        .error_message = &error_message,
    }) catch &.{};
}

/// run a command at configure time and return its stdout, or null if it failed or printed nothing
fn runStdout(b: *std.Build, argv: []const []const u8) ?[]const u8 {
    if (!std.process.can_spawn) return null;
    return switch (b.runFallible(argv, .{ .stderr_behavior = .ignore })) {
        .success => |stdout| if (stdout.len == 0) null else stdout,
        else => null,
    };
}
