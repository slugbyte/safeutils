const std = @import("std");
const builtin = @import("builtin");
const util = @import("util");
const build_option = @import("build_option");

const Allocator = std.mem.Allocator;
const ArgIterator = util.ArgIterator;
const FlagParser = util.FlagParser;
const FlagIterator = util.FlagIterator;
const Reporter = util.Reporter;
const WorkDir = util.WorkDir;

const MAX_CAPTURE_BYTES: usize = 256 * 1024;

pub const help_msg =
    \\Usage: repo-open (--flags)
    \\  Open this repository on the forge remote, or print the URL.
    \\  Supports github.com, gitlab.com, and codeberg.org remotes.
    \\
    \\  -r --remote   remote     remote name (default: origin, fallback first supported)
    \\  -b --branch   branch     open branch URL
    \\  -c --commit   commit     open commit URL
    \\  -p --print               print URL only, do not open browser
    \\
    \\  -v --version             print this version
    \\  -h --help                print this help
;

const RepoKind = enum {
    jj,
    git,
};

const Provider = enum {
    github,
    gitlab,
    codeberg,
};

const RemoteEntry = struct {
    name: []const u8,
    url: []const u8,
};

const RepoRemote = struct {
    name: []const u8,
    url: []const u8,
    host: []const u8,
    repo_path: []const u8,
    provider: Provider,
};

const CommandResult = struct {
    stdout: []const u8,
    stderr: []const u8,
    exit_code: ?u8,
};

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
        util.log("repo-open version: {s}", .{build_option.version_line});
        ctx.reporter.EXIT_WITH_REPORT(0);
    }

    if (ctx.positionals.len != 0) {
        try ctx.reporter.pushError("repo-open does not accept positional arguments", .{});
    }

    if (ctx.flag_branch != null and ctx.flag_commit != null) {
        try ctx.reporter.pushError("--branch and --commit cannot be used together", .{});
    }

    if (ctx.reporter.isError()) {
        ctx.reporter.EXIT_WITH_REPORT(1);
    }

    const repo_kind = try detectRepoKind(&ctx);
    const remote = try selectRemote(&ctx, repo_kind);
    const url = try buildTargetUrl(&ctx, repo_kind, remote);

    if (ctx.flag_print) {
        // stdout, so $(repo-open --print) works. Written directly, since exiting does not flush.
        const line = try util.fmt(arena, "{s}\n", .{url});
        try std.Io.File.stdout().writeStreamingAll(ctx.io, line);
        ctx.reporter.EXIT_WITH_REPORT(0);
    }

    const opener = switch (builtin.os.tag) {
        .linux => "xdg-open",
        .macos => "open",
        else => {
            try ctx.reporter.pushError("opening browser is unsupported on this OS; use --print", .{});
            ctx.reporter.EXIT_WITH_REPORT(1);
        },
    };

    var child = util.exec.spawn(ctx.io, .{
        .args = &.{ opener, url },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    }) catch |err| {
        try ctx.reporter.pushError("failed to start opener '{s}': {t}", .{ opener, err });
        ctx.reporter.EXIT_WITH_REPORT(2);
    };

    switch (try child.wait(ctx.io)) {
        .exited => |code| {
            if (code != 0) {
                try ctx.reporter.pushError("opener '{s}' exited with status {d}", .{ opener, code });
                ctx.reporter.EXIT_WITH_REPORT(2);
            }
        },
        else => {
            try ctx.reporter.pushError("opener '{s}' terminated unexpectedly", .{opener});
            ctx.reporter.EXIT_WITH_REPORT(2);
        },
    }

    ctx.reporter.EXIT_WITH_REPORT(0);
}

/// Bounds the parent walk so a pathological cwd cannot spin forever.
const MAX_PARENT_DEPTH: usize = 4096;

/// Walk from cwd up to the filesystem root so repo-open works from any subdirectory.
/// The nearest marker wins, which matches how git and jj resolve nested repositories.
fn detectRepoKind(ctx: *Context) !RepoKind {
    var path_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var dir_path: ?[]const u8 = try ctx.cwd.realpathDir(&path_buffer);
    var depth: usize = 0;
    while (dir_path) |current| : (depth += 1) {
        if (depth >= MAX_PARENT_DEPTH) break;
        const jj_path = try std.fs.path.join(ctx.arena, &.{ current, ".jj" });
        if (try ctx.cwd.statNoFollow(jj_path) != null) return .jj;
        const git_path = try std.fs.path.join(ctx.arena, &.{ current, ".git" });
        if (try ctx.cwd.statNoFollow(git_path) != null) return .git;
        dir_path = std.fs.path.dirname(current);
    }
    try ctx.reporter.pushError("not inside a jj or git repository", .{});
    ctx.reporter.EXIT_WITH_REPORT(1);
}

fn selectRemote(ctx: *Context, repo_kind: RepoKind) !RepoRemote {
    const remotes = try listRemotes(ctx, repo_kind);
    if (remotes.len == 0) {
        try ctx.reporter.pushError("no remotes found", .{});
        ctx.reporter.EXIT_WITH_REPORT(1);
    }

    if (ctx.flag_remote) |remote_name| {
        for (remotes) |remote| {
            if (std.mem.eql(u8, remote.name, remote_name)) {
                return try parseSelectedRemote(ctx, remote);
            }
        }
        try ctx.reporter.pushError("remote not found: {s}", .{remote_name});
        ctx.reporter.EXIT_WITH_REPORT(1);
    }

    for (remotes) |remote| {
        if (std.mem.eql(u8, remote.name, "origin")) {
            return try parseSelectedRemote(ctx, remote);
        }
    }

    for (remotes) |remote| {
        if (parseRemoteUrl(remote.url)) |parsed| {
            return .{
                .name = remote.name,
                .url = remote.url,
                .host = parsed.host,
                .repo_path = parsed.repo_path,
                .provider = parsed.provider,
            };
        } else |_| {
            continue;
        }
    }

    try ctx.reporter.pushError("no remotes use a supported host (github.com, gitlab.com, codeberg.org)", .{});
    ctx.reporter.EXIT_WITH_REPORT(1);
}

fn parseSelectedRemote(ctx: *Context, remote: RemoteEntry) !RepoRemote {
    const parsed = parseRemoteUrl(remote.url) catch |err| switch (err) {
        error.UnsupportedRemoteHost => {
            // Redact userinfo because https remotes often embed access tokens.
            try ctx.reporter.pushError("unsupported remote host for '{s}': {s}", .{ remote.name, try redactUserinfo(ctx.arena, remote.url) });
            ctx.reporter.EXIT_WITH_REPORT(1);
        },
        error.InvalidRemoteUrl => {
            try ctx.reporter.pushError("could not parse remote url for '{s}': {s}", .{ remote.name, try redactUserinfo(ctx.arena, remote.url) });
            ctx.reporter.EXIT_WITH_REPORT(1);
        },
    };

    return .{
        .name = remote.name,
        .url = remote.url,
        .host = parsed.host,
        .repo_path = parsed.repo_path,
        .provider = parsed.provider,
    };
}

/// what `jj git remote list` prints between a remote's fetch url and its push url
const JJ_PUSH_URL_PREFIX = " (push: ";

fn listRemotes(ctx: *Context, repo_kind: RepoKind) ![]RemoteEntry {
    var remote_list = std.ArrayList(RemoteEntry).empty;

    switch (repo_kind) {
        .jj => {
            const result = try runCommandCapture(ctx, &.{ "jj", "git", "remote", "list" });
            if (result.exit_code == null or result.exit_code.? != 0) {
                try ctx.reporter.pushError("failed to list jj remotes", .{});
                ctx.reporter.EXIT_WITH_REPORT(1);
            }

            var line_iter = std.mem.splitScalar(u8, result.stdout, '\n');
            while (line_iter.next()) |line_raw| {
                const line = util.trim(line_raw);
                if (line.len == 0) continue;

                const split_index = std.mem.indexOfScalar(u8, line, ' ') orelse {
                    try ctx.reporter.pushError("could not parse jj remote list entry: {s}", .{line});
                    ctx.reporter.EXIT_WITH_REPORT(1);
                };
                const name = line[0..split_index];
                // jj appends " (push: <url>)" when the push url differs. Keep only the fetch
                // url: the push url may hold a token that must not reach the browser.
                const urls = line[split_index + 1 ..];
                const fetch_end = std.mem.indexOf(u8, urls, JJ_PUSH_URL_PREFIX) orelse urls.len;
                const url = util.trim(urls[0..fetch_end]);
                try remote_list.append(ctx.arena, .{
                    .name = name,
                    .url = url,
                });
            }
        },
        .git => {
            const names_result = try runCommandCapture(ctx, &.{ "git", "remote" });
            if (names_result.exit_code == null or names_result.exit_code.? != 0) {
                try ctx.reporter.pushError("failed to list git remotes", .{});
                ctx.reporter.EXIT_WITH_REPORT(1);
            }

            var line_iter = std.mem.splitScalar(u8, names_result.stdout, '\n');
            while (line_iter.next()) |line_raw| {
                const name = util.trim(line_raw);
                if (name.len == 0) continue;

                const url_result = try runCommandCapture(ctx, &.{ "git", "remote", "get-url", name });
                if (url_result.exit_code == null or url_result.exit_code.? != 0) {
                    try ctx.reporter.pushError("failed to resolve git remote url for: {s}", .{name});
                    ctx.reporter.EXIT_WITH_REPORT(1);
                }
                const url = util.trim(url_result.stdout);
                try remote_list.append(ctx.arena, .{
                    .name = name,
                    .url = url,
                });
            }
        },
    }

    return remote_list.items;
}

fn buildTargetUrl(ctx: *Context, repo_kind: RepoKind, remote: RepoRemote) ![]const u8 {
    const base_url = try util.fmt(ctx.arena, "https://{s}/{s}", .{ remote.host, remote.repo_path });

    if (ctx.flag_branch) |branch| {
        const encoded = try urlEncodePathSegment(ctx.arena, branch);
        return switch (remote.provider) {
            .github => try util.fmt(ctx.arena, "{s}/tree/{s}", .{ base_url, encoded }),
            .gitlab => try util.fmt(ctx.arena, "{s}/-/tree/{s}", .{ base_url, encoded }),
            .codeberg => try util.fmt(ctx.arena, "{s}/src/branch/{s}", .{ base_url, encoded }),
        };
    }

    if (ctx.flag_commit) |commit| {
        const encoded = try urlEncodePathSegment(ctx.arena, commit);
        return switch (remote.provider) {
            .github => try util.fmt(ctx.arena, "{s}/commit/{s}", .{ base_url, encoded }),
            .gitlab => try util.fmt(ctx.arena, "{s}/-/commit/{s}", .{ base_url, encoded }),
            .codeberg => try util.fmt(ctx.arena, "{s}/commit/{s}", .{ base_url, encoded }),
        };
    }

    if (repo_kind == .jj) {
        return base_url;
    }

    if (try currentGitBranch(ctx)) |branch| {
        const encoded = try urlEncodePathSegment(ctx.arena, branch);
        return switch (remote.provider) {
            .github => try util.fmt(ctx.arena, "{s}/tree/{s}", .{ base_url, encoded }),
            .gitlab => try util.fmt(ctx.arena, "{s}/-/tree/{s}", .{ base_url, encoded }),
            .codeberg => try util.fmt(ctx.arena, "{s}/src/branch/{s}", .{ base_url, encoded }),
        };
    }

    if (try currentGitCommit(ctx)) |commit| {
        const encoded = try urlEncodePathSegment(ctx.arena, commit);
        return switch (remote.provider) {
            .github => try util.fmt(ctx.arena, "{s}/commit/{s}", .{ base_url, encoded }),
            .gitlab => try util.fmt(ctx.arena, "{s}/-/commit/{s}", .{ base_url, encoded }),
            .codeberg => try util.fmt(ctx.arena, "{s}/commit/{s}", .{ base_url, encoded }),
        };
    }

    return base_url;
}

fn currentGitBranch(ctx: *Context) !?[]const u8 {
    const result = try runCommandCapture(ctx, &.{ "git", "symbolic-ref", "--quiet", "--short", "HEAD" });
    if (result.exit_code == null or result.exit_code.? != 0) return null;
    const value = util.trim(result.stdout);
    if (value.len == 0) return null;
    return value;
}

fn currentGitCommit(ctx: *Context) !?[]const u8 {
    const result = try runCommandCapture(ctx, &.{ "git", "rev-parse", "--verify", "HEAD" });
    if (result.exit_code == null or result.exit_code.? != 0) return null;
    const value = util.trim(result.stdout);
    if (value.len == 0) return null;
    return value;
}

fn runCommandCapture(ctx: *Context, args: []const []const u8) !CommandResult {
    const result = std.process.run(ctx.arena, ctx.io, .{
        .argv = args,
        .stdout_limit = .limited(MAX_CAPTURE_BYTES),
        .stderr_limit = .limited(MAX_CAPTURE_BYTES),
    }) catch |err| {
        // Report spawn failures (e.g. jj not installed) as a user-facing error instead of a raw trace.
        try ctx.reporter.pushError("failed to run '{s}': {t}", .{ args[0], err });
        ctx.reporter.EXIT_WITH_REPORT(1);
    };

    const exit_code: ?u8 = switch (result.term) {
        .exited => |code| code,
        else => null,
    };

    return .{
        .stdout = result.stdout,
        .stderr = result.stderr,
        .exit_code = exit_code,
    };
}

const ParsedRemote = struct {
    host: []const u8,
    repo_path: []const u8,
    provider: Provider,
};

fn parseRemoteUrl(url_raw: []const u8) !ParsedRemote {
    const url = util.trim(url_raw);
    var host: []const u8 = undefined;
    var path: []const u8 = undefined;

    if (std.mem.indexOf(u8, url, "://")) |scheme_index| {
        // Any scheme (https, ssh, git, git+ssh, ...) has the same authority/path shape.
        const after_scheme = url[scheme_index + 3 ..];
        const slash_index = std.mem.indexOfScalar(u8, after_scheme, '/') orelse return error.InvalidRemoteUrl;
        host = stripUserinfo(after_scheme[0..slash_index]);
        path = after_scheme[slash_index + 1 ..];
    } else {
        const colon_index = std.mem.indexOfScalar(u8, url, ':') orelse return error.InvalidRemoteUrl;
        host = stripUserinfo(url[0..colon_index]);
        path = url[colon_index + 1 ..];
    }

    const host_clean = trimPort(host);
    var repo_path = std.mem.trimStart(u8, path, "/");
    repo_path = std.mem.trimEnd(u8, repo_path, "/");
    if (std.mem.endsWith(u8, repo_path, ".git")) {
        repo_path = repo_path[0 .. repo_path.len - 4];
    }

    if (host_clean.len == 0 or repo_path.len == 0) {
        return error.InvalidRemoteUrl;
    }

    // Hostnames are case-insensitive, so match ignoring case and emit the canonical lowercase host.
    const provider: Provider = if (std.ascii.eqlIgnoreCase(host_clean, "github.com"))
        .github
    else if (std.ascii.eqlIgnoreCase(host_clean, "gitlab.com"))
        .gitlab
    else if (std.ascii.eqlIgnoreCase(host_clean, "codeberg.org"))
        .codeberg
    else
        return error.UnsupportedRemoteHost;

    return .{
        .host = providerHost(provider),
        .repo_path = repo_path,
        .provider = provider,
    };
}

fn providerHost(provider: Provider) []const u8 {
    return switch (provider) {
        .github => "github.com",
        .gitlab => "gitlab.com",
        .codeberg => "codeberg.org",
    };
}

/// Drop `user@` or `user:token@` from an authority. Use the last '@' because an
/// unescaped password may itself contain '@'.
fn stripUserinfo(authority: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at_index| {
        return authority[at_index + 1 ..];
    }
    return authority;
}

/// Replace the userinfo of a scheme URL with `***` so error messages never print tokens.
fn redactUserinfo(arena: Allocator, url: []const u8) ![]const u8 {
    const scheme_index = std.mem.indexOf(u8, url, "://") orelse return url;
    const authority_start = scheme_index + 3;
    const after_scheme = url[authority_start..];
    const authority_end = std.mem.indexOfScalar(u8, after_scheme, '/') orelse after_scheme.len;
    const at_index = std.mem.lastIndexOfScalar(u8, after_scheme[0..authority_end], '@') orelse return url;
    return try util.fmt(arena, "{s}***{s}", .{ url[0..authority_start], after_scheme[at_index..] });
}

fn trimPort(host: []const u8) []const u8 {
    if (std.mem.indexOfScalar(u8, host, ':')) |index| {
        return host[0..index];
    }
    return host;
}

fn isUnreservedByte(char: u8) bool {
    if (std.ascii.isAlphanumeric(char)) return true;
    return switch (char) {
        '-', '.', '_', '~' => true,
        else => false,
    };
}

fn urlEncodePathSegment(arena: Allocator, value: []const u8) ![]const u8 {
    var result: std.Io.Writer.Allocating = .init(arena);
    for (value) |char| {
        if (isUnreservedByte(char)) {
            try result.writer.writeByte(char);
        } else {
            try result.writer.print("%{X:0>2}", .{char});
        }
    }
    return result.written();
}

const Context = struct {
    arena: Allocator,
    io: std.Io,
    reporter: Reporter,
    cwd: WorkDir,

    args: ArgIterator = undefined,
    positionals: [][:0]const u8 = undefined,
    flag_help: bool = false,
    flag_version: bool = false,
    flag_print: bool = false,
    flag_remote: ?[:0]const u8 = null,
    flag_branch: ?[:0]const u8 = null,
    flag_commit: ?[:0]const u8 = null,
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
        @"--print",
        p,
        @"--remote",
        r,
        @"--branch",
        b,
        @"--commit",
        c,
    };

    fn init(arena: Allocator, process: std.process.Init) !Context {
        var result: Context = .{
            .arena = arena,
            .io = process.io,
            .reporter = Reporter.init(arena),
            .cwd = WorkDir.cwd(process.io, process.environ_map),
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
                    .p, .@"--print" => self.flag_print = true,
                    .r, .@"--remote" => {
                        self.flag_remote = iter.next();
                        if (self.flag_remote == null) {
                            try self.reporter.pushError("--remote value missing", .{});
                        }
                    },
                    .b, .@"--branch" => {
                        self.flag_branch = iter.next();
                        if (self.flag_branch == null) {
                            try self.reporter.pushError("--branch value missing", .{});
                        }
                    },
                    .c, .@"--commit" => {
                        self.flag_commit = iter.next();
                        if (self.flag_commit == null) {
                            try self.reporter.pushError("--commit value missing", .{});
                        }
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

test "TEST: parseRemoteUrl strips https userinfo and tokens" {
    const parsed = try parseRemoteUrl("https://user:tok@en@github.com/a/b.git");
    try t.expectEqualStrings("github.com", parsed.host);
    try t.expectEqualStrings("a/b", parsed.repo_path);
    const parsed_user = try parseRemoteUrl("https://user@gitlab.com/g/sub/p");
    try t.expectEqual(Provider.gitlab, parsed_user.provider);
    try t.expectEqualStrings("g/sub/p", parsed_user.repo_path);
}

test "TEST: parseRemoteUrl accepts other schemes and mixed-case hosts" {
    const git_scheme = try parseRemoteUrl("git://github.com/a/b.git");
    try t.expectEqual(Provider.github, git_scheme.provider);
    const git_ssh = try parseRemoteUrl("git+ssh://git@codeberg.org:22/a/b");
    try t.expectEqual(Provider.codeberg, git_ssh.provider);
    try t.expectEqualStrings("a/b", git_ssh.repo_path);
    const scp_upper = try parseRemoteUrl("git@GitHub.com:a/b.git");
    try t.expectEqualStrings("github.com", scp_upper.host);
}

test "TEST: redactUserinfo hides credentials only when present" {
    const redacted = try redactUserinfo(t.allocator, "https://user:tok@bitbucket.org/a/b");
    defer t.allocator.free(redacted);
    try t.expectEqualStrings("https://***@bitbucket.org/a/b", redacted);
    const plain = try redactUserinfo(t.allocator, "git@bitbucket.org:a/b");
    try t.expectEqualStrings("git@bitbucket.org:a/b", plain);
}
