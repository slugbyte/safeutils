const std = @import("std");

const BuildConfig = @This();

target: std.Build.ResolvedTarget,
optimize: std.lang.Optimize,
build: *std.Build,

version: []const u8,
/// full git commit hash of HEAD, or "unknown" outside a git checkout
commit_id: []const u8,
/// the working tree had uncommitted or untracked changes, so HEAD is not the code that was built
dirty: bool,
description: []const u8,
date: []const u8,
/// "<version> <short commit>[-dirty] (<date>) '<description>'"
version_line: []const u8,

pub fn init(b: *std.Build) BuildConfig {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // git -C "" keeps the current dir, which is fine if the root path is empty
    const repo_root = b.root.toString(b.graph.arena) catch @panic("OOM");
    const commit_id = if (runStdout(b, &.{ "git", "-C", repo_root, "rev-parse", "HEAD" })) |stdout|
        std.mem.trim(u8, stdout, "\n\t ")
    else
        "unknown";
    const dirty = if (std.mem.eql(u8, commit_id, "unknown"))
        false
    else
        runStdout(b, &.{ "git", "-C", repo_root, "status", "--porcelain" }) != null;

    const maybe_description = b.option(
        []const u8,
        "desc",
        "Short feature description for the build (required for release).",
    );

    const is_release = optimize != .debug;
    if (is_release and maybe_description == null) {
        @panic("release builds require -Ddesc=\"...\"");
    }

    const description = maybe_description orelse "dev";

    // TODO: make my own date formatter
    const date = runStdout(b, &.{
        "date",
        "+%y.%m.%d %H:%M",
    }) orelse "yy.mm.dd hh:mm";

    const build_zon = @import("../../build.zig.zon");
    const date_trimmed = std.mem.trim(u8, date, "\n\t ");
    const description_trimmed = std.mem.trim(u8, description, "\n\t ");
    const commit_short = commit_id[0..@min(commit_id.len, 8)];

    return .{
        .build = b,
        .target = target,
        .optimize = optimize,
        .version = build_zon.version,
        .date = date_trimmed,
        .commit_id = commit_id,
        .dirty = dirty,
        .description = description_trimmed,
        .version_line = b.fmt("{s} {s}{s} ({s}) '{s}'", .{
            build_zon.version,
            commit_short,
            if (dirty) "-dirty" else "",
            date_trimmed,
            description_trimmed,
        }),
    };
}

pub fn createBuildOptionModule(self: BuildConfig) *std.Build.Module {
    var config = self.build.addOptions();
    config.addOption([]const u8, "date", self.date);
    config.addOption([]const u8, "commit_id", self.commit_id);
    config.addOption(bool, "dirty", self.dirty);
    config.addOption([]const u8, "version", self.version);
    config.addOption([]const u8, "description", self.description);
    config.addOption([]const u8, "version_line", self.version_line);
    return config.createModule();
}

/// run a command at configure time and return its stdout, or null if it failed or printed nothing
/// the output (git hash, dirty state, date) is not tracked by zig's configure
/// cache, so poison it or every build would reuse the first stamp
fn runStdout(b: *std.Build, argv: []const []const u8) ?[]const u8 {
    b.graph.poisonCache();
    if (!std.process.can_spawn) return null;
    return switch (b.runFallible(argv, .{ .stderr_behavior = .ignore })) {
        .success => |stdout| if (stdout.len == 0) null else stdout,
        else => null,
    };
}
