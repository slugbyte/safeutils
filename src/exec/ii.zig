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
pub const release_file_name = "ii-release.zon";

pub const help_msg =
    \\Usage: ii (target..) (--flags)
    \\  Build and install the Zig and Rust CLIs listed in ii.zon.
    \\  ii.zon is found in the current dir or the closest parent dir,
    \\  stopping at the git repo root.
    \\
    \\  ii                        List targets and their current release.
    \\  ii target..               Dev build each target, in order. Does not install.
    \\
    \\  Release:
    \\    ii target.. --release   Ask for each target's new version and desc, then for
    \\                            each target: build with II_COMMIT=pending and run
    \\                            .test_args, commit ii-release.zon as
    \\                            "<target> <version>: <desc>", tag <target>-v<version>,
    \\                            build again with the real commit, and install.
    \\                            If that build fails, the commit and tag are removed.
    \\                            Needs a clean working tree. Never pushes.
    \\
    \\  Install:
    \\    ii target.. --install   Build the release recorded in ii-release.zon at HEAD
    \\                            and install it. Needs a clean working tree.
    \\    ii target.. -i --dev    Dev build and install as <bin>-dev, next to <bin>.
    \\
    \\    Each build is kept in the store and <bin dir>/<bin> is a symlink to it.
    \\    A file already at <bin dir>/<bin> that ii did not install is moved into
    \\    the store, and --undo puts it back.
    \\
    \\  Undo and History: (target can also be an installed bin name, from any dir)
    \\    ii target.. --undo      Point <bin> back at the previous installed version.
    \\    ii target.. --history   List the installed versions, newest first.
    \\    ii --list               List everything ii has installed.
    \\
    \\  Builds run from the ii.zon dir with these env vars set, to stamp the binary:
    \\    II_VERSION II_DESC II_DATE II_COMMIT II_DIRTY II_VARIANT
    \\
    \\  ii.zon:
    \\    .{
    \\        .targets = .{
    \\            .trash = .{
    \\                .lang = .zig,  // .zig (zig build) .rust (cargo build) .cmd (args as argv)
    \\                .variants = .{
    \\                    .dev = .{ .args = .{ "install-trash" } },
    \\                    .release = .{ .args = .{ "install-trash", "-Doptimize=ReleaseSafe" } },
    \\                },
    \\                // optional: .bin = "trash", .out = "zig-out/bin/trash",
    \\                //   .test_args = .{ "test" }  (zig build test, cargo test, or argv for .cmd)
    \\            },
    \\        },
    \\    }
    \\  Default variant args:
    \\    zig   dev: (none)          release: -Doptimize=ReleaseSafe
    \\    rust  dev: --bin <bin>     release: --release --bin <bin>
    \\    cmd   dev and release must be set
    \\  Default .out:
    \\    zig   zig-out/bin/<bin>
    \\    rust  target/<debug|release>/<bin>
    \\    cmd   must be set
    \\
    \\  Flags:
    \\  -r --release        Make a new release of each target and install it.
    \\  -i --install        Install the release build of each target.
    \\  -d --dev            With --install, --undo, --history: use the dev build, <bin>-dev.
    \\  -u --undo           Undo the last install of each target.
    \\  --history           List the installed versions of each target.
    \\  -l --list           List everything ii has installed.
    \\  --force             With --install or --release: install over a <bin> that
    \\                      another repo's target installed.
    \\  --bin-dir dir       Install dir. env: SAFEUTILS_II_BIN_DIR (default: ~/.local/bin)
    \\  --store-dir dir     Version store and install history.
    \\                      env: SAFEUTILS_II_STORE_DIR (default: $XDG_DATA_HOME/safeutils/ii)
    \\  -s --silent         Only print errors and build tool output.
    \\  -v --version        Print version.
    \\  -h --help           Display this help.
;

const Lang = enum { zig, rust, cmd };

const VariantKind = enum { dev, release };

const Variant = struct {
    args: []const []const u8 = &.{},
};

/// one entry of ii.zon `.targets`
const TargetConfig = struct {
    lang: Lang,
    bin: ?[]const u8 = null,
    out: ?[]const u8 = null,
    /// run before a release: `zig build <args>`, `cargo <args>`, or `<args>` for .cmd
    test_args: ?[]const []const u8 = null,
    variants: struct {
        dev: ?Variant = null,
        release: ?Variant = null,
    } = .{},
};

/// one entry of ii-release.zon, written by `ii --release`
const Release = struct {
    version: []const u8,
    desc: []const u8,
    date: []const u8,
};

const Target = struct {
    name: []const u8,
    config: TargetConfig,
    bin: []const u8,
    release: ?Release,
};

const Project = struct {
    /// absolute path of the dir holding ii.zon
    root: []const u8,
    config_path: []const u8,
    release_path: []const u8,
    targets: []const Target,
    /// every entry of ii-release.zon, including ones for removed targets
    releases: []const util.zon_map.Entry(Release),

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
        // names may be bin names of things installed from another repo
        const project = try loadProjectOptional(&ctx);
        var store = try openStore(&ctx);
        for (ctx.positionals, 0..) |name, i| {
            const key = try installKey(&ctx, project, name);
            undoOrHistory(&ctx, &store, key) catch |err| switch (err) {
                error.Failed => try exitSkipped(&ctx, ctx.positionals[i + 1 ..]),
                else => return err,
            };
        }
        ctx.reporter.EXIT_WITH_REPORT(0);
    }

    const project = try loadProject(&ctx);

    if (ctx.positionals.len == 0) {
        listTargets(project);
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

    if (ctx.flag_release) {
        try resolveDirs(&ctx);
        try releaseTargets(&ctx, project, targets.items, stamp);
        ctx.reporter.EXIT_WITH_REPORT(0);
    }

    if (ctx.flag_install) {
        try resolveDirs(&ctx);
        try checkInstallable(&ctx, targets.items, stamp);
        var store = try openStore(&ctx);
        for (targets.items, 0..) |target, i| {
            installTarget(&ctx, project, &store, target.*, stamp) catch |err| switch (err) {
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
    const mode_count = @as(u8, @intFromBool(ctx.flag_install)) +
        @intFromBool(ctx.flag_release) +
        @intFromBool(ctx.flag_undo) +
        @intFromBool(ctx.flag_history) +
        @intFromBool(ctx.flag_list);
    if (mode_count > 1) {
        try ctx.reporter.pushError("--install, --release, --undo, --history, and --list can't be combined", .{});
    }
    if (ctx.flag_dev and !(ctx.flag_install or ctx.flag_undo or ctx.flag_history)) {
        try ctx.reporter.pushError("--dev goes with --install, --undo, or --history (a plain `ii target` is already a dev build)", .{});
    }
    if (ctx.flag_force and !(ctx.flag_install or ctx.flag_release)) {
        try ctx.reporter.pushError("--force goes with --install or --release", .{});
    }
    if (ctx.flag_list and ctx.positionals.len > 0) {
        try ctx.reporter.pushError("--list takes no targets", .{});
    }
    if (ctx.positionals.len == 0) {
        if (ctx.flag_install) try ctx.reporter.pushError("--install needs a target", .{});
        if (ctx.flag_release) try ctx.reporter.pushError("--release needs a target", .{});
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

fn listTargets(project: Project) void {
    if (project.targets.len == 0) {
        util.log("no targets in {s}", .{project.config_path});
        return;
    }

    var name_width: usize = 0;
    for (project.targets) |target| name_width = @max(name_width, target.name.len);

    util.log("targets in {s}", .{project.config_path});
    for (project.targets) |target| {
        const pad = padding(name_width, target.name.len);
        if (target.release) |release| {
            util.log("  {s}{s}  {s: <4}  {s} ({s}) '{s}'", .{ target.name, pad, @tagName(target.config.lang), release.version, release.date, release.desc });
        } else {
            util.log("  {s}{s}  {s: <4}  unreleased", .{ target.name, pad, @tagName(target.config.lang) });
        }
    }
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
    const config_entries = try parseMap(ctx, TargetConfig, config_source, config_path, "targets");

    const release_entries = if (try readFileZ(ctx, release_path)) |release_source|
        try parseMap(ctx, Release, release_source, release_path, null)
    else
        &.{};

    var targets: std.ArrayList(Target) = .empty;
    for (config_entries) |entry| {
        const config = entry.value;
        const bin = config.bin orelse entry.name;
        if (!isSafeName(entry.name)) {
            try ctx.reporter.pushError("{s}: invalid target name '{s}' (use letters, digits, '.', '_', '-')", .{ config_path, entry.name });
        }
        if (!isSafeName(bin)) {
            try ctx.reporter.pushError("{s}: target {s}: invalid .bin '{s}' (use letters, digits, '.', '_', '-')", .{ config_path, entry.name, bin });
        }
        if (config.lang == .cmd) {
            if (config.out == null) {
                try ctx.reporter.pushError("{s}: target {s}: .lang = .cmd needs .out", .{ config_path, entry.name });
            }
            inline for (.{ "dev", "release" }) |kind| {
                const variant = @field(config.variants, kind);
                if (variant == null or variant.?.args.len == 0) {
                    try ctx.reporter.pushError("{s}: target {s}: .lang = .cmd needs .variants.{s}.args", .{ config_path, entry.name, kind });
                }
            }
        }

        var release: ?Release = null;
        for (release_entries) |release_entry| {
            if (std.mem.eql(u8, release_entry.name, entry.name)) release = release_entry.value;
        }

        try targets.append(ctx.arena, .{
            .name = entry.name,
            .config = config,
            .bin = bin,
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
        .targets = targets.items,
        .releases = release_entries,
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

fn parseMap(ctx: *Context, comptime T: type, source: [:0]const u8, path: []const u8, root_field: ?[]const u8) ![]util.zon_map.Entry(T) {
    var error_message: []const u8 = "";
    return util.zon_map.parse(T, .{
        .gpa = ctx.gpa,
        .arena = ctx.arena,
        .source = source,
        .path = path,
        .root_field = root_field,
        .error_message = &error_message,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            try ctx.reporter.pushError("{s}", .{error_message});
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
        false;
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

fn variantArgs(arena: Allocator, target: Target, kind: VariantKind) ![]const []const u8 {
    const configured = switch (kind) {
        .dev => target.config.variants.dev,
        .release => target.config.variants.release,
    };
    if (configured) |variant| return variant.args;
    return switch (target.config.lang) {
        .zig => switch (kind) {
            .dev => &.{},
            .release => &.{"-Doptimize=ReleaseSafe"},
        },
        .rust => switch (kind) {
            .dev => try arena.dupe([]const u8, &.{ "--bin", target.bin }),
            .release => try arena.dupe([]const u8, &.{ "--release", "--bin", target.bin }),
        },
        // rejected by loadProject
        .cmd => unreachable,
    };
}

/// where the build leaves the binary, relative to the project root unless absolute
fn outPath(ctx: *Context, target: Target, args: []const []const u8) ![]const u8 {
    if (target.config.out) |out| return out;
    return switch (target.config.lang) {
        .zig => blk: {
            const prefix = argValue(args, "-p", "--prefix") orelse "zig-out";
            break :blk try std.fs.path.join(ctx.arena, &.{ prefix, "bin", target.bin });
        },
        .rust => blk: {
            const target_dir = argValue(args, null, "--target-dir") orelse
                ctx.environ_map.get("CARGO_TARGET_DIR") orelse "target";
            var profile: []const u8 = "debug";
            for (args) |arg| {
                if (std.mem.eql(u8, arg, "--release") or std.mem.eql(u8, arg, "-r")) profile = "release";
            }
            if (argValue(args, null, "--profile")) |name| {
                profile = if (std.mem.eql(u8, name, "dev") or std.mem.eql(u8, name, "test")) "debug" else if (std.mem.eql(u8, name, "bench")) "release" else name;
            }
            if (argValue(args, null, "--target")) |triple| {
                break :blk try std.fs.path.join(ctx.arena, &.{ target_dir, triple, profile, target.bin });
            }
            break :blk try std.fs.path.join(ctx.arena, &.{ target_dir, profile, target.bin });
        },
        .cmd => unreachable,
    };
}

/// value of `-x value`, `--xx value`, or `--xx=value` in args
fn argValue(args: []const []const u8, short: ?[]const u8, long: []const u8) ?[]const u8 {
    var result: ?[]const u8 = null;
    for (args, 0..) |arg, i| {
        const is_flag = std.mem.eql(u8, arg, long) or (short != null and std.mem.eql(u8, arg, short.?));
        if (is_flag and i + 1 < args.len) {
            result = args[i + 1];
        } else if (std.mem.startsWith(u8, arg, long) and arg.len > long.len and arg[long.len] == '=') {
            result = arg[long.len + 1 ..];
        }
    }
    return result;
}

/// the II_* env a build or test step runs with
fn buildEnv(ctx: *Context, target: Target, kind: VariantKind, stamp: Stamp) !std.process.Environ.Map {
    var environ_map = try ctx.environ_map.clone(ctx.arena);
    switch (kind) {
        .dev => {
            try environ_map.put("II_VERSION", if (target.release) |release| release.version else "0.0.0");
            try environ_map.put("II_DESC", "dev");
            try environ_map.put("II_DATE", stamp.date);
        },
        .release => {
            const release = target.release.?;
            try environ_map.put("II_VERSION", release.version);
            try environ_map.put("II_DESC", release.desc);
            try environ_map.put("II_DATE", release.date);
        },
    }
    try environ_map.put("II_COMMIT", stamp.commit);
    try environ_map.put("II_DIRTY", if (stamp.dirty) "1" else "0");
    try environ_map.put("II_VARIANT", @tagName(kind));
    return environ_map;
}

/// run one build or test command from the project root with the II_* env
fn runStep(ctx: *Context, project: Project, target: Target, kind: VariantKind, stamp: Stamp, label: []const u8, argv: []const []const u8) !void {
    var environ_map = try buildEnv(ctx, target, kind, stamp);
    if (!ctx.flag_silent) util.log("{s} ({s}): {s}", .{ target.name, label, try joinArgv(ctx.arena, argv) });

    var child = util.exec.spawn(ctx.io, .{
        .args = argv,
        .stdin = .inherit,
        .stdout = .inherit,
        .stderr = .inherit,
        .cwd = .{ .path = project.root },
        .environ_map = &environ_map,
    }) catch |err| switch (err) {
        error.FileNotFound => return fail(ctx, "{s}: '{s}' not found", .{ target.name, argv[0] }),
        else => return fail(ctx, "{s}: could not run '{s}': {t}", .{ target.name, argv[0], err }),
    };

    switch (try child.wait(ctx.io)) {
        .exited => |code| if (code != 0) {
            return fail(ctx, "{s}: {s} failed ('{s}' exited with status {d})", .{ target.name, if (std.mem.eql(u8, label, "test")) "test" else "build", argv[0], code });
        },
        else => return fail(ctx, "{s}: {s} failed ('{s}' terminated unexpectedly)", .{ target.name, if (std.mem.eql(u8, label, "test")) "test" else "build", argv[0] }),
    }
}

/// run the target's build, returns the absolute path of the built binary
fn buildTarget(ctx: *Context, project: Project, target: Target, kind: VariantKind, stamp: Stamp) ![]const u8 {
    const arena = ctx.arena;
    const args = try variantArgs(arena, target, kind);

    var argv: std.ArrayList([]const u8) = .empty;
    switch (target.config.lang) {
        .zig => try argv.appendSlice(arena, &.{ "zig", "build" }),
        .rust => try argv.appendSlice(arena, &.{ "cargo", "build" }),
        .cmd => {},
    }
    try argv.appendSlice(arena, args);
    // the release check build runs before the release commit exists
    const label = if (std.mem.eql(u8, stamp.commit, "pending")) "release check" else @tagName(kind);
    try runStep(ctx, project, target, kind, stamp, label, argv.items);

    const out = try outPath(ctx, target, args);
    const out_abs = if (std.fs.path.isAbsolute(out)) out else try std.fs.path.join(arena, &.{ project.root, out });
    if (!pathExists(ctx, out_abs)) {
        return fail(ctx, "{s}: build finished but {s} was not found (set .out in {s})", .{ target.name, out, config_file_name });
    }

    if (!ctx.flag_silent) util.log("{s} ({s}) > {s}", .{ target.name, label, out });
    return out_abs;
}

/// run the target's .test_args, if any: `zig build <args>`, `cargo <args>`, or `<args>`
fn testTarget(ctx: *Context, project: Project, target: Target, kind: VariantKind, stamp: Stamp) !void {
    const test_args = target.config.test_args orelse return;
    if (test_args.len == 0) return;
    var argv: std.ArrayList([]const u8) = .empty;
    switch (target.config.lang) {
        .zig => try argv.appendSlice(ctx.arena, &.{ "zig", "build" }),
        .rust => try argv.append(ctx.arena, "cargo"),
        .cmd => {},
    }
    try argv.appendSlice(ctx.arena, test_args);
    try runStep(ctx, project, target, kind, stamp, "test", argv.items);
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
        try std.fs.path.join(ctx.arena, &.{ try util.dirpath.xdgDataHome(ctx.arena, ctx.environ_map), "safeutils/ii" });
    ctx.bin_dir = try std.fs.path.resolve(ctx.arena, &.{ cwd, bin_dir });
    ctx.store_dir = try std.fs.path.resolve(ctx.arena, &.{ cwd, store_dir });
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

/// the name in the bin dir for a target name (or an installed bin name)
fn installKey(ctx: *Context, project: ?Project, name: []const u8) ![]const u8 {
    const bin = if (project) |p| (if (p.find(name)) |target| target.bin else name) else name;
    return if (ctx.flag_dev) try util.fmt(ctx.arena, "{s}-dev", .{bin}) else bin;
}

/// release installs need a recorded release and a clean commit to build
fn checkInstallable(ctx: *Context, targets: []const *const Target, stamp: Stamp) !void {
    if (ctx.flag_dev) return;
    if (std.mem.eql(u8, stamp.commit, "unknown")) {
        try ctx.reporter.pushError("--install needs a git repo with a commit (or use --dev)", .{});
    } else if (stamp.dirty) {
        try ctx.reporter.pushError("--install needs a clean working tree, commit or stash your changes (or use --dev)", .{});
    }
    for (targets) |target| {
        if (target.release == null) {
            try ctx.reporter.pushError("{s}: no release in {s}", .{ target.name, release_file_name });
        }
    }
    if (ctx.reporter.isError()) {
        ctx.reporter.EXIT_WITH_REPORT(1);
    }
}

fn nowSeconds(ctx: *Context) i64 {
    return Io.Clock.real.now(ctx.io).toSeconds();
}

fn installKeyFor(ctx: *Context, target: Target, kind: VariantKind) ![]const u8 {
    return if (kind == .dev) try util.fmt(ctx.arena, "{s}-dev", .{target.bin}) else target.bin;
}

/// refuse to install over another repo's install, or into a different bin dir
fn checkInstallOwner(ctx: *Context, project: Project, store: *Store, target: Target, key: []const u8) !void {
    const installed = store.get(key) orelse return;
    const same_owner = std.mem.eql(u8, installed.repo, project.root) and std.mem.eql(u8, installed.target, target.name);
    if (!same_owner and !ctx.flag_force) {
        return fail(ctx, "{s}: already installed by target {s} in {s} (use --force to replace it)", .{ key, installed.target, installed.repo });
    }
    if (!std.mem.eql(u8, installed.bin_dir, ctx.bin_dir)) {
        return fail(ctx, "{s}: installed in {s}, not {s} (--undo it there until it is gone first)", .{ key, installed.bin_dir, ctx.bin_dir });
    }
}

fn installTarget(ctx: *Context, project: Project, store: *Store, target: Target, stamp: Stamp) !void {
    const kind: VariantKind = if (ctx.flag_dev) .dev else .release;
    const key = try installKeyFor(ctx, target, kind);
    try checkInstallOwner(ctx, project, store, target, key);
    const id = try buildIntoStore(ctx, project, store, target, kind, key, stamp);
    try linkInstall(ctx, project, store, target, kind, key, id, stamp);
}

/// build the target (unless this release is already stored) and copy it
/// into the store, returns its store id. touches nothing outside the store.
fn buildIntoStore(ctx: *Context, project: Project, store: *Store, target: Target, kind: VariantKind, key: []const u8, stamp: Stamp) ![]const u8 {
    const arena = ctx.arena;
    const id = switch (kind) {
        .release => try util.fmt(arena, "{s}-{s}", .{ target.release.?.version, stamp.commitShort() }),
        .dev => try util.fmt(arena, "dev-{s}{s}-{d}", .{ stamp.commitShort(), if (stamp.dirty) "-dirty" else "", nowSeconds(ctx) }),
    };
    const store_bin = try store.versionBin(key, id);

    if (kind == .release and store.exists(store_bin)) {
        if (!ctx.flag_silent) util.log("{s} ({t}): {s} is already in the store", .{ target.name, kind, id });
        return id;
    }

    const out_abs = try buildTarget(ctx, project, target, kind, stamp);
    Io.Dir.cwd().createDirPath(ctx.io, try store.versionDir(key, id)) catch |err|
        return fail(ctx, "{s}: could not create {s}: {t}", .{ key, try store.versionDir(key, id), err });
    Io.Dir.copyFile(Io.Dir.cwd(), out_abs, Io.Dir.cwd(), store_bin, ctx.io, .{}) catch |err|
        return fail(ctx, "{s}: could not copy {s} into the store: {t}", .{ key, out_abs, err });
    const release: Release = target.release orelse .{ .version = "0.0.0", .desc = "dev", .date = stamp.date };
    store.writeMeta(key, id, .{
        .kind = .build,
        .target = target.name,
        .repo = project.root,
        .variant = @tagName(kind),
        .version = release.version,
        .desc = if (kind == .dev) "dev" else release.desc,
        .date = if (kind == .dev) stamp.date else release.date,
        .commit = stamp.commit,
        .dirty = stamp.dirty,
    }) catch |err| return fail(ctx, "{s}: could not write {s} meta: {t}", .{ key, id, err });
    return id;
}

/// point <bin dir>/<key> at a stored build and record it in installed.zon
fn linkInstall(ctx: *Context, project: Project, store: *Store, target: Target, kind: VariantKind, key: []const u8, id: []const u8, stamp: Stamp) !void {
    const arena = ctx.arena;
    const bin_path = try std.fs.path.join(arena, &.{ ctx.bin_dir, key });
    const store_bin = try store.versionBin(key, id);

    var history: std.ArrayList([]const u8) = .empty;
    if (store.get(key)) |installed| try history.appendSlice(arena, installed.history);

    // keep anything at bin_path that ii did not put there
    if (store.exists(bin_path) and !(store.isManagedLink(bin_path, key) catch false)) {
        const adopted_id = try adoptFile(ctx, store, key, bin_path, stamp);
        try history.append(arena, adopted_id);
    }

    Io.Dir.cwd().createDirPath(ctx.io, ctx.bin_dir) catch |err|
        return fail(ctx, "could not create {s}: {t}", .{ ctx.bin_dir, err });
    store.swapLink(bin_path, store_bin) catch |err|
        return fail(ctx, "{s}: could not link {s}: {t}", .{ key, bin_path, err });

    if (history.items.len == 0 or !std.mem.eql(u8, history.items[history.items.len - 1], id)) {
        try history.append(arena, id);
    }
    try store.put(key, .{
        .target = target.name,
        .repo = project.root,
        .bin_dir = ctx.bin_dir,
        .history = history.items,
    });
    try saveStore(ctx, store);

    if (!ctx.flag_silent) util.log("{s} ({t}): installed {s} > {s}", .{ target.name, kind, bin_path, id });
}

/// move a file ii did not install into the store, returns its store id
fn adoptFile(ctx: *Context, store: *Store, key: []const u8, bin_path: []const u8, stamp: Stamp) ![]const u8 {
    const work_dir = util.WorkDir.cwd(ctx.io, ctx.environ_map);
    const stat = (try work_dir.statNoFollow(bin_path)).?;
    if (stat.kind == .directory) {
        return fail(ctx, "{s}: {s} is a directory, not replacing it", .{ key, bin_path });
    }
    const adopted_id = try util.fmt(ctx.arena, "{s}{d}", .{ Store.adopted_prefix, nowSeconds(ctx) });
    Io.Dir.cwd().createDirPath(ctx.io, try store.versionDir(key, adopted_id)) catch |err|
        return fail(ctx, "{s}: could not create {s}: {t}", .{ key, try store.versionDir(key, adopted_id), err });
    work_dir.move(bin_path, try store.versionBin(key, adopted_id)) catch |err|
        return fail(ctx, "{s}: could not move {s} into the store: {t}", .{ key, bin_path, err });
    store.writeMeta(key, adopted_id, .{
        .kind = .adopted,
        .original_path = bin_path,
        .date = stamp.date,
    }) catch |err| return fail(ctx, "{s}: could not write {s} meta: {t}", .{ key, adopted_id, err });
    try ctx.reporter.pushWarning("{s}: moved the existing {s} into the store, --undo puts it back", .{ key, bin_path });
    return adopted_id;
}

fn saveStore(ctx: *Context, store: *Store) !void {
    store.save() catch |err| return fail(ctx, "could not write {s}: {t}", .{ try store.installedPath(), err });
}

fn deleteIfExists(ctx: *Context, path: []const u8) !void {
    Io.Dir.cwd().deleteFile(ctx.io, path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return fail(ctx, "could not remove {s}: {t}", .{ path, err }),
    };
}

fn undoOrHistory(ctx: *Context, store: *Store, key: []const u8) !void {
    if (ctx.flag_undo) return undoInstall(ctx, store, key);
    return showHistory(ctx, store, key);
}

fn undoInstall(ctx: *Context, store: *Store, key: []const u8) !void {
    const installed = store.get(key) orelse {
        util.log("{s}: nothing to undo", .{key});
        return;
    };
    const bin_path = try std.fs.path.join(ctx.arena, &.{ installed.bin_dir, key });
    const history = installed.history;
    if (history.len == 0) {
        store.remove(key);
        try saveStore(ctx, store);
        util.log("{s}: nothing to undo", .{key});
        return;
    }

    if (store.exists(bin_path) and !(store.isManagedLink(bin_path, key) catch false)) {
        return fail(ctx, "{s}: {s} was changed outside ii, not touching it", .{ key, bin_path });
    }

    const current = history[history.len - 1];
    var remaining = history[0 .. history.len - 1];

    if (remaining.len == 0) {
        try deleteIfExists(ctx, bin_path);
        store.remove(key);
        try saveStore(ctx, store);
        if (!ctx.flag_silent) util.log("{s}: removed {s} (nothing older, {s} stays in the store)", .{ key, bin_path, current });
        return;
    }

    const previous = remaining[remaining.len - 1];
    const previous_bin = try store.versionBin(key, previous);
    if (!store.exists(previous_bin)) {
        return fail(ctx, "{s}: {s} is missing from the store, not touching {s}", .{ key, previous_bin, bin_path });
    }

    if (std.mem.startsWith(u8, previous, Store.adopted_prefix)) {
        // the original file goes back and ii stops tracking it
        try deleteIfExists(ctx, bin_path);
        const work_dir = util.WorkDir.cwd(ctx.io, ctx.environ_map);
        work_dir.move(previous_bin, bin_path) catch |err|
            return fail(ctx, "{s}: could not move {s} back to {s}: {t}", .{ key, previous_bin, bin_path, err });
        Io.Dir.cwd().deleteTree(ctx.io, try store.versionDir(key, previous)) catch {};
        remaining = remaining[0 .. remaining.len - 1];
        if (!ctx.flag_silent) util.log("{s}: {s} > the original {s}", .{ key, current, bin_path });
    } else {
        store.swapLink(bin_path, previous_bin) catch |err|
            return fail(ctx, "{s}: could not link {s}: {t}", .{ key, bin_path, err });
        if (!ctx.flag_silent) util.log("{s}: {s} > {s}", .{ key, current, previous });
    }

    if (remaining.len == 0) {
        store.remove(key);
    } else {
        installed.history = remaining;
    }
    try saveStore(ctx, store);
}

fn showHistory(ctx: *Context, store: *Store, key: []const u8) !void {
    const installed = store.get(key) orelse return fail(ctx, "{s}: not installed by ii", .{key});
    util.log("{s} > {s}/{s} (target {s} in {s})", .{ key, installed.bin_dir, key, installed.target, installed.repo });

    var id_width: usize = 0;
    for (installed.history) |id| id_width = @max(id_width, id.len);

    var i = installed.history.len;
    while (i > 0) {
        i -= 1;
        const id = installed.history[i];
        const marker = if (i == installed.history.len - 1) "*" else " ";
        const pad = padding(id_width, id.len);
        const meta = store.readMeta(key, id) orelse {
            util.log("  {s} {s}{s}  (missing from the store)", .{ marker, id, pad });
            continue;
        };
        switch (meta.kind) {
            .adopted => util.log("  {s} {s}{s}  ({s}) original file from {s}", .{ marker, id, pad, meta.date, meta.original_path }),
            .build => util.log("  {s} {s}{s}  ({s}) '{s}'", .{ marker, id, pad, meta.date, meta.desc }),
        }
    }
}

fn listInstalled(store: *Store) void {
    if (store.entries.items.len == 0) {
        util.log("nothing installed by ii (store: {s})", .{store.dir});
        return;
    }

    std.mem.sort(Store.Entry, store.entries.items, {}, struct {
        fn lessThan(_: void, a: Store.Entry, b: Store.Entry) bool {
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.lessThan);

    var name_width: usize = 0;
    var id_width: usize = 0;
    for (store.entries.items) |entry| {
        name_width = @max(name_width, entry.name.len);
        if (entry.value.history.len > 0) id_width = @max(id_width, entry.value.history[entry.value.history.len - 1].len);
    }

    util.log("installed by ii (store: {s})", .{store.dir});
    for (store.entries.items) |entry| {
        const history = entry.value.history;
        const current = if (history.len > 0) history[history.len - 1] else "-";
        util.log("  {s}{s}  {s}{s}  {s}", .{
            entry.name,
            padding(name_width, entry.name.len),
            current,
            padding(id_width, current.len),
            entry.value.repo,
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

fn releaseTargets(ctx: *Context, project: Project, targets: []const *const Target, stamp: Stamp) !void {
    if (std.mem.eql(u8, stamp.commit, "unknown")) {
        try ctx.reporter.pushError("--release needs a git repo with a commit", .{});
    } else if (stamp.dirty) {
        try ctx.reporter.pushError("--release needs a clean working tree, commit or stash your changes", .{});
    } else if (try runCapture(ctx, &.{ "git", "-C", project.root, "check-ignore", "-q", release_file_name }) != null) {
        try ctx.reporter.pushError("{s} is ignored by git, but releases commit it", .{release_file_name});
    }
    for (targets, 0..) |target, i| {
        for (targets[0..i]) |earlier| {
            if (earlier == target) try ctx.reporter.pushError("{s} is listed twice", .{target.name});
        }
    }
    if (ctx.reporter.isError()) ctx.reporter.EXIT_WITH_REPORT(1);

    // check installs can go ahead before anything is committed
    var store = try openStore(ctx);
    for (targets) |target| {
        checkInstallOwner(ctx, project, &store, target.*, target.bin) catch |err| switch (err) {
            error.Failed => {},
            else => return err,
        };
    }
    if (ctx.reporter.isError()) ctx.reporter.EXIT_WITH_REPORT(1);

    // ask everything up front so the builds can run unattended
    var plans: std.ArrayList(ReleasePlan) = .empty;
    for (targets) |target| {
        const release = promptRelease(ctx, target.*, stamp.date) catch |err| switch (err) {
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

    var releases: std.ArrayList(util.zon_map.Entry(Release)) = .empty;
    try releases.appendSlice(ctx.arena, project.releases);

    for (plans.items, 0..) |plan, i| {
        releaseOne(ctx, project, &store, plan, &releases, stamp.date) catch |err| switch (err) {
            error.Failed => try exitSkipped(ctx, ctx.positionals[i + 1 ..]),
            else => return err,
        };
    }
}

fn releaseOne(ctx: *Context, project: Project, store: *Store, plan: ReleasePlan, releases: *std.ArrayList(util.zon_map.Entry(Release)), date: []const u8) !void {
    const arena = ctx.arena;
    const target = plan.target;
    const release = target.release.?;

    // 1. check the build and tests before committing anything
    const check_stamp: Stamp = .{ .commit = "pending", .dirty = false, .date = date };
    _ = try buildTarget(ctx, project, target, .release, check_stamp);
    try testTarget(ctx, project, target, .release, check_stamp);
    if (try runCapture(ctx, &.{ "git", "-C", project.root, "status", "--porcelain" })) |status| {
        if (status.len != 0) {
            return fail(ctx, "{s}: the build changed files tracked by git, nothing was committed:\n{s}", .{ target.name, status });
        }
    }

    // 2. record the release in ii-release.zon, commit, and tag
    const original = try readFileZ(ctx, project.release_path);
    try setRelease(arena, releases, target.name, release);
    var content: Io.Writer.Allocating = .init(arena);
    try util.zon_map.serialize(Release, releases.items, &content.writer);
    Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = project.release_path, .data = content.written() }) catch |err| {
        try ctx.reporter.pushError("{s}: could not write {s}: {t}", .{ target.name, project.release_path, err });
        try rollbackRelease(ctx, project, plan, original, .written);
        return error.Failed;
    };

    const message = try util.fmt(arena, "{s} {s}: {s}", .{ target.name, release.version, release.desc });
    gitRun(ctx, project.root, &.{ "add", "--", release_file_name }) catch |err| switch (err) {
        error.Failed => return rollbackRelease(ctx, project, plan, original, .written),
        else => return err,
    };
    gitRun(ctx, project.root, &.{ "commit", "-q", "-m", message }) catch |err| switch (err) {
        error.Failed => return rollbackRelease(ctx, project, plan, original, .staged),
        else => return err,
    };
    gitRun(ctx, project.root, &.{ "tag", "-a", plan.tag, "-m", message }) catch |err| switch (err) {
        error.Failed => return rollbackRelease(ctx, project, plan, original, .committed),
        else => return err,
    };
    const commit = try runCapture(ctx, &.{ "git", "-C", project.root, "rev-parse", "HEAD" }) orelse {
        try ctx.reporter.pushError("{s}: could not read the release commit", .{target.name});
        return rollbackRelease(ctx, project, plan, original, .tagged);
    };

    // 3. the real build, stamped with the release commit
    const stamp: Stamp = .{ .commit = commit, .dirty = false, .date = date };
    const id = buildIntoStore(ctx, project, store, target, .release, target.bin, stamp) catch |err| switch (err) {
        error.Failed => return rollbackRelease(ctx, project, plan, original, .tagged),
        else => return err,
    };
    if (!ctx.flag_silent) util.log("{s}: released {s} ({s}), tagged {s}", .{ target.name, release.version, stamp.commitShort(), plan.tag });

    // 4. install. the release stands even if this fails
    linkInstall(ctx, project, store, target, .release, target.bin, id, stamp) catch |err| switch (err) {
        error.Failed => return fail(ctx, "{s}: {s} is released but not installed, fix the error above and run `ii {s} --install`", .{ target.name, release.version, target.name }),
        else => return err,
    };
}

/// undo a release commit as far as it got, always returns error.Failed
fn rollbackRelease(ctx: *Context, project: Project, plan: ReleasePlan, original: ?[]const u8, state: CommitState) !void {
    const name = plan.target.name;
    var ok = true;
    if (@intFromEnum(state) >= @intFromEnum(CommitState.tagged)) {
        gitRun(ctx, project.root, &.{ "tag", "-d", plan.tag }) catch |err| switch (err) {
            error.Failed => ok = false,
            else => return err,
        };
    }
    if (@intFromEnum(state) >= @intFromEnum(CommitState.committed)) {
        gitRun(ctx, project.root, &.{ "reset", "-q", "--soft", "HEAD~1" }) catch |err| switch (err) {
            error.Failed => ok = false,
            else => return err,
        };
    }
    if (@intFromEnum(state) >= @intFromEnum(CommitState.staged)) {
        gitRun(ctx, project.root, &.{ "reset", "-q", "--", release_file_name }) catch |err| switch (err) {
            error.Failed => ok = false,
            else => return err,
        };
    }
    const restored = if (original) |bytes|
        Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = project.release_path, .data = bytes })
    else
        Io.Dir.cwd().deleteFile(ctx.io, project.release_path);
    restored catch |err| switch (err) {
        error.FileNotFound => {},
        else => {
            try ctx.reporter.pushError("{s}: could not restore {s}: {t}", .{ name, project.release_path, err });
            ok = false;
        },
    };

    if (ok) {
        try ctx.reporter.pushWarning("{s}: rolled back, {s} and git are as they were before the release", .{ name, release_file_name });
    } else {
        try ctx.reporter.pushError("{s}: the rollback did not finish, check `git log`, `git tag`, and {s}", .{ name, release_file_name });
    }
    return error.Failed;
}

fn setRelease(arena: Allocator, releases: *std.ArrayList(util.zon_map.Entry(Release)), name: []const u8, release: Release) !void {
    for (releases.items) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) {
            entry.value = release;
            return;
        }
    }
    try releases.append(arena, .{ .name = name, .value = release });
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

fn promptRelease(ctx: *Context, target: Target, date: []const u8) !Release {
    const name = target.name;
    const previous = target.release;
    const previous_version = if (previous) |p| parseVersion(p.version) else null;
    if (previous) |p| {
        util.log("{s}: last release {s} ({s}) '{s}'", .{ name, p.version, p.date, p.desc });
    } else {
        util.log("{s}: no release yet", .{name});
    }

    const default_version: ?[]const u8 = if (previous_version) |v|
        try util.fmt(ctx.arena, "{d}.{d}.{d}", .{ v[0], v[1], v[2] + 1 })
    else if (previous == null)
        "0.1.0"
    else
        null;

    const version = while (true) {
        if (default_version) |default| {
            std.debug.print("{s} version [{s}]: ", .{ name, default });
        } else {
            std.debug.print("{s} version: ", .{name});
        }
        const line = try readLine(ctx) orelse return fail(ctx, "{s}: no version given", .{name});
        const input = if (line.len == 0) default_version orelse "" else line;
        const parsed = parseVersion(input) orelse {
            util.log("  the version must look like 1.2.3", .{});
            continue;
        };
        if (previous_version) |p| {
            if (!versionLess(p, parsed)) {
                util.log("  the version must be greater than {s}", .{previous.?.version});
                continue;
            }
        }
        break input;
    };

    const desc = while (true) {
        std.debug.print("{s} desc: ", .{name});
        const line = try readLine(ctx) orelse return fail(ctx, "{s}: no desc given", .{name});
        if (line.len == 0) {
            util.log("  a short description is needed", .{});
            continue;
        }
        break line;
    };

    return .{ .version = version, .desc = desc, .date = date };
}

/// next trimmed line of stdin, null at end of input
fn readLine(ctx: *Context) !?[]const u8 {
    if (ctx.stdin_reader == null) {
        ctx.stdin_reader = Io.File.stdin().readerStreaming(ctx.io, &ctx.stdin_buffer);
    }
    const reader = &ctx.stdin_reader.?.interface;
    const line = reader.takeDelimiter('\n') catch |err| switch (err) {
        error.StreamTooLong => return fail(ctx, "input line is too long", .{}),
        error.ReadFailed => return fail(ctx, "could not read stdin", .{}),
    } orelse return null;
    return try ctx.arena.dupe(u8, util.trim(std.mem.trimEnd(u8, line, "\r")));
}

/// MAJOR.MINOR.PATCH, digits only
fn parseVersion(text: []const u8) ?[3]u64 {
    var parts: [3]u64 = undefined;
    var iter = std.mem.splitScalar(u8, text, '.');
    for (&parts) |*part| {
        const digits = iter.next() orelse return null;
        if (digits.len == 0) return null;
        for (digits) |char| if (!std.ascii.isDigit(char)) return null;
        part.* = std.fmt.parseInt(u64, digits, 10) catch return null;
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

    /// release prompts read lines from here
    stdin_buffer: [4096]u8 = undefined,
    stdin_reader: ?Io.File.Reader = null,

    args: ArgIterator = undefined,
    positionals: [][:0]const u8 = undefined,
    flag_help: bool = false,
    flag_version: bool = false,
    flag_silent: bool = false,
    flag_install: bool = false,
    flag_release: bool = false,
    flag_dev: bool = false,
    flag_undo: bool = false,
    flag_history: bool = false,
    flag_list: bool = false,
    flag_force: bool = false,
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
        @"--install",
        i,
        @"--release",
        r,
        @"--dev",
        d,
        @"--undo",
        u,
        @"--history",
        @"--list",
        l,
        @"--force",
        @"--bin-dir",
        @"--store-dir",
    };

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
                    .i, .@"--install" => self.flag_install = true,
                    .r, .@"--release" => self.flag_release = true,
                    .d, .@"--dev" => self.flag_dev = true,
                    .u, .@"--undo" => self.flag_undo = true,
                    .@"--history" => self.flag_history = true,
                    .l, .@"--list" => self.flag_list = true,
                    .@"--force" => self.flag_force = true,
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
