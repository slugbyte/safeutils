const std = @import("std");
const builtin = @import("builtin");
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
    \\  ii (install it): release and install the Zig, Rust, and other CLIs listed in ii.zon.
    \\  ii.zon is found in the current dir or the closest parent dir,
    \\  stopping at the git repo root.
    \\
    \\  ii never prompts and never reads stdin, so it is safe to run from scripts
    \\  and agents. Builds and tests also get no stdin. On success ii exits 0;
    \\  on any error it exits 1 with the reason on stderr.
    \\
    \\  ii                        List targets, their last release, and what is installed.
    \\  ii target..               The same, for the named targets only. Builds nothing.
    \\  ii only releases. For a dev build, run the build tool yourself.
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
    \\      If step 3 fails, the commit and tag are removed. If files changed during
    \\      its build, the release stands but is not installed. Ctrl-C during step 3
    \\      leaves the commit and tag. Finish both with ii <target> --install, which
    \\      builds from the tag. A failed target stops the run: targets already
    \\      released stay released, the rest are skipped.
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
    \\  Installs only ever come from a release, never from whatever is checked out.
    \\
    \\  Installed files:
    \\    <bin dir>/<name> is a copy of the build, and so is everything a target's
    \\    .install lists. Every installed build is kept in the store with a sha256
    \\    per destination, so ii knows what it put there. A file or directory ii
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
    \\      .spec = 2,  // file format version, so a future ii can migrate it
    \\      .targets = .{
    \\        .{
    \\            .name = "trash",  // the target and installed bin name
    \\            .lang = .zig,     // .zig (zig build) .rust (cargo) .cmd (args as argv)
    \\            .release = .{ "install-trash", "-Doptimize=ReleaseSafe" },
    \\            .@"test" = .{"test-trash"},  // run before a release, .{} for none
    \\            // .cmd only: .out = "out/trash",  // where the build leaves the binary
    \\        },
    \\      },
    \\    }
    \\  .release and .@"test" are args for `zig build`, `cargo`, or the
    \\  whole argv for .cmd. With .rust and .cmd, .release can't be empty.
    \\  Every build runs from the ii.zon dir.
    \\
    \\  Installing more than the bin: (.lang = .zig only)
    \\    A target can list extra files or directories for ii to copy, like a
    \\    macOS .app bundle or a Linux desktop entry and icon. The build makes
    \\    them, ii only copies them: it never edits or signs anything.
    \\        .install = .{
    \\            .macos = .{
    \\                .{ "Demo.app", "{app}/Demo.app" },
    \\            },
    \\            .linux = .{
    \\                .{ "share/applications/demo.desktop", "{data}/applications/demo.desktop" },
    \\            },
    \\        },
    \\    Each entry is (path under the zig prefix, destination). ii uses the list
    \\    for the OS it runs on, and always installs the bin as well.
    \\    A destination starts with a template, then a path below it:
    \\      {bin}    the bin dir
    \\      {app}    ~/Applications (macOS only)
    \\      {data}   macOS: ~/Library/Application Support
    \\               Linux: $XDG_DATA_HOME, or ~/.local/share
    \\    No absolute paths, no ~, no "..". Destinations can't overlap each other
    \\    or the bin. A source the build did not make is an error, as is a symlink
    \\    inside a source directory (at most 4096 files, 32 levels deep).
    \\    A directory is ii's own only while it holds exactly the files ii copied.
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
    \\        its tests (like `test-<name>`), for .release and .@"test"
    \\      - not set the prefix, ii sets it so zig-out is left alone
    \\      - not read git, the clock, or env vars for the stamp: zig caches the
    \\        configure step on the -D options, a plain `zig build` stays cached
    \\      - with .install only: declare ii-bin-dir too. ii passes
    \\        -Dii-bin-dir=<absolute bin dir> so the build can write the bin's
    \\        path into what it makes (a desktop entry's Exec= line), and install
    \\        every .install source into the prefix in the same step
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
    \\      - .release is a `build` command, like .{ "build", "--bin", "x" }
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
    \\    II_DIRTY (always 0: ii only builds a clean tree or a tag). A plain
    \\    `cargo build` has none of them.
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
    \\  -u --undo           Undo the last install of each target.
    \\  --history           List the installed versions of each target.
    \\  -l --list           List everything ii has installed.
    \\  --force             With --release, --install: install over a <name> that
    \\                      another repo's target installed.
    \\  -t --trash          With --release, --install, --undo: trash what is at a
    \\                      destination and ii did not install.
    \\  -b --backup         Same, but move it to <name>.backup~.
    \\  --bin-dir dir       Install dir. env: SAFEUTILS_II_BIN_DIR (default: ~/.local/bin)
    \\  --store-dir dir     Install history and every installed build.
    \\                      env: SAFEUTILS_II_STORE_DIR (default: $XDG_DATA_HOME/ii)
    \\  -s --silent         Only print errors and build tool output.
    \\  -v --version        Print version.
    \\  -h --help           Display this help.
;

const Lang = enum { zig, rust, cmd };

/// The file format version of ii.zon. Bump it when the format changes, and
/// keep the older shape readable for `--install` from an old tag (tagConfig).
const config_spec_version: u32 = 2;
/// The file format version of ii.re.zon. It has its own version because ii
/// writes this file: bumping it would rewrite every repo's release record.
const release_spec_version: u32 = 1;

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

/// one entry of ii.zon. .release and .test are `zig build <args>`,
/// `cargo <args>`, or `<args>` for .cmd
const TargetConfig = struct {
    /// target name and installed bin name
    name: []const u8,
    lang: Lang,
    release: []const []const u8,
    /// run before a release, empty for none
    @"test": []const []const u8,
    out: ?[]const u8 = null,
    /// extra things to install next to the bin, zig targets only
    install: InstallConfig = .{},
};

/// one entry of a target's .install list: (path under the zig prefix, destination)
const InstallPair = struct { []const u8, []const u8 };

/// a target's .install: extra things to copy next to the bin, one list per OS
const InstallConfig = struct {
    macos: []const InstallPair = &.{},
    linux: []const InstallPair = &.{},

    fn isEmpty(self: InstallConfig) bool {
        return self.macos.len == 0 and self.linux.len == 0;
    }

    /// the list for the OS ii runs on
    fn host(self: InstallConfig) []const InstallPair {
        return switch (builtin.os.tag) {
            .macos => self.macos,
            .linux => self.linux,
            else => &.{},
        };
    }
};

/// The most entries one .install list may hold.
const INSTALL_ENTRIES_MAX: usize = 64;

const Os = enum { macos, linux };

/// The base directories a destination can start with, written `{name}/...`.
/// ii never writes an .install entry anywhere else.
const Template = enum {
    bin,
    app,
    data,

    fn definedOn(self: Template, os: Os) bool {
        return switch (self) {
            .bin, .data => true,
            // Linux has no per-user applications dir, a desktop entry goes in {data}.
            .app => os == .macos,
        };
    }
};

const Destination = struct {
    template: Template,
    /// the path below the template dir, at least one part
    rest: []const u8,
};

/// names ii uses beside a destination, so nothing may be installed under them
const RESERVED_SUFFIXES = [_][]const u8{ ".ii-tmp", ".ii-old", ".backup~" };

/// true for a relative path made of plain parts: none empty, `.`, or `..`
fn isPlainRelativePath(path: []const u8) bool {
    if (path.len == 0) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0) return false;
        if (std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
        if (std.mem.indexOfScalar(u8, part, 0) != null) return false;
    }
    return true;
}

/// why `text` is not a destination ii accepts, or null when it is one
fn destinationProblem(text: []const u8) ?[]const u8 {
    const template_hint = "must start with a template: {bin}/, {app}/, or {data}/";
    if (text.len == 0 or text[0] != '{') return template_hint;
    const close = std.mem.indexOfScalar(u8, text, '}') orelse return template_hint;
    if (std.meta.stringToEnum(Template, text[1..close]) == null) return "has an unknown template (templates: {bin}, {app}, {data})";
    // A bare template would make the base directory itself the destination.
    if (close + 1 >= text.len or text[close + 1] != '/') return "needs a path after the template, like {data}/applications/x.desktop";
    const rest = text[close + 2 ..];
    if (!isPlainRelativePath(rest)) return "needs a plain path after the template (no empty, '.', or '..' parts)";
    if (std.mem.indexOfAny(u8, rest, "{}") != null) return "can only have a template at the start";
    for (RESERVED_SUFFIXES) |suffix| {
        if (std.mem.endsWith(u8, rest, suffix)) return "can't end in .ii-tmp, .ii-old, or .backup~, ii uses those names";
    }
    return null;
}

/// the parts of a destination that passed destinationProblem
fn splitDestination(text: []const u8) Destination {
    std.debug.assert(destinationProblem(text) == null);
    const close = std.mem.indexOfScalar(u8, text, '}').?;
    return .{
        .template = std.meta.stringToEnum(Template, text[1..close]).?,
        .rest = text[close + 2 ..],
    };
}

/// Check a target's .install list, every OS's list on any host, so a mistake
/// in the other OS's list is found here and not on that machine. Pushes an
/// error per problem and returns false when there was one.
/// Per-.lang rules for a target. Pushes an error for each broken rule and
/// returns false when any is broken. Shared by loadProject and the tag's ii.zon,
/// since buildTarget relies on these (a .cmd without .out would panic).
fn checkLangConfig(ctx: *Context, config_path: []const u8, config: TargetConfig) !bool {
    const name = config.name;
    var ok = true;
    if (config.lang != .zig and config.release.len == 0) {
        try ctx.reporter.pushError("{s}: target {s}: .lang = .{t} needs .release args", .{ config_path, name, config.lang });
        ok = false;
    }
    if (config.lang == .zig) {
        if (config.out != null) {
            try ctx.reporter.pushError("{s}: target {s}: .lang = .zig takes no .out, ii builds into its own prefix", .{ config_path, name });
            ok = false;
        }
        if (setsPrefix(config.release)) {
            try ctx.reporter.pushError("{s}: target {s}: .release can't set -p/--prefix, ii sets it", .{ config_path, name });
            ok = false;
        }
    }
    if (config.lang == .rust and config.out != null) {
        try ctx.reporter.pushError("{s}: target {s}: .lang = .rust takes no .out, ii asks cargo where the binary is", .{ config_path, name });
        ok = false;
    }
    if (config.lang == .cmd and config.out == null) {
        try ctx.reporter.pushError("{s}: target {s}: .lang = .cmd needs .out", .{ config_path, name });
        ok = false;
    }
    return ok;
}

fn checkInstallConfig(ctx: *Context, config_path: []const u8, config: TargetConfig) !bool {
    if (config.install.isEmpty()) return true;
    const name = config.name;
    if (config.lang != .zig) {
        try ctx.reporter.pushError("{s}: target {s}: .install is for .lang = .zig only, ii copies from the zig prefix", .{ config_path, name });
        return false;
    }
    var ok = true;
    const bin_destination = try util.fmt(ctx.arena, "{{bin}}/{s}", .{name});
    const lists = [_]struct { os: Os, pairs: []const InstallPair }{
        .{ .os = .macos, .pairs = config.install.macos },
        .{ .os = .linux, .pairs = config.install.linux },
    };
    for (lists) |list| {
        if (list.pairs.len > INSTALL_ENTRIES_MAX) {
            try ctx.reporter.pushError("{s}: target {s}: .install.{t} has {d} entries, the most is {d}", .{ config_path, name, list.os, list.pairs.len, INSTALL_ENTRIES_MAX });
            ok = false;
            continue;
        }
        for (list.pairs, 0..) |pair, index| {
            const source = pair[0];
            const destination = pair[1];
            if (!isPlainRelativePath(source)) {
                try ctx.reporter.pushError("{s}: target {s}: .install.{t} source '{s}' must be a path under the zig prefix (no empty, '.', or '..' parts)", .{ config_path, name, list.os, source });
                ok = false;
            }
            if (destinationProblem(destination)) |problem| {
                try ctx.reporter.pushError("{s}: target {s}: .install.{t} destination '{s}' {s}", .{ config_path, name, list.os, destination, problem });
                ok = false;
                continue;
            }
            const template = splitDestination(destination).template;
            if (!template.definedOn(list.os)) {
                try ctx.reporter.pushError("{s}: target {s}: .install.{t} destination '{s}': {{{t}}} is not defined on {t}", .{ config_path, name, list.os, destination, template, list.os });
                ok = false;
            }
            if (Store.pathsOverlap(destination, bin_destination)) {
                try ctx.reporter.pushError("{s}: target {s}: .install.{t} destination '{s}' overlaps the bin, which ii always installs", .{ config_path, name, list.os, destination });
                ok = false;
            }
            for (list.pairs[0..index]) |earlier| {
                if (destinationProblem(earlier[1]) != null) continue;
                if (Store.pathsOverlap(destination, earlier[1])) {
                    try ctx.reporter.pushError("{s}: target {s}: .install.{t} destinations '{s}' and '{s}' overlap", .{ config_path, name, list.os, earlier[1], destination });
                    ok = false;
                }
            }
        }
    }
    return ok;
}

/// ii.zon as it was with .spec = 1. Only read from a release tag, so that
/// `--install` can still rebuild a release made before spec 2.
const ConfigFileV1 = struct {
    spec: u32,
    targets: []const TargetConfigV1,
};

const TargetConfigV1 = struct {
    name: []const u8,
    lang: Lang,
    /// Parsed so the old file is accepted, never used: ii no longer makes dev builds.
    dev: []const []const u8,
    release: []const []const u8,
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
        // names are bin names, so this works from any dir. --history only reads.
        var store = if (ctx.flag_undo) try openStoreForWrite(&ctx) else try openStore(&ctx);
        for (ctx.positionals, 0..) |name, i| {
            undoOrHistory(&ctx, &store, name) catch |err| switch (err) {
                error.Failed => try exitSkipped(&ctx, ctx.positionals[i + 1 ..]),
                else => return err,
            };
        }
        ctx.reporter.EXIT_WITH_REPORT(0);
    }

    const project = try loadProject(&ctx);

    if (ctx.positionals.len == 0) {
        var all: std.ArrayList(*const Target) = .empty;
        for (project.targets) |*target| try all.append(arena, target);
        try listTargets(&ctx, project, all.items);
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

    if (!ctx.flag_release and !ctx.flag_install) {
        // Status only: no git and no build, ii makes nothing but releases.
        try listTargets(&ctx, project, targets.items);
        ctx.reporter.EXIT_WITH_REPORT(0);
    }

    // builds use the store dir for their output
    try resolveDirs(&ctx);

    if (ctx.flag_release) {
        const stamp = try readStamp(&ctx, project.root);
        try releaseTargets(&ctx, project, targets.items, stamp);
        ctx.reporter.EXIT_WITH_REPORT(0);
    }

    if (ctx.flag_install) {
        var store = try openStoreForWrite(&ctx);
        for (targets.items) |target| {
            if (target.release == null) {
                try ctx.reporter.pushError("{s}: no release in {s}, make one with --release", .{ target.name, release_file_name });
                continue;
            }
            checkInstall(&ctx, project, &store, target.*) catch |err| switch (err) {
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

    // validateFlags leaves only the modes handled above.
    unreachable;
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
    const installs = ctx.flag_release or ctx.flag_install;
    if (ctx.flag_force and !installs) {
        try ctx.reporter.pushError("--force goes with --release or --install", .{});
    }
    if (ctx.flag_trash and ctx.flag_backup) {
        try ctx.reporter.pushError("--trash and --backup can't be combined", .{});
    }
    if ((ctx.flag_trash or ctx.flag_backup) and !(installs or ctx.flag_undo)) {
        try ctx.reporter.pushError("--trash and --backup go with --release, --install, or --undo", .{});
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

/// print the status line of each of `targets`: last release and what is installed
fn listTargets(ctx: *Context, project: Project, targets: []const *const Target) !void {
    if (project.targets.len == 0) {
        util.log("no targets in {s}", .{project.config_path});
        return;
    }

    // what is installed is extra, so a missing or broken store just leaves it out
    try resolveDirs(ctx);
    var error_message: []const u8 = "";
    var store: ?Store = Store.load(ctx.arena, ctx.gpa, ctx.io, ctx.store_dir, &error_message) catch null;

    var name_width: usize = 0;
    for (targets) |target| name_width = @max(name_width, target.name.len);

    util.log("targets in {s}", .{project.config_path});
    for (targets) |target| {
        const pad = padding(name_width, target.name.len);
        const installed = if (store) |*s| try installedSummary(ctx, s, project, target.*) else "";
        if (target.release) |release| {
            util.log("  {s}{s}  {s: <4}  {s} ({s}) '{s}'{s}", .{ target.name, pad, @tagName(target.config.lang), release.version, release.date, release.desc, installed });
        } else {
            util.log("  {s}{s}  {s: <4}  unreleased{s}", .{ target.name, pad, @tagName(target.config.lang), installed });
        }
    }
}

/// "  installed: <id>" for what ii installed under this target's name, or ""
fn installedSummary(ctx: *Context, store: *Store, project: Project, target: Target) ![]const u8 {
    const entry = store.get(target.name) orelse return "";
    const build = entry.current() orelse return "";
    var out: std.ArrayList(u8) = .empty;
    try out.print(ctx.arena, "  installed: {s}", .{build.id});
    const ours = std.mem.eql(u8, build.repo, project.root) and std.mem.eql(u8, build.target, target.name);
    if (!ours) try out.print(ctx.arena, " (from {s} in {s})", .{ build.target, build.repo });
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
    const configs = (try parseFile(ctx, ConfigFile, config_spec_version, config_source, config_path)).targets;

    const releases = if (try readFileZ(ctx, release_path)) |release_source|
        (try parseFile(ctx, ReleaseFile, release_spec_version, release_source, release_path)).releases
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
        _ = try checkLangConfig(ctx, config_path, config);
        // Pushes its own errors, which stop the run below.
        _ = try checkInstallConfig(ctx, config_path, config);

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
fn parseFile(ctx: *Context, comptime T: type, spec_version: u32, source: [:0]const u8, path: []const u8) !T {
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
            if (T == ConfigFile and head.spec == 1) {
                // The one change from spec 1, so say exactly what to do.
                try ctx.reporter.pushError("{s}: .spec = 1 is from an older ii: ii no longer makes dev builds, remove .dev from every target and set .spec = {d}", .{ path, spec_version });
            } else {
                try ctx.reporter.pushError("{s}: .spec = {d} is not supported, this ii reads .spec = {d}", .{ path, head.spec, spec_version });
            }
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
        return fail(ctx, "{s}: cargo built no executable (is .release a `build`?)", .{target.name});
    }
    return fail(ctx, "{s}: cargo built {d} executables and none is named {s}, add `--bin <bin>` to the args", .{ target.name, paths.items.len, target.name });
}

/// zig args that set the install prefix: -p, --prefix, --prefix=...
fn setsPrefix(args: []const []const u8) bool {
    for (args) |arg| {
        if (std.mem.eql(u8, arg, "-p") or std.mem.eql(u8, arg, "--prefix") or std.mem.startsWith(u8, arg, "--prefix=")) return true;
    }
    return false;
}

/// the stamp as zig -D options, see "Setting up a zig build" in the help
fn appendZigStamp(ctx: *Context, argv: *std.ArrayList([]const u8), target: Target, stamp: Stamp) !void {
    const arena = ctx.arena;
    // Every build is of a release, so the target always has one.
    const release = target.release.?;
    try argv.appendSlice(arena, &.{
        try util.fmt(arena, "-Dii-target={s}", .{target.name}),
        try util.fmt(arena, "-Dii-version={s}", .{release.version}),
        try util.fmt(arena, "-Dii-desc={s}", .{release.desc}),
        try util.fmt(arena, "-Dii-date={s}", .{release.date}),
        try util.fmt(arena, "-Dii-commit={s}", .{stamp.commit}),
        try util.fmt(arena, "-Dii-dirty={}", .{stamp.dirty}),
    });
    // Only a build that makes .install artifacts needs to know where the bin
    // goes (a desktop entry's Exec= line), so other build.zig files stay as they are.
    if (!target.config.install.isEmpty()) {
        try argv.append(arena, try util.fmt(arena, "-Dii-bin-dir={s}", .{ctx.bin_dir}));
    }
}

/// the II_* env a build or test step runs with
fn buildEnv(ctx: *Context, target: Target, stamp: Stamp) !std.process.Environ.Map {
    var environ_map = try ctx.environ_map.clone(ctx.arena);
    // Every build is of a release, so the target always has one.
    const release = target.release.?;
    try environ_map.put("II_VERSION", release.version);
    try environ_map.put("II_DESC", release.desc);
    try environ_map.put("II_DATE", release.date);
    try environ_map.put("II_COMMIT", stamp.commit);
    try environ_map.put("II_DIRTY", if (stamp.dirty) "1" else "0");
    try environ_map.put("II_TARGET", target.name);
    return environ_map;
}

/// run one build or test command from the project root with the II_* env
/// with `capture_stdout` the command's stdout is returned instead of shown
fn runStep(ctx: *Context, project: Project, target: Target, stamp: Stamp, label: []const u8, argv: []const []const u8, capture_stdout: bool) ![]const u8 {
    var environ_map = try buildEnv(ctx, target, stamp);
    // Only .rust: ii asks cargo where that binary is. A .cmd that runs cargo itself has a
    // fixed .out, so moving its target dir would make ii look in the wrong place.
    if (target.config.lang == .rust) {
        if (project.cargo_target_dir) |dir| {
            if (environ_map.get("CARGO_TARGET_DIR") == null) try environ_map.put("CARGO_TARGET_DIR", dir);
        }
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

/// run the target's release build, returns the absolute path of the built binary
fn buildTarget(ctx: *Context, project: Project, target: Target, stamp: Stamp) ![]const u8 {
    const arena = ctx.arena;
    const args = target.config.release;

    var argv: std.ArrayList([]const u8) = .empty;
    switch (target.config.lang) {
        .zig => try argv.appendSlice(arena, &.{ "zig", "build" }),
        .rust => try argv.append(arena, "cargo"),
        .cmd => {},
    }
    try argv.appendSlice(arena, args);
    // the release check build runs before the release commit exists
    const is_check = std.mem.eql(u8, stamp.commit, "pending");
    const label = if (is_check) "release check" else "release";

    // zig builds go to ii's own prefix, so zig-out is left alone and ii knows
    // exactly where the binary is. It is deleted before every build, so the
    // check build and the real build can share it and nothing stale survives.
    const zig_prefix = try zigPrefix(ctx, target.name);
    if (target.config.lang == .zig) {
        Io.Dir.cwd().deleteTree(ctx.io, zig_prefix) catch {};
        try argv.appendSlice(arena, &.{ "-p", zig_prefix });
        try appendZigStamp(ctx, &argv, target, stamp);
    }
    // cargo says where the binary is, see rustExecutable
    if (target.config.lang == .rust) try argv.append(arena, "--message-format=json-render-diagnostics");
    const stdout = try runStep(ctx, project, target, stamp, label, argv.items, target.config.lang == .rust);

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

/// the prefix ii passes to `zig build -p` for a target
fn zigPrefix(ctx: *Context, name: []const u8) ![]const u8 {
    return std.fs.path.join(ctx.arena, &.{ ctx.store_dir, "out", name });
}

/// run the target's .test args, if any: `zig build <args>`, `cargo <args>`, or `<args>`
fn testTarget(ctx: *Context, project: Project, target: Target, stamp: Stamp) !void {
    const test_args = target.config.@"test";
    if (test_args.len == 0) return;
    var argv: std.ArrayList([]const u8) = .empty;
    switch (target.config.lang) {
        .zig => try argv.appendSlice(ctx.arena, &.{ "zig", "build" }),
        .rust => try argv.append(ctx.arena, "cargo"),
        .cmd => {},
    }
    try argv.appendSlice(ctx.arena, test_args);
    if (target.config.lang == .zig) try appendZigStamp(ctx, &argv, target, stamp);
    _ = try runStep(ctx, project, target, stamp, "test", argv.items, false);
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

/// An env var's value, or null when it is unset or empty. An empty dir var would
/// otherwise resolve to the cwd and scatter the store or bins across repos.
fn envNonEmpty(ctx: *Context, key: []const u8) ?[]const u8 {
    const value = ctx.environ_map.get(key) orelse return null;
    if (value.len == 0) return null;
    return value;
}

fn resolveDirs(ctx: *Context) !void {
    const cwd = try std.process.currentPathAlloc(ctx.io, ctx.arena);
    const bin_dir = ctx.flag_bin_dir orelse
        envNonEmpty(ctx, "SAFEUTILS_II_BIN_DIR") orelse
        try std.fs.path.join(ctx.arena, &.{ util.dirpath.home(ctx.environ_map), ".local/bin" });
    const store_dir = ctx.flag_store_dir orelse
        envNonEmpty(ctx, "SAFEUTILS_II_STORE_DIR") orelse
        try std.fs.path.join(ctx.arena, &.{ try util.dirpath.xdgDataHome(ctx.arena, ctx.environ_map), "ii" });
    ctx.bin_dir = try realpathOrSelf(ctx, try std.fs.path.resolve(ctx.arena, &.{ cwd, bin_dir }));
    ctx.store_dir = try realpathOrSelf(ctx, try std.fs.path.resolve(ctx.arena, &.{ cwd, store_dir }));
}

/// Bounds the ancestor walk in realpathOrSelf; a path has far fewer components.
const REALPATH_ANCESTOR_MAX: usize = 4096;

/// the real path of `path` with symlinks resolved. When `path` doesn't exist yet,
/// the deepest existing ancestor is resolved and the missing tail appended, so a
/// dir created later (/tmp/x/bin -> /private/tmp/x/bin) is spelled the same way
/// before and after it exists.
fn realpathOrSelf(ctx: *Context, path: []const u8) ![]const u8 {
    std.debug.assert(std.fs.path.isAbsolute(path));
    var ancestor: []const u8 = path;
    var attempt: usize = 0;
    while (attempt < REALPATH_ANCESTOR_MAX) : (attempt += 1) {
        const real = Io.Dir.realPathFileAbsoluteAlloc(ctx.io, ancestor, ctx.arena) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                ancestor = std.fs.path.dirname(ancestor) orelse return path;
                continue;
            },
        };
        if (ancestor.len == path.len) return real;
        // Trim the separator; the root ancestor "/" already ends with one.
        return try std.fs.path.join(ctx.arena, &.{ real, std.mem.trimStart(u8, path[ancestor.len..], "/") });
    }
    return path;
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

/// Take an exclusive lock on `<store>/lock` before the store is loaded, held until
/// the process exits (the OS drops it then, even after a crash). Without it two
/// runs that load the store at once each save their own copy and one record is lost.
fn lockStore(ctx: *Context) !void {
    const cwd = Io.Dir.cwd();
    cwd.createDirPath(ctx.io, ctx.store_dir) catch |err| {
        try ctx.reporter.pushError("could not create the store dir {s}: {t}", .{ ctx.store_dir, err });
        ctx.reporter.EXIT_WITH_REPORT(1);
    };
    const lock_path = try std.fs.path.join(ctx.arena, &.{ ctx.store_dir, "lock" });
    // Intentionally never closed: closing would release the lock early.
    _ = cwd.createFile(ctx.io, lock_path, .{ .truncate = false, .lock = .exclusive, .lock_nonblocking = true }) catch |err| switch (err) {
        error.WouldBlock => {
            try ctx.reporter.pushError("another ii is changing the store in {s}, try again when it is done", .{ctx.store_dir});
            ctx.reporter.EXIT_WITH_REPORT(1);
        },
        else => {
            try ctx.reporter.pushError("could not lock the store in {s}: {t}", .{ ctx.store_dir, err });
            ctx.reporter.EXIT_WITH_REPORT(1);
        },
    };
}

/// The store for a command that changes it: a store from an older ii is
/// moved to today's layout first. Commands that only read use openStore.
fn openStoreForWrite(ctx: *Context) !Store {
    try lockStore(ctx);
    var store = try openStore(ctx);
    store.migrate() catch |err| {
        try ctx.reporter.pushError("could not update the store in {s} to this ii's layout: {t}", .{ ctx.store_dir, err });
        ctx.reporter.EXIT_WITH_REPORT(1);
    };
    return store;
}

const Clobber = enum { none, trash, backup };

/// one thing a target installs: the bin, or an entry of its .install list
const Planned = struct {
    /// path under the zig prefix, null for the bin (the build says where that is)
    from: ?[]const u8,
    /// absolute destination
    to: []const u8,
};

/// a built thing ready to go into the store
const Built = struct {
    /// absolute path of what the build made
    source: []const u8,
    install: Store.Install,
};

/// what is at a destination now
const DestState = union(enum) {
    missing,
    /// something ii installed under this name: its hash is in the history
    ours: Io.File.Kind,
    /// anything else, only replaced with --trash or --backup
    foreign: Io.File.Kind,
};

/// Everything `target` installs on this host, the bin first, with every
/// destination resolved to an absolute path.
fn planInstalls(ctx: *Context, target: Target) ![]const Planned {
    const arena = ctx.arena;
    const list = target.config.install.host();
    const planned = try arena.alloc(Planned, 1 + list.len);
    planned[0] = .{ .from = null, .to = try std.fs.path.join(arena, &.{ ctx.bin_dir, target.name }) };
    for (list, planned[1..], 1..) |pair, *plan, index| {
        // loadProject and tagConfig refuse a list that does not pass checkInstallConfig.
        std.debug.assert(destinationProblem(pair[1]) == null);
        const destination = splitDestination(pair[1]);
        const template_dir = try templateDir(ctx, destination.template);
        const to = try std.fs.path.join(arena, &.{ template_dir, destination.rest });
        try checkParentInside(ctx, target.name, template_dir, to);
        // Templates can resolve into each other (a bin dir inside the data
        // dir), which the check on the template text can't see.
        for (planned[0..index]) |earlier| {
            if (Store.pathsOverlap(earlier.to, to)) {
                return fail(ctx, "{s}: .install destinations {s} and {s} overlap", .{ target.name, earlier.to, to });
            }
        }
        plan.* = .{ .from = pair[0], .to = to };
    }
    return planned;
}

/// the absolute, real directory a destination template stands for on this host
fn templateDir(ctx: *Context, template: Template) ![]const u8 {
    const home = util.dirpath.home(ctx.environ_map);
    const dir = switch (template) {
        .bin => return ctx.bin_dir,
        .app => try std.fs.path.join(ctx.arena, &.{ home, "Applications" }),
        .data => if (builtin.os.tag == .macos)
            try std.fs.path.join(ctx.arena, &.{ home, "Library", "Application Support" })
        else
            try util.dirpath.xdgDataHome(ctx.arena, ctx.environ_map),
    };
    const cwd = try std.process.currentPathAlloc(ctx.io, ctx.arena);
    return realpathOrSelf(ctx, try std.fs.path.resolve(ctx.arena, &.{ cwd, dir }));
}

/// Refuse a destination whose existing parent directories lead out of the
/// template dir through a symlink: ii only writes under directories it knows.
fn checkParentInside(ctx: *Context, name: []const u8, template_dir: []const u8, to: []const u8) !void {
    // The nearest ancestor that exists. A path has far fewer parts than the bound.
    var ancestor = std.fs.path.dirname(to) orelse return;
    var steps: usize = 0;
    while (!pathExists(ctx, ancestor) and steps < std.fs.max_path_bytes) : (steps += 1) {
        ancestor = std.fs.path.dirname(ancestor) orelse return;
    }
    const real = try realpathOrSelf(ctx, ancestor);
    if (isInsideOrEqual(real, template_dir)) return;
    // Above the template dir is only fine when the existing ancestor is itself lexically
    // above it (the template dir does not exist yet). A dir under the template dir that
    // resolves above it is a symlink escaping the template dir.
    if (isInsideOrEqual(template_dir, real) and isInsideOrEqual(template_dir, ancestor)) return;
    return fail(ctx, "{s}: {s}: its directory {s} is really {s}, outside {s} (a symlink?)", .{ name, to, ancestor, real, template_dir });
}

/// true when `path` is `dir` or below it
fn isInsideOrEqual(path: []const u8, dir: []const u8) bool {
    if (!std.mem.startsWith(u8, path, dir)) return false;
    return path.len == dir.len or path[dir.len] == '/' or (dir.len > 0 and dir[dir.len - 1] == '/');
}

fn destState(ctx: *Context, store: *Store, installed: ?Store.Installed, to: []const u8) !DestState {
    // Never follow a symlink at the destination: the link itself is what is there.
    const stat = Io.Dir.cwd().statFile(ctx.io, to, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .missing,
        else => return fail(ctx, "could not stat {s}: {t}", .{ to, err }),
    };
    const entry = installed orelse return .{ .foreign = stat.kind };
    const sha256 = switch (stat.kind) {
        .file => store.hashFile(to) catch |err|
            return fail(ctx, "could not read {s}: {t}", .{ to, err }),
        .directory => blk: {
            var bad_path: []const u8 = "";
            break :blk store.hashTree(to, &bad_path) catch |err| switch (err) {
                // ii never installs such a tree, so it is not ours.
                error.TreeNotPlain, error.TreeTooManyFiles, error.TreeTooDeep, error.TreeEmpty => return .{ .foreign = stat.kind },
                error.OutOfMemory => return error.OutOfMemory,
                else => return fail(ctx, "could not read {s}: {t}", .{ to, err }),
            };
        },
        else => return .{ .foreign = stat.kind },
    };
    return if (entry.knows(to, sha256)) .{ .ours = stat.kind } else .{ .foreign = stat.kind };
}

/// refuse something foreign at `to` unless --trash or --backup is set
fn checkForeign(ctx: *Context, name: []const u8, to: []const u8, state: DestState, is_bin: bool) !void {
    switch (state) {
        .missing, .ours => {},
        .foreign => |kind| {
            // A directory where a bin goes is never a stale install, so it is not replaced even with a flag.
            if (is_bin and kind == .directory) return fail(ctx, "{s}: {s} is a directory, not replacing it", .{ name, to });
            if (ctx.clobber() == .none) {
                return fail(ctx, "{s}: {s} exists and ii did not install it there (use --trash or --backup)", .{ name, to });
            }
        },
    }
}

/// Refuse up front what would make installing to `tos` fail: a destination
/// another name installed, or something ii did not install. Reports every
/// problem, not just the first. `tos[0]` is the bin.
fn checkDestinations(ctx: *Context, store: *Store, name: []const u8, tos: []const []const u8) !void {
    const installed: ?Store.Installed = if (store.get(name)) |entry| entry.* else null;
    var failed = false;
    for (tos, 0..) |to, index| {
        if (store.otherOwner(name, to)) |owner| {
            try ctx.reporter.pushError("{s}: {s} is installed by {s}, --undo it there first", .{ name, to, owner });
            failed = true;
            continue;
        }
        const state = destState(ctx, store, installed, to) catch |err| switch (err) {
            error.Failed => {
                failed = true;
                continue;
            },
            else => return err,
        };
        checkForeign(ctx, name, to, state, index == 0) catch |err| switch (err) {
            error.Failed => failed = true,
            else => return err,
        };
    }
    if (failed) return error.Failed;
}

/// refuse up front what would make the install fail: another repo's install,
/// another bin dir, or a destination ii may not write
fn checkInstall(ctx: *Context, project: Project, store: *Store, target: Target) !void {
    const name = target.name;
    if (store.get(name)) |entry| {
        if (entry.current()) |owner| {
            const same_owner = std.mem.eql(u8, owner.repo, project.root) and std.mem.eql(u8, owner.target, target.name);
            if (!same_owner and !ctx.flag_force) {
                return fail(ctx, "{s}: already installed by target {s} in {s} (use --force to replace it)", .{ name, owner.target, owner.repo });
            }
            const bin_dir = std.fs.path.dirname(owner.installs[0].to) orelse "";
            if (!std.mem.eql(u8, bin_dir, ctx.bin_dir)) {
                return fail(ctx, "{s}: installed in {s}, not {s} (--undo it there until it is gone first)", .{ name, bin_dir, ctx.bin_dir });
            }
        }
    }
    const planned = try planInstalls(ctx, target);
    try checkDestinations(ctx, store, name, try plannedDestinations(ctx.arena, planned));
}

fn plannedDestinations(arena: Allocator, planned: []const Planned) ![]const []const u8 {
    const tos = try arena.alloc([]const u8, planned.len);
    for (planned, tos) |plan, *to| to.* = plan.to;
    return tos;
}

fn buildDestinations(arena: Allocator, build: Store.Build) ![]const []const u8 {
    const tos = try arena.alloc([]const u8, build.installs.len);
    for (build.installs, tos) |install, *to| to.* = install.to;
    return tos;
}

/// trash or back up something ii did not install
fn clobberPath(ctx: *Context, name: []const u8, path: []const u8, kind: Io.File.Kind) !void {
    const work_dir = util.WorkDir.cwd(ctx.io, ctx.environ_map);
    switch (ctx.clobber()) {
        .none => return fail(ctx, "{s}: {s} exists and ii did not install it there (use --trash or --backup)", .{ name, path }),
        .trash => {
            const trash_path = work_dir.trash(ctx.arena, path, kind) catch |err|
                return fail(ctx, "{s}: could not trash {s}: {t}", .{ name, path, err });
            try ctx.reporter.pushWarning("trashed {s}: $trash/{s}", .{ path, std.fs.path.basename(trash_path) });
        },
        .backup => {
            const backup_path = try util.fmt(ctx.arena, "{s}.backup~", .{path});
            if (try work_dir.statNoFollow(backup_path)) |backup_stat| {
                const trash_path = work_dir.trash(ctx.arena, backup_path, backup_stat.kind) catch |err|
                    return fail(ctx, "{s}: could not trash {s}: {t}", .{ name, backup_path, err });
                try ctx.reporter.pushWarning("trashed {s}: $trash/{s}", .{ backup_path, std.fs.path.basename(trash_path) });
            }
            work_dir.move(path, backup_path) catch |err|
                return fail(ctx, "{s}: could not move {s} to {s}: {t}", .{ name, path, backup_path, err });
            try ctx.reporter.pushWarning("backup: {s}", .{backup_path});
        },
    }
}

/// Check and hash everything the build made for `target`: the bin at
/// `bin_abs`, then each .install source under the zig prefix. A missing
/// source, a symlink, or a tree over the limits is an error, so a build that
/// did not make what ii.zon lists never becomes a release.
fn hashSources(ctx: *Context, store: *Store, target: Target, bin_abs: []const u8) ![]const Built {
    const arena = ctx.arena;
    const name = target.name;
    const planned = try planInstalls(ctx, target);
    const built = try arena.alloc(Built, planned.len);
    built[0] = .{ .source = bin_abs, .install = .{
        .to = planned[0].to,
        .kind = .file,
        .sha256 = store.hashFile(bin_abs) catch |err|
            return fail(ctx, "{s}: could not read {s}: {t}", .{ name, bin_abs, err }),
    } };
    const prefix = try zigPrefix(ctx, name);
    for (planned[1..], built[1..]) |plan, *item| {
        const from = plan.from.?;
        const source = try std.fs.path.join(arena, &.{ prefix, from });
        const stat = Io.Dir.cwd().statFile(ctx.io, source, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return fail(ctx, "{s}: the build did not make {s}, which .install lists (looked in {s})", .{ name, from, prefix }),
            else => return fail(ctx, "{s}: could not stat {s}: {t}", .{ name, source, err }),
        };
        switch (stat.kind) {
            .file => item.* = .{ .source = source, .install = .{
                .to = plan.to,
                .kind = .file,
                .sha256 = store.hashFile(source) catch |err|
                    return fail(ctx, "{s}: could not read {s}: {t}", .{ name, source, err }),
            } },
            .directory => {
                var bad_path: []const u8 = "";
                const sha256 = store.hashTree(source, &bad_path) catch |err|
                    return treeFail(ctx, name, source, bad_path, err);
                item.* = .{ .source = source, .install = .{ .to = plan.to, .kind = .dir, .sha256 = sha256 } };
            },
            else => return fail(ctx, "{s}: {s} is a {t}, .install takes regular files and directories", .{ name, source, stat.kind }),
        }
    }
    return built;
}

/// report why the tree at `path` can't be installed, returns error.Failed
fn treeFail(ctx: *Context, name: []const u8, path: []const u8, bad_path: []const u8, err: anyerror) (Failed || Allocator.Error) {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.TreeNotPlain => fail(ctx, "{s}: {s}/{s} is not a regular file or directory (a symlink?), ii only installs plain files", .{ name, path, bad_path }),
        error.TreeTooManyFiles => fail(ctx, "{s}: {s} holds more than {d} files", .{ name, path, Store.TREE_FILES_MAX }),
        error.TreeTooDeep => fail(ctx, "{s}: {s}/{s} is more than {d} directories deep", .{ name, path, bad_path, Store.TREE_DEPTH_MAX }),
        error.TreeEmpty => fail(ctx, "{s}: {s} holds no files", .{ name, path }),
        else => fail(ctx, "{s}: could not read {s}: {t}", .{ name, path, err }),
    };
}

/// build the target and keep a copy of everything it installs in the store.
/// touches nothing outside the store.
fn buildIntoStore(ctx: *Context, project: Project, store: *Store, target: Target, stamp: Stamp) !Store.Build {
    const arena = ctx.arena;
    const name = target.name;
    const bin_abs = try buildTarget(ctx, project, target, stamp);
    const built = try hashSources(ctx, store, target, bin_abs);
    const release = target.release.?;

    // The id holds the hash, so a build that is already stored is the same
    // content. With only the bin it is the bin's hash, as it always was.
    const hash = if (built.len == 1) built[0].install.sha256 else blk: {
        var hasher = std.crypto.hash.sha2.Sha256.init(.{});
        for (built) |item| {
            hasher.update(item.install.sha256);
            hasher.update("\n");
        }
        var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
        hasher.final(&digest);
        const hex = std.fmt.bytesToHex(digest, .lower);
        break :blk try arena.dupe(u8, &hex);
    };
    const id = try util.fmt(arena, "{s}-{s}", .{ release.version, hash[0..12] });

    const build_dir = try store.buildDir(name, id);
    if (!pathExists(ctx, build_dir)) {
        // Fill a temp dir and rename it, so a half-copied build is never taken for a stored one.
        const stage_dir = try util.fmt(arena, "{s}.ii-tmp", .{build_dir});
        storeBuilt(ctx, store, built, stage_dir, build_dir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                Io.Dir.cwd().deleteTree(ctx.io, stage_dir) catch {};
                return fail(ctx, "{s}: could not copy the build into the store ({s}): {t}", .{ name, build_dir, err });
            },
        };
    }

    const installs = try arena.alloc(Store.Install, built.len);
    for (built, installs) |item, *install| install.* = item.install;
    return .{
        .id = id,
        .target = target.name,
        .repo = project.root,
        .version = release.version,
        .desc = release.desc,
        .date = release.date,
        .commit = stamp.commit,
        .dirty = stamp.dirty,
        .installs = installs,
    };
}

/// copy each built thing to `<stage_dir>/<index>`, then rename the dir to `build_dir`
fn storeBuilt(ctx: *Context, store: *Store, built: []const Built, stage_dir: []const u8, build_dir: []const u8) !void {
    const cwd = Io.Dir.cwd();
    try cwd.deleteTree(ctx.io, stage_dir);
    try cwd.createDirPath(ctx.io, stage_dir);
    for (built, 0..) |item, index| {
        const stored = try std.fs.path.join(ctx.arena, &.{ stage_dir, try util.fmt(ctx.arena, "{d}", .{index}) });
        switch (item.install.kind) {
            .file => try util.WorkDir.cwd(ctx.io, ctx.environ_map).copyFile(item.source, stored),
            .dir => {
                var bad_path: []const u8 = "";
                try store.copyTree(item.source, stored, &bad_path);
            },
        }
    }
    try cwd.rename(stage_dir, cwd, build_dir, ctx.io);
}

/// Put install number `index` of a stored build at its destination, replacing
/// what is there: ours is replaced, foreign is trashed or backed up first.
/// `known` is the name's record, which decides what counts as ours.
fn placeInstall(ctx: *Context, store: *Store, name: []const u8, build: Store.Build, index: usize, known: Store.Installed) !void {
    const cwd = Io.Dir.cwd();
    const install = build.installs[index];
    const to = install.to;
    const stored = try store.installPath(name, build.id, index);
    if (!pathExists(ctx, stored)) {
        return fail(ctx, "{s}: {s} is missing from the store, not touching {s}", .{ name, stored, to });
    }
    const state = try destState(ctx, store, known, to);
    switch (state) {
        .foreign => |kind| try clobberPath(ctx, name, to, kind),
        .missing => {},
        // A rename can't put a file over a directory or the other way round,
        // so when the kind changed our old one goes first.
        .ours => |kind| {
            const same_kind = (kind == .directory) == (install.kind == .dir);
            if (!same_kind) cwd.deleteTree(ctx.io, to) catch |err|
                return fail(ctx, "{s}: could not remove {s}: {t}", .{ name, to, err });
        },
    }
    switch (install.kind) {
        .file => store.copyAtomic(stored, to) catch |err|
            return fail(ctx, "{s}: could not install {s}: {t}", .{ name, to, err }),
        .dir => {
            // A parked old directory from an interrupted run is only deleted when it is ours.
            const old_path = try store.besidePath(to, ".ii-old");
            if (pathExists(ctx, old_path)) {
                var old_bad_path: []const u8 = "";
                const old_sha256: ?[]const u8 = store.hashTree(old_path, &old_bad_path) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                };
                if (old_sha256 == null or !known.knows(to, old_sha256.?)) {
                    return fail(ctx, "{s}: {s} is left over from an interrupted install and is not something ii installed, move it away first", .{ name, old_path });
                }
                cwd.deleteTree(ctx.io, old_path) catch |err|
                    return fail(ctx, "{s}: could not remove {s}: {t}", .{ name, old_path, err });
            }
            var bad_path: []const u8 = "";
            store.replaceTree(stored, to, &bad_path) catch |err|
                return fail(ctx, "{s}: could not install {s}: {t}", .{ name, to, err });
        },
    }
}

/// The install could not be completed and could not be fully put back. The
/// record has to keep the new build, so everything on disk is still ii's.
const RollbackFailed = error{RollbackFailed};

/// Make what is on disk match `new`: place each of its installs, then remove
/// destinations that builds of this name used and `new` does not. `from` is
/// the build that was on disk. If placing fails, what was already replaced is
/// put back from `from` (error.Failed), and when that fails too the result is
/// error.RollbackFailed. Used by install and by undo.
fn applyBuild(ctx: *Context, store: *Store, name: []const u8, new: Store.Build, from: ?Store.Build, known: Store.Installed) !void {
    var placed: usize = 0;
    for (new.installs, 0..) |_, index| {
        placeInstall(ctx, store, name, new, index, known) catch |err| switch (err) {
            error.Failed => break,
            else => return err,
        };
        placed = index + 1;
    }

    if (placed < new.installs.len) {
        var restored = true;
        for (new.installs[0..placed]) |install| {
            const old_index = if (from) |old| old.indexOf(install.to) else null;
            if (old_index) |index| {
                placeInstall(ctx, store, name, from.?, index, known) catch |err| switch (err) {
                    error.Failed => restored = false,
                    else => return err,
                };
            } else {
                // The run created this one, so it goes away again.
                Io.Dir.cwd().deleteTree(ctx.io, install.to) catch |err| {
                    try ctx.reporter.pushError("{s}: could not remove {s}: {t}", .{ name, install.to, err });
                    restored = false;
                };
            }
        }
        // The failed install itself: when the kind changed, placeInstall removed our old
        // copy before the copy failed, leaving the destination missing. Put the old one back.
        const failed = new.installs[placed];
        if (from) |old| {
            if (old.indexOf(failed.to)) |index| {
                if (!pathExists(ctx, failed.to)) {
                    placeInstall(ctx, store, name, old, index, known) catch |err| switch (err) {
                        error.Failed => restored = false,
                        else => return err,
                    };
                }
            }
        }
        if (restored) return error.Failed;
        try ctx.reporter.pushError("{s}: the install failed and could not be fully put back, {s} is recorded as installed so ii still knows these files; run the same command or --undo again", .{ name, new.id });
        return error.RollbackFailed;
    }

    // Dropped destinations: looked up in the whole history, so one left behind
    // by an interrupted run is still cleaned up by the next.
    for (known.history) |build| {
        for (build.installs) |install| {
            // Overlap, not equality: a path inside or around a new destination (or the
            // same one in another letter case) holds what was just placed.
            if (overlapsInstalls(new, install.to)) continue;
            const state = destState(ctx, store, known, install.to) catch |err| switch (err) {
                // Reported already, the install itself is complete.
                error.Failed => continue,
                else => return err,
            };
            switch (state) {
                .missing => {},
                .ours => Io.Dir.cwd().deleteTree(ctx.io, install.to) catch |err| {
                    try ctx.reporter.pushWarning("{s}: could not remove {s}, which is no longer installed: {t}", .{ name, install.to, err });
                },
                .foreign => {
                    // Only worth a word for what was on disk until now, not for every older build.
                    const was_current = if (from) |old| old.indexOf(install.to) != null else false;
                    if (was_current) try ctx.reporter.pushWarning("{s}: {s} is no longer installed but was changed outside ii, left in place", .{ name, install.to });
                },
            }
        }
    }
}

/// true when `path` is, contains, or is inside one of the build's destinations
fn overlapsInstalls(build: Store.Build, path: []const u8) bool {
    for (build.installs) |install| {
        if (Store.pathsOverlap(install.to, path)) return true;
    }
    return false;
}

/// copy a stored build to its destinations and record it in installed.zon
fn installBuild(ctx: *Context, store: *Store, name: []const u8, build: Store.Build) !void {
    const arena = ctx.arena;
    const previous: ?Store.Installed = if (store.get(name)) |entry| entry.* else null;

    // Look again right before writing: the build took a while, and with
    // --install the list came from the tag, not from what was checked up front.
    try checkDestinations(ctx, store, name, try buildDestinations(arena, build));

    // record the install before touching any destination: if the record can't
    // be saved nothing has changed, and from here on both the old and the new
    // content are ones ii knows, whatever happens
    var history: std.ArrayList(Store.Build) = .empty;
    if (previous) |entry| try history.appendSlice(arena, entry.history);
    const from: ?Store.Build = if (history.items.len > 0) history.items[history.items.len - 1] else null;
    // The owner counts too: --force with an identical build must still take the name over,
    // or a repo that was moved stays locked out of its own install.
    const same_as_current = if (from) |current|
        std.mem.eql(u8, current.id, build.id) and
            std.mem.eql(u8, current.repo, build.repo) and
            std.mem.eql(u8, current.target, build.target) and
            current.sameDestinations(build)
    else
        false;
    if (!same_as_current) try history.append(arena, build);
    try store.put(.{ .name = name, .history = history.items });
    try saveStore(ctx, store);

    applyBuild(ctx, store, name, build, from, store.get(name).?.*) catch |err| switch (err) {
        error.Failed => {
            // every destination is as it was, so put the record back
            if (previous) |entry| try store.put(entry) else store.remove(name);
            saveStore(ctx, store) catch {};
            return error.Failed;
        },
        error.RollbackFailed => return error.Failed,
        else => return err,
    };

    // Only now drop old builds: until here a rollback might have needed them.
    const entry = store.get(name).?;
    entry.history = entry.history[entry.history.len -| Store.keep_builds..];
    try saveStore(ctx, store);
    try pruneBuilds(ctx, store, name);
    if (!ctx.flag_silent) {
        for (build.installs) |install| util.log("{s} (release): installed {s} > {s}", .{ build.target, install.to, build.id });
    }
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
        // A stored build is only the same install when it goes to the same
        // places: its artifacts may hold paths from where it was built for.
        const planned = try planInstalls(ctx, target);
        for (installed.history) |build| {
            const same = std.mem.eql(u8, build.version, release.version) and
                std.mem.eql(u8, build.commit, commit) and
                std.mem.eql(u8, build.repo, project.root) and
                sameAsPlanned(build, planned);
            if (same and pathExists(ctx, try store.buildDir(name, build.id))) {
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
        // The tag's file did not go through loadProject, so its list is checked here.
        const tag_path = try util.fmt(arena, "{s} at {s}", .{ config_file_name, tag });
        if (!try checkLangConfig(ctx, tag_path, config)) return error.Failed;
        if (!try checkInstallConfig(ctx, tag_path, config)) return error.Failed;
        tagged.config = config;
    } else if (!ctx.flag_silent) {
        util.log("{s}: the {s} at {s} can't be read, building with the current one", .{ name, config_file_name, tag });
    }

    const stamp: Stamp = .{ .commit = commit, .dirty = false, .date = release.date };
    var build = try buildIntoStore(ctx, at_tag, store, tagged, stamp);
    build.repo = project.root;
    try installBuild(ctx, store, name, build);
}

fn sameAsPlanned(build: Store.Build, planned: []const Planned) bool {
    if (build.installs.len != planned.len) return false;
    for (build.installs, planned) |install, plan| {
        if (!std.mem.eql(u8, install.to, plan.to)) return false;
    }
    return true;
}

/// the target's config in the ii.zon in `root`, or null when that file is
/// missing, broken, another .spec, or has no such target. A release tag may
/// hold a spec 1 file, which is read with its own shape.
fn tagConfig(ctx: *Context, root: []const u8, name: []const u8) !?TargetConfig {
    const path = try std.fs.path.join(ctx.arena, &.{ root, config_file_name });
    const source = Io.Dir.cwd().readFileAllocOptions(ctx.io, path, ctx.arena, .limited(MAX_CONFIG_BYTES), .of(u8), 0) catch return null;
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const head = std.zon.parse.fromSlice(struct { spec: u32 }, .{
        .gpa = ctx.gpa,
        .arena = ctx.arena,
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => return null,
    };
    if (head.spec == 1) {
        const file = std.zon.parse.fromSlice(ConfigFileV1, .{
            .gpa = ctx.gpa,
            .arena = ctx.arena,
            .source = source,
            .diagnostics = &diagnostics,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseZon => return null,
        };
        for (file.targets) |config| {
            if (!std.mem.eql(u8, config.name, name)) continue;
            return .{
                .name = config.name,
                .lang = config.lang,
                .release = config.release,
                .@"test" = config.@"test",
                .out = config.out,
            };
        }
        return null;
    }
    if (head.spec != config_spec_version) return null;
    const file = std.zon.parse.fromSlice(ConfigFile, .{
        .gpa = ctx.gpa,
        .arena = ctx.arena,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => return null,
    };
    for (file.targets) |config| {
        if (std.mem.eql(u8, config.name, name)) return config;
    }
    return null;
}

/// Remove a temporary worktree, ignoring errors. Never `git worktree prune`: that
/// also drops the user's own worktrees whose dir is missing right now (an unmounted
/// drive), along with their index and detached commits.
fn removeWorktree(ctx: *Context, root: []const u8, worktree: []const u8) void {
    // Forced twice so a leftover that got locked is removed too.
    const argv = [_][]const u8{ "git", "-C", root, "worktree", "remove", "--force", "--force", worktree };
    _ = runCapture(ctx, &argv) catch {};
    Io.Dir.cwd().deleteTree(ctx.io, worktree) catch {};
    // Again: once the dir is gone, this drops the registration the first try could not.
    _ = runCapture(ctx, &argv) catch {};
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
    const history = installed.history;
    if (history.len == 0) {
        store.remove(name);
        try saveStore(ctx, store);
        util.log("{s}: nothing to undo", .{name});
        return;
    }

    const current = history[history.len - 1];
    const remaining = history[0 .. history.len - 1];
    const previous: ?Store.Build = if (remaining.len > 0) remaining[remaining.len - 1] else null;
    const bin_path = current.installs[0].to;

    // Undo goes by the recorded paths, whatever --bin-dir says now. Refuse up
    // front, before anything is touched, what ii may not replace.
    var tos: std.ArrayList([]const u8) = .empty;
    try tos.appendSlice(ctx.arena, try buildDestinations(ctx.arena, current));
    if (previous) |build| {
        for (build.installs) |install| {
            if (current.indexOf(install.to) == null) try tos.append(ctx.arena, install.to);
        }
    }
    var failed = false;
    for (tos.items) |to| {
        const state = destState(ctx, store, installed.*, to) catch |err| switch (err) {
            error.Failed => {
                failed = true;
                continue;
            },
            else => return err,
        };
        checkForeign(ctx, name, to, state, std.mem.eql(u8, to, bin_path)) catch |err| switch (err) {
            error.Failed => failed = true,
            else => return err,
        };
    }
    if (failed) return error.Failed;

    const target_build = previous orelse {
        // the oldest install: remove everything it put there
        for (current.installs) |install| {
            switch (try destState(ctx, store, installed.*, install.to)) {
                .foreign => |kind| try clobberPath(ctx, name, install.to, kind),
                .ours => Io.Dir.cwd().deleteTree(ctx.io, install.to) catch |err|
                    return fail(ctx, "{s}: could not remove {s}: {t}", .{ name, install.to, err }),
                .missing => {},
            }
        }
        store.remove(name);
        try saveStore(ctx, store);
        try pruneBuilds(ctx, store, name);
        if (!ctx.flag_silent) util.log("{s}: removed {s} ({s} was the oldest install)", .{ name, bin_path, current.id });
        return;
    };

    // Make sure the whole previous build is there before touching anything.
    for (target_build.installs, 0..) |_, index| {
        const stored = try store.installPath(name, target_build.id, index);
        if (!pathExists(ctx, stored)) {
            return fail(ctx, "{s}: {s} is missing from the store, not touching {s}", .{ name, stored, bin_path });
        }
    }
    applyBuild(ctx, store, name, target_build, current, installed.*) catch |err| switch (err) {
        // The record was not changed: the current build is still the last entry.
        error.Failed, error.RollbackFailed => return error.Failed,
        else => return err,
    };
    installed.history = remaining;
    try saveStore(ctx, store);
    try pruneBuilds(ctx, store, name);
    if (!ctx.flag_silent) util.log("{s}: {s} > {s}", .{ name, current.id, target_build.id });
}

fn showHistory(ctx: *Context, store: *Store, name: []const u8) !void {
    const installed = store.get(name) orelse return fail(ctx, "{s}: not installed by ii", .{name});
    if (installed.current()) |current| {
        for (current.installs) |install| util.log("{s} > {s}", .{ name, install.to });
    }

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
        // The bin is the name itself, so only what else the build installed is listed.
        const installs: []const Store.Install = if (entry.current()) |build| build.installs[1..] else &.{};
        for (installs) |install| util.log("  {s}  > {s}", .{ padding(name_width, 0), install.to });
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
    /// HEAD before the release commit
    head: []const u8,
    /// the release commit, null until it exists
    commit: ?[]const u8 = null,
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
    var store = try openStoreForWrite(ctx);
    for (targets) |target| {
        checkInstall(ctx, project, &store, target.*) catch |err| switch (err) {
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
        const check_bin = try buildTarget(ctx, project, target, check_stamp);
        // Before anything is committed, make sure the build made what .install lists.
        _ = try hashSources(ctx, store, target, check_bin);
        try testTarget(ctx, project, target, check_stamp);
    }
    // Checked with --no-check too: an earlier target's build gave the tree time to
    // change, and the release commit would take in anything staged since.
    const status = try runCapture(ctx, &.{ "git", "-C", project.root, "status", "--porcelain" }) orelse
        return fail(ctx, "{s}: could not run git status before the release commit, nothing was committed", .{target.name});
    if (status.len != 0) {
        return fail(ctx, "{s}: the build changed files tracked by git, nothing was committed:\n{s}", .{ target.name, status });
    }

    // 2. record the release in ii.re.zon and CHANGELOG.md, commit, and tag
    var original: ReleaseFiles = .{
        .head = try runCapture(ctx, &.{ "git", "-C", project.root, "rev-parse", "HEAD" }) orelse
            return fail(ctx, "{s}: could not read HEAD, nothing was committed", .{target.name}),
        .release = try readFileZ(ctx, project.release_path),
        .changelog = try readFileZ(ctx, project.changelog_path),
    };
    try setRelease(arena, releases, release);
    var content: Io.Writer.Allocating = .init(arena);
    try std.zon.stringify.serialize(ReleaseFile{ .spec = release_spec_version, .releases = releases.items }, .{}, &content.writer);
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
    // A symlinked or differently-cased CHANGELOG.md is written but not staged by the add above.
    if (try runCapture(ctx, &.{ "git", "-C", project.root, "diff", "--quiet" }) == null) {
        try ctx.reporter.pushError("{s}: git add did not stage {s} and {s}, are they symlinks or tracked with other upper/lower case?", .{ target.name, release_file_name, changelog_file_name });
        return rollbackRelease(ctx, project, plan, original, .staged);
    }
    // --cleanup=whitespace keeps "#" lines in the changelog body: git tag strips them by default.
    gitRun(ctx, project.root, &.{ "commit", "-q", "--cleanup=whitespace", "-m", message }) catch |err| switch (err) {
        error.Failed => return rollbackRelease(ctx, project, plan, original, .staged),
        else => return err,
    };
    // Read right after the commit, so a rollback only ever undoes this one.
    original.commit = try runCapture(ctx, &.{ "git", "-C", project.root, "rev-parse", "HEAD" });
    gitRun(ctx, project.root, &.{ "tag", "-a", "--cleanup=whitespace", plan.tag, "-m", message }) catch |err| switch (err) {
        error.Failed => return rollbackRelease(ctx, project, plan, original, .committed),
        else => return err,
    };
    const commit = original.commit orelse {
        try ctx.reporter.pushError("{s}: could not read the release commit", .{target.name});
        return rollbackRelease(ctx, project, plan, original, .tagged);
    };

    // 3. the real build, stamped with the release commit
    const stamp: Stamp = .{ .commit = commit, .dirty = false, .date = date };
    const build = buildIntoStore(ctx, project, store, target, stamp) catch |err| switch (err) {
        error.Failed => return rollbackRelease(ctx, project, plan, original, .tagged),
        else => return err,
    };
    if (!ctx.flag_silent) util.log("{s}: released {s} ({s}), tagged {s}", .{ target.name, release.version, stamp.commitShort(), plan.tag });

    // The tree was clean when the release was committed, so a difference now was saved while
    // the build ran and may be in the binary. Checked before installBuild records the build,
    // or --install would reuse it. Not rolled back: the commit and tag are right.
    if (try editedSince(ctx, project.root, commit, ":/")) {
        return fail(ctx, "{s}: {s} is released but not installed: files changed during the build, so it may not match the tag. Run `ii {s} --install` to build it from the tag", .{ target.name, release.version, target.name });
    }

    // 4. install. the release stands even if this fails
    installBuild(ctx, store, target.name, build) catch |err| switch (err) {
        error.Failed => return fail(ctx, "{s}: {s} is released but not installed, fix the error above and run `ii {s} --install`", .{ target.name, release.version, target.name }),
        else => return err,
    };
}

/// true when `path` is not what `commit` holds, false when there is no commit yet
fn editedSince(ctx: *Context, root: []const u8, commit: ?[]const u8, path: []const u8) !bool {
    const hash = commit orelse return false;
    return try runCapture(ctx, &.{ "git", "-C", root, "diff", "--quiet", hash, "--", path }) == null;
}

/// undo a release commit as far as it got, always returns error.Failed
fn rollbackRelease(ctx: *Context, project: Project, plan: ReleasePlan, original: ReleaseFiles, state: CommitState) !void {
    const name = plan.target.name;
    var ok = true;
    // An edit made since the release commit exists nowhere else, so that file is
    // kept. Compared before the reset below, which takes a new file out of the index.
    const release_edited = try editedSince(ctx, project.root, original.commit, project.release_path);
    const changelog_edited = try editedSince(ctx, project.root, original.commit, project.changelog_path);
    if (@backingInt(state) >= @backingInt(CommitState.tagged)) {
        gitRun(ctx, project.root, &.{ "tag", "-d", plan.tag }) catch |err| switch (err) {
            error.Failed => ok = false,
            else => return err,
        };
    }
    if (@backingInt(state) >= @backingInt(CommitState.committed)) {
        // update-ref only moves HEAD if it still is the release commit: a commit or
        // a checkout made while the build ran must not be undone in its place.
        const commit = original.commit orelse "";
        const moved = commit.len > 0 and
            try runCapture(ctx, &.{ "git", "-C", project.root, "update-ref", "-m", "ii: roll back a release", "HEAD", original.head, commit }) != null;
        if (!moved) {
            try ctx.reporter.pushError("{s}: HEAD changed during the release, so the release commit {s} was left in place, revert or drop it by hand", .{ name, commit });
            return error.Failed;
        }
    }
    if (@backingInt(state) >= @backingInt(CommitState.staged)) {
        // the release started from a clean tree, so anything staged now is
        // ours or a git hook's: unstage all of it
        gitRun(ctx, project.root, &.{ "reset", "-q" }) catch |err| switch (err) {
            error.Failed => ok = false,
            else => return err,
        };
    }
    const restores = [_]struct { path: []const u8, bytes: ?[]const u8, edited: bool }{
        .{ .path = project.release_path, .bytes = original.release, .edited = release_edited },
        .{ .path = project.changelog_path, .bytes = original.changelog, .edited = changelog_edited },
    };
    for (restores) |restore| {
        if (restore.edited) {
            try ctx.reporter.pushWarning("{s}: {s} was edited during the release, left as it is, remove the release's entry by hand", .{ name, restore.path });
            continue;
        }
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
                        if (self.flag_bin_dir == null or self.flag_bin_dir.?.len == 0) try self.reporter.pushError("--bin-dir value missing", .{});
                    },
                    .@"--store-dir" => {
                        self.flag_store_dir = iter.next();
                        if (self.flag_store_dir == null or self.flag_store_dir.?.len == 0) try self.reporter.pushError("--store-dir value missing", .{});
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
