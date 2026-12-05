const std = @import("std");
const util = @import("util");
const build_option = @import("build_option");
const Store = @import("ii/Store.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const ArgIterator = util.ArgIterator;
const FlagParser = util.FlagParser;
const FlagIterator = util.FlagIterator;
const Reporter = util.Reporter;

const MAX_CONFIG_BYTES: usize = 1024 * 1024;
const MAX_CAPTURE_BYTES: usize = 256 * 1024;

pub const config_file_name = "ii.zon";
pub const release_file_name = "ii.re.zon";
pub const changelog_file_name = "CHANGELOG.md";

pub const help_msg =
    \\Usage: ii (target..) (--flags)
    \\  ii (install it): build and install the Zig, Rust, and other CLIs listed in ii.zon.
    \\  ii.zon is found in the current dir or the closest parent dir,
    \\  stopping at the git repo root.
    \\
    \\  ii never prompts and never reads stdin, so it is safe to run from scripts
    \\  and agents. Builds and tests also get no stdin. On success ii exits 0;
    \\  on any error it exits 1 with the reason on stderr.
    \\
    \\  ii                        List targets, their last release, and what is installed.
    \\  ii target..               Dev build each target, in order. Does not install.
    \\  ii target.. --dev         Dev build and install each as <name>-dev, next to <name>.
    \\
    \\  Release: (needs a clean working tree, never pushes)
    \\    ii target.. --release --desc "text" --changelog "text"
    \\                [--major | --minor | --patch | --set-version x.y.z]
    \\      --desc and --changelog are required. Write them like a commit message:
    \\      --desc is the subject line (short, one line, what changed), --changelog
    \\      is the body: a complete but concise list of "- " bullets, one per
    \\      change, including anything a user has to do differently.
    \\      The version comes from each target's last release in ii.re.zon:
    \\      --patch (the default when no version flag is given), --minor, or
    \\      --major bump it; --set-version sets it and must be greater. The first
    \\      release is always 0.1.0, except with --set-version.
    \\      With several targets, each gets the same desc, changelog, and bump.
    \\      For each target, in order:
    \\        1. build with II_COMMIT=pending and run .@"test" (skip with --no-check)
    \\        2. write ii.re.zon, add an entry to CHANGELOG.md, commit both as
    \\           "<target> <version>: <desc>" with the changelog as the message body,
    \\           tag <target>-v<version> with the same message
    \\        3. build again with the real commit and install that build
    \\      If step 3 fails, the commit and tag are removed. A failed target stops
    \\      the run: targets already released stay released, the rest are skipped.
    \\    Examples:
    \\      ii trash -r --desc "fix symlink handling" --changelog "..."        1.2.3 > 1.2.4
    \\      ii trash -r --minor --desc "add --backup" --changelog "..."         1.2.3 > 1.3.0
    \\      ii trash -r --set-version 2.0.0 --desc "x" --changelog "..."        1.2.3 > 2.0.0
    \\      git push --follow-tags                                              publish it
    \\
    \\  CHANGELOG.md: (next to ii.zon, one per repo, newest first)
    \\    # Changelog
    \\
    \\    ## trash 1.2.4 -- 26.12.04 10:12
    \\
    \\    > fix symlink handling
    \\
    \\    - <the --changelog bullets>
    \\  ii creates the file if it is missing and inserts each new entry above the
    \\  first line starting with "## ". Everything else is left as it is, so the
    \\  file can be edited by hand.
    \\
    \\  Install:
    \\    ii target.. --install   Install the release recorded in ii.re.zon, built from
    \\                            its tag in a temporary git worktree with the ii.zon
    \\                            at that tag (or reused from the store). What is
    \\                            checked out doesn't matter.
    \\  Installs only ever come from a release, never from whatever is checked out
    \\  (except --dev, as <name>-dev).
    \\
    \\  Installed files:
    \\    <bin dir>/<name> is a copy of the build. Every installed build is kept in
    \\    the store with its sha256, so ii knows the files it put there. A file ii
    \\    did not install is never replaced unless --trash or --backup is given.
    \\    The store keeps the last 5 builds of each name, so --undo goes back 5.
    \\
    \\  Undo and History: (target is an installed name, from any dir)
    \\    ii target.. --undo      Put back the previously installed version.
    \\    ii target.. --history   List the installed versions, newest first.
    \\    ii --list               List everything ii has installed.
    \\
    \\  ii.zon:
    \\    .{
    \\      .spec = 1,  // file format version, so a future ii can migrate it
    \\      .targets = .{
    \\        .{
    \\            .name = "trash",  // the target and installed bin name
    \\            .lang = .zig,     // .zig (zig build) .rust (cargo) .cmd (args as argv)
    \\            .dev = .{"install-trash"},
    \\            .release = .{ "install-trash", "-Doptimize=ReleaseSafe" },
    \\            .@"test" = .{"test-trash"},  // run before a release, .{} for none
    \\            // .cmd only: .out = "out/trash",  // where the build leaves the binary
    \\        },
    \\      },
    \\    }
    \\  .dev, .release, and .@"test" are args for `zig build`, `cargo`, or the
    \\  whole argv for .cmd. With .rust and .cmd, .dev and .release can't be empty.
    \\  Every build runs from the ii.zon dir.
    \\
    \\  Setting up a zig build:
    \\    ii runs `zig build <args> -p <dir> -Dii-target=<name> -Dii-version=<v>
    \\    -Dii-desc=<d> -Dii-date=<d> -Dii-commit=<c> -Dii-dirty=<bool>` and
    \\    installs <dir>/bin/<name>. The tests get the same -Dii-* options. build.zig must:
    \\      - declare all six ii-* options (zig refuses -D options it doesn't know)
    \\      - stamp version, desc, and date only into the exe named by ii-target,
    \\        and commit and dirty into every exe
    \\      - have a step for each target that builds and installs only that exe
    \\        as bin/<name> (like `install-<name>`), and a step that runs only
    \\        its tests (like `test-<name>`), for .dev, .release, and .@"test"
    \\      - not set the prefix, ii sets it so zig-out is left alone
    \\      - not read git, the clock, or env vars for the stamp: zig caches the
    \\        configure step on the -D options, a plain `zig build` stays cached
    \\    For example:
    \\      const ii_target = b.option([]const u8, "ii-target", "set by ii");
    \\      const ii_version = b.option([]const u8, "ii-version", "set by ii") orelse "0.0.0";
    \\      const ii_desc = b.option([]const u8, "ii-desc", "set by ii") orelse "dev";
    \\      const ii_date = b.option([]const u8, "ii-date", "set by ii") orelse "dev";
    \\      const ii_commit = b.option([]const u8, "ii-commit", "set by ii") orelse "dev";
    \\      const ii_dirty = b.option(bool, "ii-dirty", "set by ii") orelse false;
    \\      // for each exe: stamped = ii_target == null or ii_target == exe name
    \\      const options = b.addOptions();
    \\      options.addOption([]const u8, "version", if (stamped) ii_version else "0.0.0");
    \\      exe.root_module.addOptions("build_option", options);
    \\      const install = b.step("install-trash", "Build and install trash");
    \\      install.dependOn(&b.addInstallArtifact(exe, .{}).step);
    \\
    \\  Setting up a rust build:
    \\    ii runs `cargo <args> --message-format=json-render-diagnostics` with the
    \\    stamp in env vars, and installs the executable cargo reports: the only one,
    \\    or the one named <name>. So:
    \\      - .dev and .release are `build` commands, like .{ "build", "--bin", "x" }
    \\        or .{ "build", "--release", "--manifest-path", "sub/Cargo.toml" }
    \\      - if the build makes several executables, add `--bin <name>`
    \\      - read the stamp at compile time, cargo rebuilds when it changes:
    \\          const VERSION: &str = match option_env!("II_VERSION") {
    \\              Some(v) => v,
    \\              None => "0.0.0",
    \\          };
    \\      - print II_VERSION in --version, not CARGO_PKG_VERSION: ii never
    \\        changes Cargo.toml
    \\    The env vars: II_TARGET II_VERSION II_DESC II_DATE II_COMMIT
    \\    II_DIRTY (1 or 0) II_VARIANT (dev or release). A plain `cargo build`
    \\    has none of them.
    \\
    \\  Setting up a cmd build:
    \\    ii runs the args as a command with the same env vars, then installs .out.
    \\
    \\  Flags:
    \\  -r --release        Make a new release of each target and install it.
    \\  --major             With --release: bump the major version, 1.2.3 > 2.0.0.
    \\  --minor             With --release: bump the minor version, 1.2.3 > 1.3.0.
    \\  --patch             With --release: bump the patch version, 1.2.3 > 1.2.4.
    \\                      The default when no version flag is given.
    \\  --set-version x.y.z With --release: release exactly this version, no leading zeros.
    \\  --desc text         With --release (required): a short description, like the
    \\                      first line of a commit message. Goes in ii.re.zon, the
    \\                      commit subject, and the binary's version stamp.
    \\                      One line, can't be empty or start with '-'.
    \\  --changelog text    With --release (required): every change, like the body of a
    \\                      commit message. Goes in CHANGELOG.md and the commit and
    \\                      tag message body. Only "- " bullets, one per line; continue
    \\                      a long bullet on a line indented by two spaces. No
    \\                      headings, paragraphs, or blank lines. Example:
    \\                        --changelog "- add --backup
    \\                        - --trash no longer follows symlinks"
    \\  --no-check          With --release: skip the check build and .@"test", commit
    \\                      and tag right away. The commit and tag are still removed
    \\                      if the build fails.
    \\  -i --install        Install the recorded release of each target.
    \\  -d --dev            Install a dev build as <name>-dev. With --undo, --history:
    \\                      use <name>-dev.
    \\  -u --undo           Undo the last install of each target.
    \\  --history           List the installed versions of each target.
    \\  -l --list           List everything ii has installed.
    \\  --force             With --release, --install, --dev: install over a <name> that
    \\                      another repo's target installed.
    \\  -t --trash          With --release, --install, --dev, --undo: trash a file at <name>
    \\                      that ii did not install.
    \\  -b --backup         Same, but move it to <name>.backup~.
    \\  --bin-dir dir       Install dir. env: SAFEUTILS_II_BIN_DIR (default: ~/.local/bin)
    \\  --store-dir dir     Install history and every installed build.
    \\                      env: SAFEUTILS_II_STORE_DIR (default: $XDG_DATA_HOME/ii)
    \\  -s --silent         Only print errors and build tool output.
    \\  -v --version        Print version.
    \\  -h --help           Display this help.
;

const Lang = enum { zig, rust, cmd };

const VariantKind = enum { dev, release };

/// the file format version of ii.zon and ii.re.zon. bump it when either
/// format changes, and teach parseFile to migrate the older one
const spec_version: u32 = 1;

/// ii.zon
const ConfigFile = struct {
    spec: u32,
    targets: []const TargetConfig,
};

/// ii.re.zon
const ReleaseFile = struct {
    spec: u32,
    releases: []const Release,
};

/// one entry of ii.zon. .dev, .release, and .test are `zig build <args>`,
/// `cargo <args>`, or `<args>` for .cmd
const TargetConfig = struct {
    /// target name and installed bin name
    name: []const u8,
    lang: Lang,
    dev: []const []const u8,
    release: []const []const u8,
    /// run before a release, empty for none
    @"test": []const []const u8,
    out: ?[]const u8 = null,
};

/// one entry of ii.re.zon, written by `ii --release`
const Release = struct {
    name: []const u8,
    version: []const u8,
    desc: []const u8,
    date: []const u8,
};

const Target = struct {
    name: []const u8,
    config: TargetConfig,
    release: ?Release,
};

const Project = struct {
    /// absolute path of the dir holding ii.zon
    root: []const u8,
    config_path: []const u8,
    release_path: []const u8,
    changelog_path: []const u8,
    targets: []const Target,
    /// every entry of ii.re.zon, including ones for removed targets
    releases: []const Release,
    /// set for builds in a temporary worktree: cargo builds there share the
    /// repo's target dir, so they don't start from scratch
    cargo_target_dir: ?[]const u8 = null,

    fn find(self: Project, name: []const u8) ?*const Target {
        for (self.targets) |*target| {
            if (std.mem.eql(u8, target.name, name)) return target;
        }
        return null;
    }
};

/// git and clock info shared by every build in one run
const Stamp = struct {
    commit: []const u8,
    dirty: bool,
    date: []const u8,

    fn commitShort(self: Stamp) []const u8 {
        return self.commit[0..@min(self.commit.len, 8)];
    }
};

/// a step failed and its error is already in the reporter
const Failed = error{Failed};

pub fn main(init: std.process.Init) !void {
    // process arena -- freed on process exit
    const arena = init.arena.allocator();
    var ctx = try Context.init(arena, init);

    if (ctx.reporter.isError()) {
        ctx.reporter.EXIT_WITH_REPORT(1);
    }

    if (ctx.flag_help) {
        util.log("{s}\n\n  Version:\n    {s}", .{ help_msg, build_option.version_line });
        ctx.reporter.EXIT_WITH_REPORT(0);
    }

    if (ctx.flag_version) {
        util.log("ii version: {s}", .{build_option.version_line});
        ctx.reporter.EXIT_WITH_REPORT(0);
    }

    try validateFlags(&ctx);

    if (ctx.flag_list) {
        try resolveDirs(&ctx);
        var store = try openStore(&ctx);
        listInstalled(&store);
        ctx.reporter.EXIT_WITH_REPORT(0);
    }

    if (ctx.flag_undo or ctx.flag_history) {
        try resolveDirs(&ctx);
        // names are bin names, so this works from any dir
        var store = try openStore(&ctx);
        for (ctx.positionals, 0..) |name, i| {
            undoOrHistory(&ctx, &store, try installName(&ctx, name)) catch |err| switch (err) {
                error.Failed => try exitSkipped(&ctx, ctx.positionals[i + 1 ..]),
                else => return err,
            };
        }
        ctx.reporter.EXIT_WITH_REPORT(0);
    }

    const project = try loadProject(&ctx);

    if (ctx.positionals.len == 0) {
        try listTargets(&ctx, project);
        ctx.reporter.EXIT_WITH_REPORT(0);
    }

    // resolve every name before building anything
    var targets: std.ArrayList(*const Target) = .empty;
    for (ctx.positionals) |name| {
        if (project.find(name)) |target| {
            try targets.append(arena, target);
        } else {
            try ctx.reporter.pushError("unknown target: {s} (targets: {s})", .{ name, try targetNameList(arena, project) });
        }
    }
    if (ctx.reporter.isError()) {
        ctx.reporter.EXIT_WITH_REPORT(1);
    }

    const stamp = try readStamp(&ctx, project.root);
    // builds use the store dir for their output
    try resolveDirs(&ctx);

    if (ctx.flag_release) {
        try resolveDirs(&ctx);
        try releaseTargets(&ctx, project, targets.items, stamp);
        ctx.reporter.EXIT_WITH_REPORT(0);
    }

    if (ctx.flag_install) {
        try resolveDirs(&ctx);
        var store = try openStore(&ctx);
        for (targets.items) |target| {
            if (target.release == null) {
                try ctx.reporter.pushError("{s}: no release in {s}, make one with --release", .{ target.name, release_file_name });
                continue;
            }
            checkInstall(&ctx, project, &store, target.*, target.name) catch |err| switch (err) {
                error.Failed => {},
                else => return err,
            };
        }
        if (ctx.reporter.isError()) ctx.reporter.EXIT_WITH_REPORT(1);
        for (targets.items, 0..) |target, i| {
            installRelease(&ctx, project, &store, target.*) catch |err| switch (err) {
                error.Failed => try exitSkipped(&ctx, ctx.positionals[i + 1 ..]),
                else => return err,
            };
        }
        ctx.reporter.EXIT_WITH_REPORT(0);
    }

    if (ctx.flag_dev) {
        try resolveDirs(&ctx);
        var store = try openStore(&ctx);
        for (targets.items) |target| {
            checkInstall(&ctx, project, &store, target.*, try installNameFor(&ctx, target.*, .dev)) catch |err| switch (err) {
                error.Failed => {},
                else => return err,
            };
        }
        if (ctx.reporter.isError()) ctx.reporter.EXIT_WITH_REPORT(1);
        for (targets.items, 0..) |target, i| {
            installDev(&ctx, project, &store, target.*, stamp) catch |err| switch (err) {
                error.Failed => try exitSkipped(&ctx, ctx.positionals[i + 1 ..]),
                else => return err,
            };
        }
        ctx.reporter.EXIT_WITH_REPORT(0);
    }

    for (targets.items, 0..) |target, i| {
        _ = buildTarget(&ctx, project, target.*, .dev, stamp) catch |err| switch (err) {
            error.Failed => try exitSkipped(&ctx, ctx.positionals[i + 1 ..]),
            else => return err,
        };
    }

    ctx.reporter.EXIT_WITH_REPORT(0);
}

fn validateFlags(ctx: *Context) !void {
    const mode_count = @as(u8, @intFromBool(ctx.flag_release)) +
        @intFromBool(ctx.flag_install) +
        @intFromBool(ctx.flag_undo) +
        @intFromBool(ctx.flag_history) +
        @intFromBool(ctx.flag_list);
    if (mode_count > 1) {
        try ctx.reporter.pushError("--release, --install, --undo, --history, and --list can't be combined", .{});
    }
    if (ctx.flag_dev and (ctx.flag_release or ctx.flag_install or ctx.flag_list)) {
        try ctx.reporter.pushError("--dev can't be combined with --release, --install, or --list", .{});
    }
    const installs = ctx.flag_release or ctx.flag_install or (ctx.flag_dev and !(ctx.flag_undo or ctx.flag_history));
    if (ctx.flag_force and !installs) {
        try ctx.reporter.pushError("--force goes with --release, --install, or --dev", .{});
    }
    if (ctx.flag_trash and ctx.flag_backup) {
        try ctx.reporter.pushError("--trash and --backup can't be combined", .{});
    }
    if ((ctx.flag_trash or ctx.flag_backup) and !(installs or ctx.flag_undo)) {
        try ctx.reporter.pushError("--trash and --backup go with --release, --install, --dev, or --undo", .{});
    }
    const bump_count = @as(u8, @intFromBool(ctx.flag_major)) +
        @intFromBool(ctx.flag_minor) +
        @intFromBool(ctx.flag_patch) +
        @intFromBool(ctx.flag_set_version != null);
    if (bump_count > 1) {
        try ctx.reporter.pushError("--major, --minor, --patch, and --set-version can't be combined", .{});
    }
    if (bump_count > 0 or ctx.flag_desc != null or ctx.flag_changelog != null) {
        if (!ctx.flag_release) {
            try ctx.reporter.pushError("--major, --minor, --patch, --set-version, --desc, and --changelog go with --release", .{});
        }
    }
    // ii never prompts, so a release has to get its desc and changelog from the command line.
    if (ctx.flag_release and ctx.flag_desc == null) {
        try ctx.reporter.pushError("--release needs --desc", .{});
    }
    if (ctx.flag_release and ctx.flag_changelog == null) {
        try ctx.reporter.pushError("--release needs --changelog", .{});
    }
    if (ctx.flag_set_version) |text| {
        if (parseVersion(text) == null) try ctx.reporter.pushError("--set-version {s}: the version must look like 1.2.3 (no leading zeros)", .{text});
    }
    if (ctx.flag_no_check and !ctx.flag_release) {
        try ctx.reporter.pushError("--no-check goes with --release", .{});
    }
    if (ctx.flag_desc) |desc| {
        if (util.trim(desc).len == 0) {
            try ctx.reporter.pushError("--desc can't be empty", .{});
        } else if (desc[0] == '-') {
            try ctx.reporter.pushError("--desc value can't start with '-': {s}", .{desc});
        } else if (std.mem.indexOfAny(u8, desc, "\r\n") != null) {
            try ctx.reporter.pushError("--desc must be one line", .{});
        }
    }
    if (ctx.flag_changelog) |changelog| {
        const body = try normalizeChangelog(ctx.arena, changelog);
        if (body.len == 0) {
            try ctx.reporter.pushError("--changelog can't be empty", .{});
        } else if (std.mem.startsWith(u8, changelog, "--")) {
            // A bullet starts with "- ", a flag with "--": the text was left out.
            try ctx.reporter.pushError("--changelog value can't start with '--': {s}", .{changelog});
        } else if (findNonBulletLine(body)) |line| {
            try ctx.reporter.pushError("--changelog must be a list of \"- \" bullets with no blank lines (continue a bullet on a line indented by two spaces), not: '{s}'", .{line});
        }
    }
    if (ctx.flag_list and ctx.positionals.len > 0) {
        try ctx.reporter.pushError("--list takes no targets", .{});
    }
    if (ctx.positionals.len == 0) {
        if (ctx.flag_dev and !ctx.flag_list) try ctx.reporter.pushError("--dev needs a target", .{});
        if (ctx.flag_release) try ctx.reporter.pushError("--release needs a target", .{});
        if (ctx.flag_install) try ctx.reporter.pushError("--install needs a target", .{});
        if (ctx.flag_undo) try ctx.reporter.pushError("--undo needs a target", .{});
        if (ctx.flag_history) try ctx.reporter.pushError("--history needs a target", .{});
    }
    if (ctx.reporter.isError()) {
        ctx.reporter.EXIT_WITH_REPORT(1);
    }
}

/// report the targets that were not reached after a failure, then exit 1
fn exitSkipped(ctx: *Context, skipped: []const []const u8) !noreturn {
    if (skipped.len > 0) {
        var names: std.ArrayList(u8) = .empty;
        for (skipped, 0..) |name, i| {
            if (i > 0) try names.appendSlice(ctx.arena, ", ");
            try names.appendSlice(ctx.arena, name);
        }
        try ctx.reporter.pushWarning("skipped: {s}", .{names.items});
    }
    ctx.reporter.EXIT_WITH_REPORT(1);
}

fn listTargets(ctx: *Context, project: Project) !void {
    if (project.targets.len == 0) {
        util.log("no targets in {s}", .{project.config_path});
        return;
    }

    // what is installed is extra, so a missing or broken store just leaves it out
    try resolveDirs(ctx);
    var error_message: []const u8 = "";
    var store: ?Store = Store.load(ctx.arena, ctx.gpa, ctx.io, ctx.store_dir, &error_message) catch null;

    var name_width: usize = 0;
    for (project.targets) |target| name_width = @max(name_width, target.name.len);

    util.log("targets in {s}", .{project.config_path});
    for (project.targets) |target| {
        const pad = padding(name_width, target.name.len);
        const installed = if (store) |*s| try installedSummary(ctx, s, project, target) else "";
        if (target.release) |release| {
            util.log("  {s}{s}  {s: <4}  {s} ({s}) '{s}'{s}", .{ target.name, pad, @tagName(target.config.lang), release.version, release.date, release.desc, installed });
        } else {
            util.log("  {s}{s}  {s: <4}  unreleased{s}", .{ target.name, pad, @tagName(target.config.lang), installed });
        }
    }
}

/// "  installed: <id>, dev: <id>" for what ii installed of this target, or ""
fn installedSummary(ctx: *Context, store: *Store, project: Project, target: Target) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const names = [_][]const u8{ target.name, try installNameFor(ctx, target, .dev) };
    const labels = [_][]const u8{ "installed", "dev" };
    for (names, labels) |name, label| {
        const entry = store.get(name) orelse continue;
        const build = entry.current() orelse continue;
        try out.print(ctx.arena, "{s}{s}: {s}", .{ if (out.items.len == 0) "  " else ", ", label, build.id });
        const ours = std.mem.eql(u8, build.repo, project.root) and std.mem.eql(u8, build.target, target.name);
        if (!ours) try out.print(ctx.arena, " (from {s} in {s})", .{ build.target, build.repo });
    }
    return out.items;
}

const spaces: [256]u8 = @splat(' ');

fn padding(width: usize, len: usize) []const u8 {
    return spaces[0..@min(spaces.len, width -| len)];
}

fn targetNameList(arena: Allocator, project: Project) ![]const u8 {
    if (project.targets.len == 0) return "none";
    var names: std.ArrayList(u8) = .empty;
    for (project.targets, 0..) |target, i| {
        if (i > 0) try names.appendSlice(arena, ", ");
        try names.appendSlice(arena, target.name);
    }
    return names.items;
}

// ---------------------------------------------------------------- config

fn loadProject(ctx: *Context) !Project {
    return try loadProjectOptional(ctx) orelse {
        const cwd = try std.process.currentPathAlloc(ctx.io, ctx.arena);
        try ctx.reporter.pushError("no {s} found in {s} or its parent dirs (up to the git repo root)", .{ config_file_name, cwd });
        ctx.reporter.EXIT_WITH_REPORT(1);
    };
}

/// null when there is no ii.zon, exits on a broken one
fn loadProjectOptional(ctx: *Context) !?Project {
    const root = try findRoot(ctx) orelse return null;
    const config_path = try std.fs.path.join(ctx.arena, &.{ root, config_file_name });
    const release_path = try std.fs.path.join(ctx.arena, &.{ root, release_file_name });

    const config_source = try readFileZ(ctx, config_path) orelse {
        try ctx.reporter.pushError("could not read {s}", .{config_path});
        ctx.reporter.EXIT_WITH_REPORT(1);
    };
    const configs = (try parseFile(ctx, ConfigFile, config_source, config_path)).targets;

    const releases = if (try readFileZ(ctx, release_path)) |release_source|
        (try parseFile(ctx, ReleaseFile, release_source, release_path)).releases
    else
        &.{};

    for (releases, 0..) |release, i| {
        for (releases[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.name, release.name)) {
                try ctx.reporter.pushError("{s}: {s} is listed twice", .{ release_path, release.name });
                break;
            }
        }
    }

    var targets: std.ArrayList(Target) = .empty;
    for (configs, 0..) |config, i| {
        const name = config.name;
        if (!isSafeName(name)) {
            try ctx.reporter.pushError("{s}: invalid target name '{s}' (use letters, digits, '.', '_', '-')", .{ config_path, name });
        }
        for (configs[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.name, name)) {
                try ctx.reporter.pushError("{s}: target {s} is listed twice", .{ config_path, name });
                break;
            }
        }
        if (config.lang != .zig) {
            inline for (.{ "dev", "release" }) |kind| {
                if (@field(config, kind).len == 0) {
                    try ctx.reporter.pushError("{s}: target {s}: .lang = .{t} needs .{s} args", .{ config_path, name, config.lang, kind });
                }
            }
        }
        if (config.lang == .zig) {
            if (config.out != null) {
                try ctx.reporter.pushError("{s}: target {s}: .lang = .zig takes no .out, ii builds into its own prefix", .{ config_path, name });
            }
            inline for (.{ "dev", "release" }) |kind| {
                if (setsPrefix(@field(config, kind))) {
                    try ctx.reporter.pushError("{s}: target {s}: .{s} can't set -p/--prefix, ii sets it", .{ config_path, name, kind });
                }
            }
        }
        if (config.lang == .rust and config.out != null) {
            try ctx.reporter.pushError("{s}: target {s}: .lang = .rust takes no .out, ii asks cargo where the binary is", .{ config_path, name });
        }
        if (config.lang == .cmd and config.out == null) {
            try ctx.reporter.pushError("{s}: target {s}: .lang = .cmd needs .out", .{ config_path, name });
        }

        var release: ?Release = null;
        for (releases) |entry| {
            if (std.mem.eql(u8, entry.name, name)) release = entry;
        }

        try targets.append(ctx.arena, .{
            .name = name,
            .config = config,
            .release = release,
        });
    }

    if (ctx.reporter.isError()) {
        ctx.reporter.EXIT_WITH_REPORT(1);
    }

    return .{
        .root = root,
        .config_path = config_path,
        .release_path = release_path,
        .changelog_path = try std.fs.path.join(ctx.arena, &.{ root, changelog_file_name }),
        .targets = targets.items,
        .releases = releases,
    };
}

/// walk up from the cwd to the first dir with ii.zon, stopping at the git repo root
fn findRoot(ctx: *Context) !?[]const u8 {
    var dir_path: []const u8 = try std.process.currentPathAlloc(ctx.io, ctx.arena);
    while (true) {
        if (pathExists(ctx, try std.fs.path.join(ctx.arena, &.{ dir_path, config_file_name }))) {
            return dir_path;
        }
        if (pathExists(ctx, try std.fs.path.join(ctx.arena, &.{ dir_path, ".git" }))) return null;
        dir_path = std.fs.path.dirname(dir_path) orelse return null;
    }
}

/// parse ii.zon or ii.re.zon, exits on a broken file or another .spec
fn parseFile(ctx: *Context, comptime T: type, source: [:0]const u8, path: []const u8) !T {
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    // check .spec first, so a file from an older or newer ii gets a clear error
    // instead of a field error. if this fails, the full parse below reports why.
    if (std.zon.parse.fromSlice(struct { spec: u32 }, .{
        .gpa = ctx.gpa,
        .arena = ctx.arena,
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    })) |head| {
        if (head.spec > spec_version) {
            try ctx.reporter.pushError("{s}: .spec = {d} is from a newer ii, this one reads .spec = {d}, update ii", .{ path, head.spec, spec_version });
            ctx.reporter.EXIT_WITH_REPORT(1);
        }
        if (head.spec < spec_version) {
            try ctx.reporter.pushError("{s}: .spec = {d} is not supported, this ii reads .spec = {d}", .{ path, head.spec, spec_version });
            ctx.reporter.EXIT_WITH_REPORT(1);
        }
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {},
    }
    return std.zon.parse.fromSlice(T, .{
        .gpa = ctx.gpa,
        .arena = ctx.arena,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            try ctx.reporter.pushError("{f}", .{diagnostics.fmt(path)});
            ctx.reporter.EXIT_WITH_REPORT(1);
        },
    };
}

/// null if the file does not exist
fn readFileZ(ctx: *Context, path: []const u8) !?[:0]const u8 {
    return Io.Dir.cwd().readFileAllocOptions(ctx.io, path, ctx.arena, .limited(MAX_CONFIG_BYTES), .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound => null,
        else => {
            try ctx.reporter.pushError("could not read {s}: {t}", .{ path, err });
            ctx.reporter.EXIT_WITH_REPORT(1);
        },
    };
}

fn pathExists(ctx: *Context, path: []const u8) bool {
    Io.Dir.cwd().access(ctx.io, path, .{}) catch return false;
    return true;
}

/// target names and bins end up in file paths, so keep them plain
fn isSafeName(name: []const u8) bool {
    if (name.len == 0 or name[0] == '.' or name[0] == '-') return false;
    for (name) |char| {
        if (!(std.ascii.isAlphanumeric(char) or char == '.' or char == '_' or char == '-')) return false;
    }
    return true;
}

// ---------------------------------------------------------------- build

fn readStamp(ctx: *Context, root: []const u8) !Stamp {
    const commit = if (try runCapture(ctx, &.{ "git", "-C", root, "rev-parse", "HEAD" })) |stdout|
        (if (stdout.len == 0) "unknown" else stdout)
    else
        "unknown";
    const dirty = if (std.mem.eql(u8, commit, "unknown"))
        false
    else if (try runCapture(ctx, &.{ "git", "-C", root, "status", "--porcelain" })) |stdout|
        stdout.len != 0
    else
        // can't tell, so don't claim the build matches the commit
        true;
    const date = (try runCapture(ctx, &.{ "date", "+%y.%m.%d %H:%M" })) orelse "yy.mm.dd hh:mm";
    return .{ .commit = commit, .dirty = dirty, .date = date };
}

/// trimmed stdout of a command that exited 0, or null
fn runCapture(ctx: *Context, argv: []const []const u8) !?[]const u8 {
    const result = std.process.run(ctx.arena, ctx.io, .{
        .argv = argv,
        .stdout_limit = .limited(MAX_CAPTURE_BYTES),
        .stderr_limit = .limited(MAX_CAPTURE_BYTES),
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return switch (result.term) {
        .exited => |code| if (code == 0) util.trim(result.stdout) else null,
        else => null,
    };
}

fn variantArgs(target: Target, kind: VariantKind) []const []const u8 {
    return switch (kind) {
        .dev => target.config.dev,
        .release => target.config.release,
    };
}

/// where the build leaves the binary, relative to the project root unless absolute
/// the binary a cargo build made, from its --message-format=json output: the
/// only executable, or the one named like the target
fn rustExecutable(ctx: *Context, target: Target, stdout: []const u8) ![]const u8 {
    const Message = struct {
        reason: []const u8,
        executable: ?[]const u8 = null,
        target: ?struct { name: []const u8 } = null,
    };
    var names: std.ArrayList([]const u8) = .empty;
    var paths: std.ArrayList([]const u8) = .empty;
    var lines_iter = std.mem.splitScalar(u8, stdout, '\n');
    while (lines_iter.next()) |line| {
        if (!std.mem.startsWith(u8, line, "{")) continue;
        const message = std.json.parseFromSliceLeaky(Message, ctx.arena, line, .{ .ignore_unknown_fields = true }) catch continue;
        if (!std.mem.eql(u8, message.reason, "compiler-artifact")) continue;
        const path = message.executable orelse continue;
        try paths.append(ctx.arena, path);
        try names.append(ctx.arena, if (message.target) |message_target| message_target.name else std.fs.path.basename(path));
    }
    if (paths.items.len == 1) return paths.items[0];
    for (names.items, paths.items) |name, path| {
        if (std.mem.eql(u8, name, target.name)) return path;
    }
    if (paths.items.len == 0) {
        return fail(ctx, "{s}: cargo built no executable (is .{s} a `build`?)", .{ target.name, "dev or .release" });
    }
    return fail(ctx, "{s}: cargo built {d} executables and none is named {s}, add `--bin <bin>` to the args", .{ target.name, paths.items.len, target.name });
}

/// value of `-x value`, `--xx value`, or `--xx=value` in args
/// zig args that set the install prefix: -p, --prefix, --prefix=...
fn setsPrefix(args: []const []const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--prefix") or std.mem.startsWith(u8, arg, "--prefix=")) return true;
    }
    return false;
}

/// the II_* env a build or test step runs with
/// version, desc, and date a build is stamped with
const StampText = struct { version: []const u8, desc: []const u8, date: []const u8 };

fn stampText(target: Target, kind: VariantKind, stamp: Stamp) StampText {
    return switch (kind) {
        .dev => .{
            .version = if (target.release) |release| release.version else "0.0.0",
            .desc = "dev",
            .date = stamp.date,
        },
        .release => .{
            .version = target.release.?.version,
            .desc = target.release.?.desc,
            .date = target.release.?.date,
        },
    };
}

/// the stamp as zig -D options, see "Setting up a zig build" in the help
fn appendZigStamp(ctx: *Context, argv: *std.ArrayList([]const u8), target: Target, kind: VariantKind, stamp: Stamp) !void {
    const arena = ctx.arena;
    const text = stampText(target, kind, stamp);
    try argv.appendSlice(arena, &.{
        try util.fmt(arena, "-Dii-target={s}", .{target.name}),
        try util.fmt(arena, "-Dii-version={s}", .{text.version}),
        try util.fmt(arena, "-Dii-desc={s}", .{text.desc}),
        try util.fmt(arena, "-Dii-date={s}", .{text.date}),
        try util.fmt(arena, "-Dii-commit={s}", .{stamp.commit}),
        try util.fmt(arena, "-Dii-dirty={}", .{stamp.dirty}),
    });
}

fn buildEnv(ctx: *Context, target: Target, kind: VariantKind, stamp: Stamp) !std.process.Environ.Map {
    var environ_map = try ctx.environ_map.clone(ctx.arena);
    const text = stampText(target, kind, stamp);
    try environ_map.put("II_VERSION", text.version);
    try environ_map.put("II_DESC", text.desc);
    try environ_map.put("II_DATE", text.date);
    try environ_map.put("II_COMMIT", stamp.commit);
    try environ_map.put("II_DIRTY", if (stamp.dirty) "1" else "0");
    try environ_map.put("II_VARIANT", @tagName(kind));
    try environ_map.put("II_TARGET", target.name);
    return environ_map;
}

/// run one build or test command from the project root with the II_* env
/// with `capture_stdout` the command's stdout is returned instead of shown
fn runStep(ctx: *Context, project: Project, target: Target, kind: VariantKind, stamp: Stamp, label: []const u8, argv: []const []const u8, capture_stdout: bool) ![]const u8 {
    var environ_map = try buildEnv(ctx, target, kind, stamp);
    if (project.cargo_target_dir) |dir| {
        if (environ_map.get("CARGO_TARGET_DIR") == null) try environ_map.put("CARGO_TARGET_DIR", dir);
    }
    if (!ctx.flag_silent) util.log("{s} ({s}): {s}", .{ target.name, label, try joinArgv(ctx.arena, argv) });

    var child = util.exec.spawn(ctx.io, .{
        .args = argv,
        // ii is never interactive, so a build or test that reads stdin sees end of input instead of waiting.
        .stdin = .ignore,
        .stdout = if (capture_stdout) .pipe else .inherit,
        .stderr = .inherit,
        .cwd = .{ .path = project.root },
        .environ_map = &environ_map,
    }) catch |err| switch (err) {
        error.FileNotFound => return fail(ctx, "{s}: '{s}' not found", .{ target.name, argv[0] }),
        else => return fail(ctx, "{s}: could not run '{s}': {t}", .{ target.name, argv[0], err }),
    };

    var stdout: []const u8 = "";
    if (capture_stdout) {
        var buffer: [4096]u8 = undefined;
        var reader = child.stdout.?.readerStreaming(ctx.io, &buffer);
        stdout = reader.interface.allocRemaining(ctx.arena, .limited(64 * 1024 * 1024)) catch |err| {
            _ = child.wait(ctx.io) catch {};
            return fail(ctx, "{s}: could not read the output of '{s}': {t}", .{ target.name, argv[0], err });
        };
    }

    switch (try child.wait(ctx.io)) {
        .exited => |code| if (code != 0) {
            return fail(ctx, "{s}: {s} failed ('{s}' exited with status {d})", .{ target.name, if (std.mem.eql(u8, label, "test")) "test" else "build", argv[0], code });
        },
        else => return fail(ctx, "{s}: {s} failed ('{s}' terminated unexpectedly)", .{ target.name, if (std.mem.eql(u8, label, "test")) "test" else "build", argv[0] }),
    }
    return stdout;
}

/// run the target's build, returns the absolute path of the built binary
fn buildTarget(ctx: *Context, project: Project, target: Target, kind: VariantKind, stamp: Stamp) ![]const u8 {
    const arena = ctx.arena;
    const args = variantArgs(target, kind);

    var argv: std.ArrayList([]const u8) = .empty;
    switch (target.config.lang) {
        .zig => try argv.appendSlice(arena, &.{ "zig", "build" }),
        .rust => try argv.append(arena, "cargo"),
        .cmd => {},
    }
    try argv.appendSlice(arena, args);
    // the release check build runs before the release commit exists
    const is_check = std.mem.eql(u8, stamp.commit, "pending");
    const label = if (is_check) "release check" else @tagName(kind);

    // zig builds go to ii's own prefix, so zig-out is left alone and ii knows
    // exactly where the binary is
    const zig_prefix = try std.fs.path.join(arena, &.{
        ctx.store_dir, "out", try util.fmt(arena, "{s}-{s}", .{ target.name, if (is_check) "check" else @tagName(kind) }),
    });
    if (target.config.lang == .zig) {
        Io.Dir.cwd().deleteTree(ctx.io, zig_prefix) catch {};
        try argv.appendSlice(arena, &.{ "-p", zig_prefix });
        try appendZigStamp(ctx, &argv, target, kind, stamp);
    }
    // cargo says where the binary is, see rustExecutable
    if (target.config.lang == .rust) try argv.append(arena, "--message-format=json-render-diagnostics");
    const stdout = try runStep(ctx, project, target, kind, stamp, label, argv.items, target.config.lang == .rust);

    const out = switch (target.config.lang) {
        .zig => try std.fs.path.join(arena, &.{ zig_prefix, "bin", target.name }),
        .rust => try rustExecutable(ctx, target, stdout),
        .cmd => target.config.out.?,
    };
    const out_abs = if (std.fs.path.isAbsolute(out)) out else try std.fs.path.join(arena, &.{ project.root, out });
    if (!pathExists(ctx, out_abs)) {
        return fail(ctx, "{s}: build finished but {s} was not found (set .out in {s})", .{ target.name, out, config_file_name });
    }

    if (!ctx.flag_silent) util.log("{s} ({s}) > {s}", .{ target.name, label, out });
    return out_abs;
}

/// run the target's .test args, if any: `zig build <args>`, `cargo <args>`, or `<args>`
fn testTarget(ctx: *Context, project: Project, target: Target, kind: VariantKind, stamp: Stamp) !void {
    const test_args = target.config.@"test";
    if (test_args.len == 0) return;
    var argv: std.ArrayList([]const u8) = .empty;
    switch (target.config.lang) {
        .zig => try argv.appendSlice(ctx.arena, &.{ "zig", "build" }),
        .rust => try argv.append(ctx.arena, "cargo"),
        .cmd => {},
    }
    try argv.appendSlice(ctx.arena, test_args);
    if (target.config.lang == .zig) try appendZigStamp(ctx, &argv, target, kind, stamp);
    _ = try runStep(ctx, project, target, kind, stamp, "test", argv.items, false);
}

/// argv as one line for display, quoting args with spaces
fn joinArgv(arena: Allocator, argv: []const []const u8) ![]const u8 {
    var line: std.ArrayList(u8) = .empty;
    for (argv, 0..) |arg, i| {
        if (i > 0) try line.append(arena, ' ');
        if (arg.len == 0 or std.mem.indexOfAny(u8, arg, " \t'\"") != null) {
            try line.print(arena, "'{s}'", .{arg});
        } else {
            try line.appendSlice(arena, arg);
        }
    }
    return line.items;
}

/// push an error and return error.Failed
fn fail(ctx: *Context, comptime format: []const u8, args: anytype) (Failed || Allocator.Error) {
    try ctx.reporter.pushError(format, args);
    return error.Failed;
}

// ---------------------------------------------------------------- install

fn resolveDirs(ctx: *Context) !void {
    const cwd = try std.process.currentPathAlloc(ctx.io, ctx.arena);
    const bin_dir = ctx.flag_bin_dir orelse
        ctx.environ_map.get("SAFEUTILS_II_BIN_DIR") orelse
        try std.fs.path.join(ctx.arena, &.{ util.dirpath.home(ctx.environ_map), ".local/bin" });
    const store_dir = ctx.flag_store_dir orelse
        ctx.environ_map.get("SAFEUTILS_II_STORE_DIR") orelse
        try std.fs.path.join(ctx.arena, &.{ try util.dirpath.xdgDataHome(ctx.arena, ctx.environ_map), "ii" });
    ctx.bin_dir = try realpathOrSelf(ctx, try std.fs.path.resolve(ctx.arena, &.{ cwd, bin_dir }));
    ctx.store_dir = try realpathOrSelf(ctx, try std.fs.path.resolve(ctx.arena, &.{ cwd, store_dir }));
}

/// the real path of `path` with symlinks resolved, or `path` when it doesn't
/// exist yet. keeps the same dir spelled two ways (/tmp, /private/tmp) equal.
fn realpathOrSelf(ctx: *Context, path: []const u8) ![]const u8 {
    return Io.Dir.realPathFileAbsoluteAlloc(ctx.io, path, ctx.arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return path,
    };
}

fn openStore(ctx: *Context) !Store {
    var error_message: []const u8 = "";
    return Store.load(ctx.arena, ctx.gpa, ctx.io, ctx.store_dir, &error_message) catch |err| switch (err) {
        error.StoreCorrupt => {
            try ctx.reporter.pushError("{s}", .{error_message});
            try ctx.reporter.pushError("{s}/{s} is the only record of what ii installed, so ii will not reset it; fix it by hand", .{ ctx.store_dir, Store.installed_file_name });
            ctx.reporter.EXIT_WITH_REPORT(1);
        },
        else => {
            try ctx.reporter.pushError("could not read {s}/{s}: {t}", .{ ctx.store_dir, Store.installed_file_name, err });
            ctx.reporter.EXIT_WITH_REPORT(1);
        },
    };
}

/// the name in the bin dir for a name given on the command line
fn installName(ctx: *Context, name: []const u8) ![]const u8 {
    return if (ctx.flag_dev) try util.fmt(ctx.arena, "{s}-dev", .{name}) else name;
}

fn installNameFor(ctx: *Context, target: Target, kind: VariantKind) ![]const u8 {
    return if (kind == .dev) try util.fmt(ctx.arena, "{s}-dev", .{target.name}) else target.name;
}

const Clobber = enum { none, trash, backup };

/// what is at a bin path now
const BinState = union(enum) {
    missing,
    /// a build ii installed under this name
    ours,
    /// anything else, only replaced with --trash or --backup
    foreign: Io.File.Kind,
};

fn binState(ctx: *Context, store: *Store, installed: ?Store.Installed, bin_path: []const u8) !BinState {
    const stat = Io.Dir.cwd().statFile(ctx.io, bin_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return fail(ctx, "could not stat {s}: {t}", .{ bin_path, err }),
    };
    if (stat.kind == .file) {
        if (installed) |entry| {
            const sha256 = store.hashFile(bin_path) catch |err|
                return fail(ctx, "could not read {s}: {t}", .{ bin_path, err });
            if (entry.knows(sha256)) return .ours;
        }
    }
    return .{ .foreign = stat.kind };
}

/// refuse a foreign file at `bin_path` unless --trash or --backup is set
fn checkForeign(ctx: *Context, name: []const u8, bin_path: []const u8, state: BinState) !void {
    switch (state) {
        .missing, .ours => {},
        .foreign => |kind| {
            if (kind == .directory) return fail(ctx, "{s}: {s} is a directory, not replacing it", .{ name, bin_path });
            if (ctx.clobber() == .none) {
                return fail(ctx, "{s}: {s} exists and ii did not install it there (use --trash or --backup)", .{ name, bin_path });
            }
        },
    }
}

/// refuse up front what would make the install fail: another repo's install,
/// another bin dir, or a file ii did not install
fn checkInstall(ctx: *Context, project: Project, store: *Store, target: Target, name: []const u8) !void {
    const installed = store.get(name);
    if (installed) |entry| {
        if (entry.current()) |owner| {
            const same_owner = std.mem.eql(u8, owner.repo, project.root) and std.mem.eql(u8, owner.target, target.name);
            if (!same_owner and !ctx.flag_force) {
                return fail(ctx, "{s}: already installed by target {s} in {s} (use --force to replace it)", .{ name, owner.target, owner.repo });
            }
        }
        if (!std.mem.eql(u8, entry.bin_dir, ctx.bin_dir)) {
            return fail(ctx, "{s}: installed in {s}, not {s} (--undo it there until it is gone first)", .{ name, entry.bin_dir, ctx.bin_dir });
        }
    }
    const bin_path = try std.fs.path.join(ctx.arena, &.{ ctx.bin_dir, name });
    const state = try binState(ctx, store, if (installed) |entry| entry.* else null, bin_path);
    try checkForeign(ctx, name, bin_path, state);
}

/// trash or back up a file ii did not install
fn clobberFile(ctx: *Context, name: []const u8, bin_path: []const u8, kind: Io.File.Kind) !void {
    const work_dir = util.WorkDir.cwd(ctx.io, ctx.environ_map);
    switch (ctx.clobber()) {
        .none => return fail(ctx, "{s}: {s} exists and ii did not install it there (use --trash or --backup)", .{ name, bin_path }),
        .trash => {
            const trash_path = work_dir.trash(ctx.arena, bin_path, kind) catch |err|
                return fail(ctx, "{s}: could not trash {s}: {t}", .{ name, bin_path, err });
            try ctx.reporter.pushWarning("trashed {s}: $trash/{s}", .{ bin_path, std.fs.path.basename(trash_path) });
        },
        .backup => {
            const backup_path = try util.fmt(ctx.arena, "{s}.backup~", .{bin_path});
            if (try work_dir.statNoFollow(backup_path)) |backup_stat| {
                const trash_path = work_dir.trash(ctx.arena, backup_path, backup_stat.kind) catch |err|
                    return fail(ctx, "{s}: could not trash {s}: {t}", .{ name, backup_path, err });
                try ctx.reporter.pushWarning("trashed {s}: $trash/{s}", .{ backup_path, std.fs.path.basename(trash_path) });
            }
            work_dir.move(bin_path, backup_path) catch |err|
                return fail(ctx, "{s}: could not move {s} to {s}: {t}", .{ name, bin_path, backup_path, err });
            try ctx.reporter.pushWarning("backup: {s}", .{backup_path});
        },
    }
}

/// build the target and keep a copy in the store. touches nothing outside the store.
fn buildIntoStore(ctx: *Context, project: Project, store: *Store, target: Target, kind: VariantKind, name: []const u8, stamp: Stamp) !Store.Build {
    const arena = ctx.arena;
    const out_abs = try buildTarget(ctx, project, target, kind, stamp);
    const sha256 = store.hashFile(out_abs) catch |err|
        return fail(ctx, "{s}: could not read {s}: {t}", .{ name, out_abs, err });
    const release: Release = if (kind == .release) target.release.? else .{
        .name = target.name,
        .version = if (target.release) |r| r.version else "0.0.0",
        .desc = "dev",
        .date = stamp.date,
    };
    // the id holds the hash, so a build that is already stored is the same file
    const id = switch (kind) {
        .release => try util.fmt(arena, "{s}-{s}", .{ release.version, sha256[0..12] }),
        .dev => try util.fmt(arena, "dev-{s}", .{sha256[0..12]}),
    };
    const build_path = try store.buildPath(name, id);
    if (!pathExists(ctx, build_path)) {
        store.copyAtomic(out_abs, build_path) catch |err|
            return fail(ctx, "{s}: could not copy {s} into the store: {t}", .{ name, out_abs, err });
    }
    return .{
        .id = id,
        .sha256 = sha256,
        .variant = @tagName(kind),
        .target = target.name,
        .repo = project.root,
        .version = release.version,
        .desc = release.desc,
        .date = release.date,
        .commit = stamp.commit,
        .dirty = stamp.dirty,
    };
}

/// copy a stored build to <bin dir>/<name> and record it in installed.zon
fn installBuild(ctx: *Context, store: *Store, name: []const u8, build: Store.Build) !void {
    const arena = ctx.arena;
    const bin_path = try std.fs.path.join(arena, &.{ ctx.bin_dir, name });
    const previous: ?Store.Installed = if (store.get(name)) |entry| entry.* else null;

    const state = try binState(ctx, store, previous, bin_path);
    try checkForeign(ctx, name, bin_path, state);

    // record the install before touching the bin dir: if the record can't be
    // saved nothing has changed, and a recorded build is always one ii knows
    var history: std.ArrayList(Store.Build) = .empty;
    if (previous) |entry| try history.appendSlice(arena, entry.history);
    const same_as_current = history.items.len > 0 and std.mem.eql(u8, history.items[history.items.len - 1].id, build.id);
    if (!same_as_current) try history.append(arena, build);
    const kept = history.items[history.items.len -| Store.keep_builds..];
    try store.put(.{ .name = name, .bin_dir = ctx.bin_dir, .history = kept });
    try saveStore(ctx, store);

    install: {
        switch (state) {
            .foreign => |kind| clobberFile(ctx, name, bin_path, kind) catch |err| switch (err) {
                error.Failed => break :install,
                else => return err,
            },
            .missing, .ours => {},
        }
        store.copyAtomic(try store.buildPath(name, build.id), bin_path) catch |err| {
            try ctx.reporter.pushError("{s}: could not install {s}: {t}", .{ name, bin_path, err });
            break :install;
        };
        try pruneBuilds(ctx, store, name);
        if (!ctx.flag_silent) util.log("{s} ({s}): installed {s} > {s}", .{ build.target, build.variant, bin_path, build.id });
        return;
    }

    // the bin dir did not change, so put the record back
    if (previous) |entry| try store.put(entry) else store.remove(name);
    saveStore(ctx, store) catch {};
    return error.Failed;
}

/// install the release recorded in ii.re.zon, built from its tag in a
/// temporary git worktree, never from what is checked out. a build of that
/// release already in the store is reinstalled without building.
fn installRelease(ctx: *Context, project: Project, store: *Store, target: Target) !void {
    const arena = ctx.arena;
    const name = target.name;
    const release = target.release.?;
    const tag = try util.fmt(arena, "{s}-v{s}", .{ name, release.version });
    const tag_ref = try util.fmt(arena, "refs/tags/{s}^{{commit}}", .{tag});
    const commit = try runCapture(ctx, &.{ "git", "-C", project.root, "rev-parse", "-q", "--verify", tag_ref }) orelse
        return fail(ctx, "{s}: no tag {s} for release {s} in {s}", .{ name, tag, release.version, release_file_name });

    if (store.get(name)) |installed| {
        for (installed.history) |build| {
            const same = std.mem.eql(u8, build.variant, "release") and
                std.mem.eql(u8, build.version, release.version) and
                std.mem.eql(u8, build.commit, commit) and
                std.mem.eql(u8, build.repo, project.root);
            if (same and pathExists(ctx, try store.buildPath(name, build.id))) {
                if (!ctx.flag_silent) util.log("{s} (release): {s} is already in the store", .{ name, build.id });
                return installBuild(ctx, store, name, build);
            }
        }
    }

    // ii.zon may sit below the repo root, find the same dir in the worktree
    const top = try runCapture(ctx, &.{ "git", "-C", project.root, "rev-parse", "--show-toplevel" }) orelse
        return fail(ctx, "{s}: could not find the git repo root of {s}", .{ name, project.root });
    if (!std.mem.startsWith(u8, project.root, top)) {
        return fail(ctx, "{s}: {s} is not inside its git repo root {s}", .{ name, project.root, top });
    }
    const sub_dir = std.mem.trimStart(u8, project.root[top.len..], "/");

    const worktree = try std.fs.path.join(arena, &.{ ctx.store_dir, "worktrees", tag });
    removeWorktree(ctx, project.root, worktree);
    try gitRun(ctx, project.root, &.{ "worktree", "add", "--detach", "-q", worktree, commit });
    defer removeWorktree(ctx, project.root, worktree);

    var at_tag = project;
    at_tag.root = try std.fs.path.join(arena, &.{ worktree, sub_dir });
    at_tag.cargo_target_dir = try std.fs.path.join(arena, &.{ project.root, "target" });

    // build the way the tag says to, if its ii.zon can be read
    var tagged = target;
    if (try tagConfig(ctx, at_tag.root, name)) |config| {
        tagged.config = config;
    } else if (!ctx.flag_silent) {
        util.log("{s}: the {s} at {s} can't be read, building with the current one", .{ name, config_file_name, tag });
    }

    const stamp: Stamp = .{ .commit = commit, .dirty = false, .date = release.date };
    var build = try buildIntoStore(ctx, at_tag, store, tagged, .release, name, stamp);
    build.repo = project.root;
    try installBuild(ctx, store, name, build);
}

/// the target's config in the ii.zon in `root`, or null when that file is
/// missing, broken, another .spec, or has no such target
fn tagConfig(ctx: *Context, root: []const u8, name: []const u8) !?TargetConfig {
    const path = try std.fs.path.join(ctx.arena, &.{ root, config_file_name });
    const source = Io.Dir.cwd().readFileAllocOptions(ctx.io, path, ctx.arena, .limited(MAX_CONFIG_BYTES), .of(u8), 0) catch return null;
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const file = std.zon.parse.fromSlice(ConfigFile, .{
        .gpa = ctx.gpa,
        .arena = ctx.arena,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => return null,
    };
    if (file.spec != spec_version) return null;
    for (file.targets) |config| {
        if (std.mem.eql(u8, config.name, name)) return config;
    }
    return null;
}

/// remove a temporary worktree, ignoring errors
fn removeWorktree(ctx: *Context, root: []const u8, worktree: []const u8) void {
    _ = runCapture(ctx, &.{ "git", "-C", root, "worktree", "remove", "--force", worktree }) catch {};
    Io.Dir.cwd().deleteTree(ctx.io, worktree) catch {};
    _ = runCapture(ctx, &.{ "git", "-C", root, "worktree", "prune" }) catch {};
}

fn installDev(ctx: *Context, project: Project, store: *Store, target: Target, stamp: Stamp) !void {
    const name = try installNameFor(ctx, target, .dev);
    const build = try buildIntoStore(ctx, project, store, target, .dev, name, stamp);
    try installBuild(ctx, store, name, build);
}

/// delete stored builds no longer in the history. a failure is only a warning
fn pruneBuilds(ctx: *Context, store: *Store, name: []const u8) !void {
    store.pruneBuilds(name) catch |err| {
        try ctx.reporter.pushWarning("{s}: could not delete old builds from the store: {t}", .{ name, err });
    };
}

fn saveStore(ctx: *Context, store: *Store) !void {
    store.save() catch |err| return fail(ctx, "could not write {s}: {t}", .{ try store.installedPath(), err });
}

fn undoOrHistory(ctx: *Context, store: *Store, name: []const u8) !void {
    if (ctx.flag_undo) return undoInstall(ctx, store, name);
    return showHistory(ctx, store, name);
}

fn undoInstall(ctx: *Context, store: *Store, name: []const u8) !void {
    const installed = store.get(name) orelse {
        util.log("{s}: nothing to undo", .{name});
        return;
    };
    const bin_path = try std.fs.path.join(ctx.arena, &.{ installed.bin_dir, name });
    const history = installed.history;
    if (history.len == 0) {
        store.remove(name);
        try saveStore(ctx, store);
        util.log("{s}: nothing to undo", .{name});
        return;
    }

    const state = try binState(ctx, store, installed.*, bin_path);
    try checkForeign(ctx, name, bin_path, state);

    const current = history[history.len - 1];
    const remaining = history[0 .. history.len - 1];

    if (remaining.len == 0) {
        switch (state) {
            .foreign => |kind| try clobberFile(ctx, name, bin_path, kind),
            .ours => Io.Dir.cwd().deleteFile(ctx.io, bin_path) catch |err|
                return fail(ctx, "{s}: could not remove {s}: {t}", .{ name, bin_path, err }),
            .missing => {},
        }
        store.remove(name);
        try saveStore(ctx, store);
        try pruneBuilds(ctx, store, name);
        if (!ctx.flag_silent) util.log("{s}: removed {s} ({s} was the oldest install)", .{ name, bin_path, current.id });
        return;
    }

    const previous = remaining[remaining.len - 1];
    const previous_path = try store.buildPath(name, previous.id);
    if (!pathExists(ctx, previous_path)) {
        return fail(ctx, "{s}: {s} is missing from the store, not touching {s}", .{ name, previous_path, bin_path });
    }
    switch (state) {
        .foreign => |kind| try clobberFile(ctx, name, bin_path, kind),
        .missing, .ours => {},
    }
    store.copyAtomic(previous_path, bin_path) catch |err|
        return fail(ctx, "{s}: could not install {s}: {t}", .{ name, bin_path, err });
    installed.history = remaining;
    try saveStore(ctx, store);
    try pruneBuilds(ctx, store, name);
    if (!ctx.flag_silent) util.log("{s}: {s} > {s}", .{ name, current.id, previous.id });
}

fn showHistory(ctx: *Context, store: *Store, name: []const u8) !void {
    const installed = store.get(name) orelse return fail(ctx, "{s}: not installed by ii", .{name});
    util.log("{s} > {s}/{s}", .{ name, installed.bin_dir, name });

    var id_width: usize = 0;
    for (installed.history) |build| id_width = @max(id_width, build.id.len);

    var i = installed.history.len;
    while (i > 0) {
        i -= 1;
        const build = installed.history[i];
        const marker = if (i == installed.history.len - 1) "*" else " ";
        util.log("  {s} {s}{s}  ({s}) '{s}'  {s} in {s}", .{ marker, build.id, padding(id_width, build.id.len), build.date, build.desc, build.target, build.repo });
    }
}

fn listInstalled(store: *Store) void {
    if (store.entries.items.len == 0) {
        util.log("nothing installed by ii (store: {s})", .{store.dir});
        return;
    }

    std.mem.sort(Store.Installed, store.entries.items, {}, struct {
        fn lessThan(_: void, a: Store.Installed, b: Store.Installed) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);

    var name_width: usize = 0;
    var id_width: usize = 0;
    for (store.entries.items) |entry| {
        name_width = @max(name_width, entry.name.len);
        if (entry.current()) |build| id_width = @max(id_width, build.id.len);
    }

    util.log("installed by ii (store: {s})", .{store.dir});
    for (store.entries.items) |entry| {
        const current_id = if (entry.current()) |build| build.id else "-";
        const repo = if (entry.current()) |build| build.repo else "";
        util.log("  {s}{s}  {s}{s}  {s}", .{
            entry.name,
            padding(name_width, entry.name.len),
            current_id,
            padding(id_width, current_id.len),
            repo,
        });
    }
}

// ---------------------------------------------------------------- release

const ReleasePlan = struct {
    /// with `.release` set to the new release
    target: Target,
    tag: []const u8,
};

/// how far a release commit got, so a rollback undoes exactly that
const CommitState = enum { written, staged, committed, tagged };

/// The bytes of the files a release commit writes, as they were before it, so a
/// rollback can put them back. null means the file did not exist.
const ReleaseFiles = struct {
    release: ?[]const u8,
    changelog: ?[]const u8,
};

fn releaseTargets(ctx: *Context, project: Project, targets: []const *const Target, stamp: Stamp) !void {
    if (std.mem.eql(u8, stamp.commit, "unknown")) {
        try ctx.reporter.pushError("--release needs a git repo with a commit", .{});
    } else if (stamp.dirty) {
        try ctx.reporter.pushError("--release needs a clean working tree, commit or stash your changes", .{});
    } else {
        // Releases commit both files, so an ignored one would silently be left out.
        for ([_][]const u8{ release_file_name, changelog_file_name }) |file_name| {
            if (try runCapture(ctx, &.{ "git", "-C", project.root, "check-ignore", "-q", file_name }) != null) {
                try ctx.reporter.pushError("{s} is ignored by git, but releases commit it", .{file_name});
            }
        }
    }
    for (targets, 0..) |target, i| {
        for (targets[0..i]) |earlier| {
            if (earlier == target) try ctx.reporter.pushError("{s} is listed twice", .{target.name});
        }
    }
    if (ctx.reporter.isError()) ctx.reporter.EXIT_WITH_REPORT(1);
    if (try runCapture(ctx, &.{ "git", "-C", project.root, "symbolic-ref", "-q", "HEAD" }) == null) {
        try ctx.reporter.pushWarning("HEAD is detached, the release commit will not be on any branch", .{});
    }

    // check installs can go ahead before anything is committed
    var store = try openStore(ctx);
    for (targets) |target| {
        checkInstall(ctx, project, &store, target.*, target.name) catch |err| switch (err) {
            error.Failed => {},
            else => return err,
        };
    }
    if (ctx.reporter.isError()) ctx.reporter.EXIT_WITH_REPORT(1);

    // Plan every release before building, so a bad version stops the run before anything is committed.
    var plans: std.ArrayList(ReleasePlan) = .empty;
    for (targets) |target| {
        const release = planRelease(ctx, target.*, stamp.date) catch |err| switch (err) {
            error.Failed => ctx.reporter.EXIT_WITH_REPORT(1),
            else => return err,
        };
        var released = target.*;
        released.release = release;
        try plans.append(ctx.arena, .{
            .target = released,
            .tag = try util.fmt(ctx.arena, "{s}-v{s}", .{ target.name, release.version }),
        });
    }
    for (plans.items) |plan| {
        const tag_ref = try util.fmt(ctx.arena, "refs/tags/{s}", .{plan.tag});
        if (try runCapture(ctx, &.{ "git", "-C", project.root, "rev-parse", "-q", "--verify", tag_ref }) != null) {
            try ctx.reporter.pushError("{s}: tag {s} already exists", .{ plan.target.name, plan.tag });
        }
    }
    if (ctx.reporter.isError()) ctx.reporter.EXIT_WITH_REPORT(1);

    var releases: std.ArrayList(Release) = .empty;
    try releases.appendSlice(ctx.arena, project.releases);

    for (plans.items, 0..) |plan, i| {
        releaseOne(ctx, project, &store, plan, &releases, stamp.date) catch |err| switch (err) {
            error.Failed => try exitSkipped(ctx, ctx.positionals[i + 1 ..]),
            else => return err,
        };
    }
    if (!ctx.flag_silent) util.log("push the release with: git push --follow-tags", .{});
}

fn releaseOne(ctx: *Context, project: Project, store: *Store, plan: ReleasePlan, releases: *std.ArrayList(Release), date: []const u8) !void {
    const arena = ctx.arena;
    const target = plan.target;
    const release = target.release.?;

    // 1. check the build and tests before committing anything
    if (!ctx.flag_no_check) {
        const check_stamp: Stamp = .{ .commit = "pending", .dirty = false, .date = date };
        _ = try buildTarget(ctx, project, target, .release, check_stamp);
        try testTarget(ctx, project, target, .release, check_stamp);
        const status = try runCapture(ctx, &.{ "git", "-C", project.root, "status", "--porcelain" }) orelse
            return fail(ctx, "{s}: could not run git status after the check build, nothing was committed", .{target.name});
        if (status.len != 0) {
            return fail(ctx, "{s}: the build changed files tracked by git, nothing was committed:\n{s}", .{ target.name, status });
        }
    }

    // 2. record the release in ii.re.zon and CHANGELOG.md, commit, and tag
    const original: ReleaseFiles = .{
        .release = try readFileZ(ctx, project.release_path),
        .changelog = try readFileZ(ctx, project.changelog_path),
    };
    try setRelease(arena, releases, release);
    var content: Io.Writer.Allocating = .init(arena);
    try std.zon.stringify.serialize(ReleaseFile{ .spec = spec_version, .releases = releases.items }, .{}, &content.writer);
    try content.writer.writeByte('\n');
    // validateFlags refuses --release without a non-empty --changelog.
    const body = try normalizeChangelog(arena, ctx.flag_changelog.?);
    std.debug.assert(body.len > 0);
    const entry = try renderChangelogEntry(arena, release, body);
    const changelog = try insertChangelogEntry(arena, original.changelog, entry);
    const writes = [_]struct { path: []const u8, data: []const u8 }{
        .{ .path = project.release_path, .data = content.written() },
        .{ .path = project.changelog_path, .data = changelog },
    };
    for (writes) |write| {
        Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = write.path, .data = write.data }) catch |err| {
            try ctx.reporter.pushError("{s}: could not write {s}: {t}", .{ target.name, write.path, err });
            return rollbackRelease(ctx, project, plan, original, .written);
        };
    }

    const message = try util.fmt(arena, "{s} {s}: {s}\n\n{s}", .{ target.name, release.version, release.desc, body });
    gitRun(ctx, project.root, &.{ "add", "--", release_file_name, changelog_file_name }) catch |err| switch (err) {
        error.Failed => return rollbackRelease(ctx, project, plan, original, .written),
        else => return err,
    };
    // --cleanup=whitespace keeps "#" lines in the changelog body: git tag strips them by default.
    gitRun(ctx, project.root, &.{ "commit", "-q", "--cleanup=whitespace", "-m", message }) catch |err| switch (err) {
        error.Failed => return rollbackRelease(ctx, project, plan, original, .staged),
        else => return err,
    };
    gitRun(ctx, project.root, &.{ "tag", "-a", "--cleanup=whitespace", plan.tag, "-m", message }) catch |err| switch (err) {
        error.Failed => return rollbackRelease(ctx, project, plan, original, .committed),
        else => return err,
    };
    const commit = try runCapture(ctx, &.{ "git", "-C", project.root, "rev-parse", "HEAD" }) orelse {
        try ctx.reporter.pushError("{s}: could not read the release commit", .{target.name});
        return rollbackRelease(ctx, project, plan, original, .tagged);
    };

    // 3. the real build, stamped with the release commit
    const stamp: Stamp = .{ .commit = commit, .dirty = false, .date = date };
    const build = buildIntoStore(ctx, project, store, target, .release, target.name, stamp) catch |err| switch (err) {
        error.Failed => return rollbackRelease(ctx, project, plan, original, .tagged),
        else => return err,
    };
    if (!ctx.flag_silent) util.log("{s}: released {s} ({s}), tagged {s}", .{ target.name, release.version, stamp.commitShort(), plan.tag });

    // 4. install. the release stands even if this fails
    installBuild(ctx, store, target.name, build) catch |err| switch (err) {
        error.Failed => return fail(ctx, "{s}: {s} is released but not installed, fix the error above and run `ii {s} --install`", .{ target.name, release.version, target.name }),
        else => return err,
    };
}

/// undo a release commit as far as it got, always returns error.Failed
fn rollbackRelease(ctx: *Context, project: Project, plan: ReleasePlan, original: ReleaseFiles, state: CommitState) !void {
    const name = plan.target.name;
    var ok = true;
    if (@backingInt(state) >= @backingInt(CommitState.tagged)) {
        gitRun(ctx, project.root, &.{ "tag", "-d", plan.tag }) catch |err| switch (err) {
            error.Failed => ok = false,
            else => return err,
        };
    }
    if (@backingInt(state) >= @backingInt(CommitState.committed)) {
        gitRun(ctx, project.root, &.{ "reset", "-q", "--soft", "HEAD~1" }) catch |err| switch (err) {
            error.Failed => ok = false,
            else => return err,
        };
    }
    if (@backingInt(state) >= @backingInt(CommitState.staged)) {
        // the release started from a clean tree, so anything staged now is
        // ours or a git hook's: unstage all of it
        gitRun(ctx, project.root, &.{ "reset", "-q" }) catch |err| switch (err) {
            error.Failed => ok = false,
            else => return err,
        };
    }
    const restores = [_]struct { path: []const u8, bytes: ?[]const u8 }{
        .{ .path = project.release_path, .bytes = original.release },
        .{ .path = project.changelog_path, .bytes = original.changelog },
    };
    for (restores) |restore| {
        const restored = if (restore.bytes) |bytes|
            Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = restore.path, .data = bytes })
        else
            Io.Dir.cwd().deleteFile(ctx.io, restore.path);
        restored catch |err| switch (err) {
            error.FileNotFound => {},
            else => {
                try ctx.reporter.pushError("{s}: could not restore {s}: {t}", .{ name, restore.path, err });
                ok = false;
            },
        };
    }

    // a git hook may have changed other files, so only claim a clean rollback
    // when the tree is as clean as it was
    const status = if (ok) try runCapture(ctx, &.{ "git", "-C", project.root, "status", "--porcelain" }) else null;
    if (ok and status != null and status.?.len == 0) {
        try ctx.reporter.pushWarning("{s}: rolled back, {s}, {s}, and git are as they were before the release", .{ name, release_file_name, changelog_file_name });
    } else if (ok) {
        try ctx.reporter.pushWarning("{s}: rolled back the commit and tag, but files changed during the release (a git hook?), check them:\n{s}", .{ name, status orelse "(git status failed)" });
    } else {
        try ctx.reporter.pushError("{s}: the rollback did not finish, check `git log`, `git tag`, {s}, and {s}", .{ name, release_file_name, changelog_file_name });
    }
    return error.Failed;
}

// ---------------------------------------------------------------- changelog

const CHANGELOG_TITLE = "# Changelog\n\n";

/// The --changelog text as it goes into CHANGELOG.md and the commit body: "\r\n"
/// becomes "\n", each line loses its trailing whitespace, and leading and trailing
/// blank lines are dropped, so the entry layout does not depend on shell quoting.
fn normalizeChangelog(allocator: Allocator, text: []const u8) ![]const u8 {
    var lines: std.ArrayList(u8) = .empty;
    var iter = std.mem.splitScalar(u8, text, '\n');
    while (iter.next()) |line| {
        const trimmed = std.mem.trimEnd(u8, line, " \t\r");
        // Skip leading blank lines.
        if (lines.items.len == 0 and trimmed.len == 0) continue;
        try lines.appendSlice(allocator, trimmed);
        try lines.append(allocator, '\n');
    }
    return std.mem.trimEnd(u8, lines.items, "\n");
}

/// The first line of `body` that is not a "- " bullet or a bullet continued on a
/// line indented by two spaces, or null. The changelog is kept to a concise list,
/// so headings, paragraphs, and blank lines are refused.
fn findNonBulletLine(body: []const u8) ?[]const u8 {
    var iter = std.mem.splitScalar(u8, body, '\n');
    var is_first = true;
    while (iter.next()) |line| {
        const is_bullet = std.mem.startsWith(u8, line, "- ") and util.trim(line[2..]).len > 0;
        // A continuation only makes sense after a bullet.
        const is_continuation = !is_first and std.mem.startsWith(u8, line, "  ") and util.trim(line).len > 0;
        if (!is_bullet and !is_continuation) return line;
        is_first = false;
    }
    return null;
}

fn renderChangelogEntry(allocator: Allocator, release: Release, body: []const u8) ![]const u8 {
    std.debug.assert(body.len > 0);
    std.debug.assert(body[body.len - 1] != '\n');
    return std.fmt.allocPrint(allocator, "## {s} {s} -- {s}\n\n> {s}\n\n{s}\n", .{ release.name, release.version, release.date, release.desc, body });
}

/// CHANGELOG.md with `entry` added: above the first line starting with "## " (the
/// newest entry), or at the end when there is none. Everything else is kept byte
/// for byte, because the file may be edited by hand. A missing file (null) gets
/// a title.
fn insertChangelogEntry(allocator: Allocator, original: ?[]const u8, entry: []const u8) ![]const u8 {
    std.debug.assert(std.mem.startsWith(u8, entry, "## "));
    std.debug.assert(std.mem.endsWith(u8, entry, "\n"));
    const text = original orelse return std.mem.concat(allocator, u8, &.{ CHANGELOG_TITLE, entry });

    var line_start: usize = 0;
    while (line_start < text.len) {
        if (std.mem.startsWith(u8, text[line_start..], "## ")) {
            return std.mem.concat(allocator, u8, &.{ text[0..line_start], entry, "\n", text[line_start..] });
        }
        const newline = std.mem.indexOfScalarPos(u8, text, line_start, '\n') orelse break;
        line_start = newline + 1;
    }

    // No entry yet: append, separated from what is there by one blank line.
    const separator: []const u8 = if (text.len == 0 or std.mem.endsWith(u8, text, "\n\n"))
        ""
    else if (std.mem.endsWith(u8, text, "\n"))
        "\n"
    else
        "\n\n";
    return std.mem.concat(allocator, u8, &.{ text, separator, entry });
}

fn setRelease(arena: Allocator, releases: *std.ArrayList(Release), release: Release) !void {
    for (releases.items) |*entry| {
        if (std.mem.eql(u8, entry.name, release.name)) {
            entry.* = release;
            return;
        }
    }
    try releases.append(arena, release);
}

/// run git in `root`, on failure push its output as an error and return error.Failed
fn gitRun(ctx: *Context, root: []const u8, args: []const []const u8) !void {
    var argv: std.ArrayList([]const u8) = .empty;
    try argv.appendSlice(ctx.arena, &.{ "git", "-C", root });
    try argv.appendSlice(ctx.arena, args);
    const result = std.process.run(ctx.arena, ctx.io, .{
        .argv = argv.items,
        .stdout_limit = .limited(MAX_CAPTURE_BYTES),
        .stderr_limit = .limited(MAX_CAPTURE_BYTES),
    }) catch |err| return fail(ctx, "could not run git {s}: {t}", .{ args[0], err });
    switch (result.term) {
        .exited => |code| if (code == 0) return,
        else => {},
    }
    const output = util.trim(if (util.trim(result.stderr).len > 0) result.stderr else result.stdout);
    return fail(ctx, "git {s} failed: {s}", .{ try joinArgv(ctx.arena, args), output });
}

/// The version and desc of the next release of `target`, from the flags only: ii never prompts.
fn planRelease(ctx: *Context, target: Target, date: []const u8) !Release {
    const name = target.name;
    const previous = target.release;
    const previous_version = if (previous) |p| parseVersion(p.version) else null;
    if (previous) |p| {
        util.log("{s}: last release {s} ({s}) '{s}'", .{ name, p.version, p.date, p.desc });
    } else {
        util.log("{s}: no release yet", .{name});
    }

    const version = if (ctx.flag_set_version) |text| blk: {
        const parsed = parseVersion(text).?; // checked by validateFlags
        if (previous_version) |p| {
            if (!versionLess(p, parsed)) {
                return fail(ctx, "{s}: --set-version {s} must be greater than the last release {s}", .{ name, text, previous.?.version });
            }
        }
        util.log("{s} version: {s}", .{ name, text });
        break :blk text;
    } else blk: {
        // With no version flag, a release is a patch release.
        const part = ctx.bump() orelse .patch;
        if (previous != null and previous_version == null) {
            return fail(ctx, "{s}: can't bump the last release '{s}', it isn't MAJOR.MINOR.PATCH", .{ name, previous.?.version });
        }
        // The first release is always 0.1.0.
        const bumped = if (previous_version) |v| bumpVersion(v, part) else [3]u64{ 0, 1, 0 };
        const text = try util.fmt(ctx.arena, "{d}.{d}.{d}", .{ bumped[0], bumped[1], bumped[2] });
        util.log("{s} version: {s}", .{ name, text });
        break :blk text;
    };

    // validateFlags refuses --release without --desc.
    const desc = util.trim(ctx.flag_desc.?);
    std.debug.assert(desc.len > 0);
    util.log("{s} desc: {s}", .{ name, desc });

    return .{ .name = name, .version = version, .desc = desc, .date = date };
}

const VersionPart = enum { major, minor, patch };

fn bumpVersion(v: [3]u64, part: VersionPart) [3]u64 {
    return switch (part) {
        .major => .{ v[0] + 1, 0, 0 },
        .minor => .{ v[0], v[1] + 1, 0 },
        .patch => .{ v[0], v[1], v[2] + 1 },
    };
}

/// MAJOR.MINOR.PATCH, digits only, no leading zeros
fn parseVersion(text: []const u8) ?[3]u64 {
    var parts: [3]u64 = undefined;
    var iter = std.mem.splitScalar(u8, text, '.');
    for (&parts) |*part| {
        const digits = iter.next() orelse return null;
        if (digits.len == 0) return null;
        if (digits.len > 1 and digits[0] == '0') return null;
        for (digits) |char| if (!std.ascii.isDigit(char)) return null;
        // u32 parts, so bumping one never overflows the u64
        part.* = std.fmt.parseInt(u32, digits, 10) catch return null;
    }
    if (iter.next() != null) return null;
    return parts;
}

fn versionLess(a: [3]u64, b: [3]u64) bool {
    for (a, b) |part_a, part_b| {
        if (part_a != part_b) return part_a < part_b;
    }
    return false;
}

const Context = struct {
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    environ_map: *std.process.Environ.Map,
    reporter: Reporter,

    /// absolute, set by resolveDirs
    bin_dir: []const u8 = "",
    store_dir: []const u8 = "",

    args: ArgIterator = undefined,
    positionals: [][:0]const u8 = undefined,
    flag_help: bool = false,
    flag_version: bool = false,
    flag_silent: bool = false,
    flag_release: bool = false,
    flag_install: bool = false,
    flag_dev: bool = false,
    flag_undo: bool = false,
    flag_history: bool = false,
    flag_list: bool = false,
    flag_force: bool = false,
    flag_trash: bool = false,
    flag_backup: bool = false,
    flag_major: bool = false,
    flag_minor: bool = false,
    flag_patch: bool = false,
    flag_desc: ?[:0]const u8 = null,
    flag_changelog: ?[:0]const u8 = null,
    flag_set_version: ?[:0]const u8 = null,
    flag_no_check: bool = false,
    flag_bin_dir: ?[:0]const u8 = null,
    flag_store_dir: ?[:0]const u8 = null,
    flag_parser: FlagParser = .{
        .parseFn = Context.implParseFn,
        .setProgramPathFn = FlagParser.noopSetProgramPath,
        .setArgIteratorFn = FlagParser.autoSetArgIterator(Context, "flag_parser", "args"),
        .setPositionalListFn = FlagParser.autoSetPositionalList(Context, "flag_parser", "positionals"),
    },

    const Flags = enum {
        @"--help",
        h,
        @"--version",
        v,
        @"--silent",
        s,
        @"--release",
        r,
        @"--install",
        i,
        @"--dev",
        d,
        @"--undo",
        u,
        @"--history",
        @"--list",
        l,
        @"--force",
        @"--trash",
        t,
        @"--backup",
        b,
        @"--major",
        @"--minor",
        @"--patch",
        @"--desc",
        @"--changelog",
        @"--set-version",
        @"--no-check",
        @"--bin-dir",
        @"--store-dir",
    };

    fn clobber(self: Context) Clobber {
        if (self.flag_trash) return .trash;
        if (self.flag_backup) return .backup;
        return .none;
    }

    /// the version part to bump from --major, --minor, or --patch
    fn bump(self: Context) ?VersionPart {
        if (self.flag_major) return .major;
        if (self.flag_minor) return .minor;
        if (self.flag_patch) return .patch;
        return null;
    }

    fn init(arena: Allocator, process: std.process.Init) !Context {
        var result: Context = .{
            .arena = arena,
            .gpa = process.gpa,
            .io = process.io,
            .environ_map = process.environ_map,
            .reporter = Reporter.init(arena),
        };
        try result.flag_parser.parseProcessArgs(arena, process.minimal.args);
        return result;
    }

    fn implParseFn(flag_parser: *FlagParser, arg: [:0]const u8, iter: *ArgIterator) FlagParser.Error!FlagParser.ArgType {
        const self: *Context = @fieldParentPtr("flag_parser", flag_parser);
        var flag_iter = FlagIterator(Flags).init(arg);

        while (flag_iter.next()) |flag_result| {
            switch (flag_result) {
                .Flag => |flag| switch (flag) {
                    .h, .@"--help" => self.flag_help = true,
                    .v, .@"--version" => self.flag_version = true,
                    .s, .@"--silent" => self.flag_silent = true,
                    .r, .@"--release" => self.flag_release = true,
                    .i, .@"--install" => self.flag_install = true,
                    .d, .@"--dev" => self.flag_dev = true,
                    .u, .@"--undo" => self.flag_undo = true,
                    .@"--history" => self.flag_history = true,
                    .l, .@"--list" => self.flag_list = true,
                    .@"--force" => self.flag_force = true,
                    .t, .@"--trash" => self.flag_trash = true,
                    .b, .@"--backup" => self.flag_backup = true,
                    .@"--major" => self.flag_major = true,
                    .@"--minor" => self.flag_minor = true,
                    .@"--patch" => self.flag_patch = true,
                    .@"--set-version" => {
                        self.flag_set_version = iter.next();
                        if (self.flag_set_version == null) try self.reporter.pushError("--set-version value missing", .{});
                    },
                    .@"--no-check" => self.flag_no_check = true,
                    .@"--desc" => {
                        self.flag_desc = iter.next();
                        if (self.flag_desc == null) try self.reporter.pushError("--desc value missing", .{});
                    },
                    .@"--changelog" => {
                        self.flag_changelog = iter.next();
                        if (self.flag_changelog == null) try self.reporter.pushError("--changelog value missing", .{});
                    },
                    .@"--bin-dir" => {
                        self.flag_bin_dir = iter.next();
                        if (self.flag_bin_dir == null) try self.reporter.pushError("--bin-dir value missing", .{});
                    },
                    .@"--store-dir" => {
                        self.flag_store_dir = iter.next();
                        if (self.flag_store_dir == null) try self.reporter.pushError("--store-dir value missing", .{});
                    },
                },
                .UnknownLong => |unknown| {
                    try self.reporter.pushError("unknown long flag: {s}", .{unknown});
                },
                .UnknownShort => |unknown| {
                    try self.reporter.pushError("unknown short flag: -{c}", .{unknown});
                },
            }
        }

        if (flag_iter.isFlag()) return .NotPositional;
        return .Positional;
    }
};

const t = std.testing;

const test_release: Release = .{ .name = "tool", .version = "1.2.4", .desc = "fixes", .date = "26.12.04 10:12" };
const test_entry = "## tool 1.2.4 -- 26.12.04 10:12\n\n> fixes\n\n- body\n";

test "TEST: renderChangelogEntry puts heading, quoted desc, and body apart by blank lines" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const entry = try renderChangelogEntry(arena_state.allocator(), test_release, "- body");
    try t.expectEqualStrings(test_entry, entry);
}

test "TEST: insertChangelogEntry creates the title when the file is missing" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const result = try insertChangelogEntry(arena_state.allocator(), null, test_entry);
    try t.expectEqualStrings("# Changelog\n\n" ++ test_entry, result);
}

test "TEST: insertChangelogEntry puts the entry above the newest one and keeps the rest byte for byte" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const original = "# Changelog\n\nhand written intro\n\n## tool 1.2.3 -- x\n\nold\n\n## tool 1.2.2 -- y\n\nolder  \n";
    const result = try insertChangelogEntry(arena_state.allocator(), original, test_entry);
    try t.expectEqualStrings("# Changelog\n\nhand written intro\n\n" ++ test_entry ++ "\n## tool 1.2.3 -- x\n\nold\n\n## tool 1.2.2 -- y\n\nolder  \n", result);
}

test "TEST: insertChangelogEntry appends after one blank line when there is no entry" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // Each case ends differently: blank line, one newline, no newline, empty.
    const cases = [_]struct { original: []const u8, expected: []const u8 }{
        .{ .original = "# Changelog\n\n", .expected = "# Changelog\n\n" ++ test_entry },
        .{ .original = "# Changelog\n", .expected = "# Changelog\n\n" ++ test_entry },
        .{ .original = "# Changelog", .expected = "# Changelog\n\n" ++ test_entry },
        .{ .original = "", .expected = test_entry },
    };
    for (cases) |case| {
        try t.expectEqualStrings(case.expected, try insertChangelogEntry(arena, case.original, test_entry));
    }
}

test "TEST: insertChangelogEntry ignores ## that is not at the start of a line" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const original = "# Changelog\n\nsee the ## section\n";
    const result = try insertChangelogEntry(arena_state.allocator(), original, test_entry);
    try t.expectEqualStrings(original ++ "\n" ++ test_entry, result);
}

test "TEST: normalizeChangelog turns CRLF into LF and trims trailing spaces and outer blank lines" {
    var arena_state: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena_state.deinit();
    const result = try normalizeChangelog(arena_state.allocator(), "\r\n  \n- one  \r\n\n- two\t\n\n\n");
    try t.expectEqualStrings("- one\n\n- two", result);
    try t.expectEqualStrings("", try normalizeChangelog(arena_state.allocator(), " \n\t\r\n"));
}

test "TEST: findNonBulletLine accepts bullets and indented continuations only" {
    try t.expectEqual(@as(?[]const u8, null), findNonBulletLine("- one\n- two\n  more of two\n- three"));
    try t.expectEqualStrings("plain text", findNonBulletLine("- one\nplain text").?);
    try t.expectEqualStrings("### heading", findNonBulletLine("### heading\n- one").?);
    try t.expectEqualStrings("", findNonBulletLine("- one\n\n- two").?);
    try t.expectEqualStrings("  not after a bullet", findNonBulletLine("  not after a bullet").?);
    try t.expectEqualStrings("-", findNonBulletLine("- one\n-").?);
    try t.expectEqualStrings("-no space", findNonBulletLine("-no space").?);
}
