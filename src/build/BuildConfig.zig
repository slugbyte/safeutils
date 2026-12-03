//! Build stamp for every executable's --version and --help.
//!
//! ii passes the stamp as -D options (see `ii --help`, "Setting up a zig
//! build"). They are part of zig's configure cache key, so nothing here reads
//! git, the clock, env vars, or files, and a plain `zig build` stays cached.
//!
//!   -Dii-target   the exe ii is building: only it gets version, desc, and date
//!   -Dii-version  else 0.0.0
//!   -Dii-desc     else "dev"
//!   -Dii-date     else "dev"
//!   -Dii-commit   else "dev"
//!   -Dii-dirty    else false
const std = @import("std");

const BuildConfig = @This();

target: std.Build.ResolvedTarget,
optimize: std.lang.Optimize,
build: *std.Build,

/// the exe ii stamps with version, desc, and date. null stamps every exe.
ii_target: ?[]const u8,
ii_version: []const u8,
ii_desc: []const u8,
ii_date: []const u8,
/// full git commit hash of what ii built, "pending" during an ii release
/// check build, "dev" outside ii
commit_id: []const u8,
/// the working tree had uncommitted or untracked changes, so the commit is not the code that was built
dirty: bool,

pub fn init(b: *std.Build) BuildConfig {
    return .{
        .build = b,
        .target = b.standardTargetOptions(.{}),
        .optimize = b.standardOptimizeOption(.{}),
        .ii_target = b.option([]const u8, "ii-target", "Set by ii: the exe it is building"),
        .ii_version = b.option([]const u8, "ii-version", "Set by ii: the version stamp") orelse "0.0.0",
        .ii_desc = b.option([]const u8, "ii-desc", "Set by ii: the release desc") orelse "dev",
        .ii_date = b.option([]const u8, "ii-date", "Set by ii: the release date") orelse "dev",
        .commit_id = b.option([]const u8, "ii-commit", "Set by ii: the commit built") orelse "dev",
        .dirty = b.option(bool, "ii-dirty", "Set by ii: the tree had uncommitted changes") orelse false,
    };
}

/// ii is stamping this exe
fn stamped(self: BuildConfig, exe_name: []const u8) bool {
    const target = self.ii_target orelse return true;
    return std.mem.eql(u8, target, exe_name);
}

pub fn version(self: BuildConfig, exe_name: []const u8) []const u8 {
    return if (self.stamped(exe_name)) self.ii_version else "0.0.0";
}

fn descriptionFor(self: BuildConfig, exe_name: []const u8) []const u8 {
    return if (self.stamped(exe_name)) self.ii_desc else "dev";
}

fn dateFor(self: BuildConfig, exe_name: []const u8) []const u8 {
    return if (self.stamped(exe_name)) self.ii_date else "dev";
}

/// "<version> <short commit>[-dirty] (<date>) '<description>'"
pub fn versionLine(self: BuildConfig, exe_name: []const u8) []const u8 {
    const commit_short = self.commit_id[0..@min(self.commit_id.len, 8)];
    return self.build.fmt("{s} {s}{s} ({s}) '{s}'", .{
        self.version(exe_name),
        commit_short,
        if (self.dirty) "-dirty" else "",
        self.dateFor(exe_name),
        self.descriptionFor(exe_name),
    });
}

pub fn createBuildOptionModule(self: BuildConfig, exe_name: []const u8) *std.Build.Module {
    var config = self.build.addOptions();
    config.addOption([]const u8, "date", self.dateFor(exe_name));
    config.addOption([]const u8, "commit_id", self.commit_id);
    config.addOption(bool, "dirty", self.dirty);
    config.addOption([]const u8, "version", self.version(exe_name));
    config.addOption([]const u8, "description", self.descriptionFor(exe_name));
    config.addOption([]const u8, "version_line", self.versionLine(exe_name));
    return config.createModule();
}
