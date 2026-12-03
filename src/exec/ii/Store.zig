//! The ii install history: every installed build is kept so `--undo` can go back.
//!
//! <dir>/installed.zon             what ii installed, an `InstalledFile`
//! <dir>/builds/<name>/<id>        a copy of each installed build
//!
//! `<bin dir>/<name>` is a plain copy of a build. ii knows a file there is its
//! own when its sha256 is in that name's history, anything else is left alone
//! unless --trash or --backup says otherwise.
//!
//! `name` is the name in the bin dir: the target name, or `<name>-dev`.
const std = @import("std");
const util = @import("util");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

const Store = @This();

pub const installed_file_name = "installed.zon";
/// builds kept per name, older ones are dropped from the history and deleted
pub const keep_builds = 5;
/// the file format version of installed.zon
pub const spec_version: u32 = 1;

/// installed.zon
const InstalledFile = struct {
    spec: u32,
    installed: []const Installed,
};
const MAX_FILE_BYTES: usize = 4 * 1024 * 1024;

/// one build that was installed
pub const Build = struct {
    /// `<version>-<sha256 prefix>` or `dev-<sha256 prefix>`
    id: []const u8,
    /// hex sha256 of the binary
    sha256: []const u8,
    variant: []const u8,
    /// the target and the absolute dir holding the ii.zon it was built from
    target: []const u8,
    repo: []const u8,
    version: []const u8,
    desc: []const u8,
    date: []const u8,
    commit: []const u8,
    dirty: bool,
};

/// one entry of installed.zon: everything installed as `<bin_dir>/<name>`
pub const Installed = struct {
    name: []const u8,
    bin_dir: []const u8,
    /// oldest first, the last one is what `<bin_dir>/<name>` should be
    history: []const Build,

    pub fn current(self: Installed) ?Build {
        return if (self.history.len == 0) null else self.history[self.history.len - 1];
    }

    /// true when `sha256` is a build ii installed under this name
    pub fn knows(self: Installed, sha256: []const u8) bool {
        for (self.history) |build| {
            if (std.mem.eql(u8, build.sha256, sha256)) return true;
        }
        return false;
    }
};

arena: Allocator,
gpa: Allocator,
io: Io,
/// absolute
dir: []const u8,
entries: std.ArrayList(Installed),

/// error.StoreCorrupt sets `error_message`
pub fn load(arena: Allocator, gpa: Allocator, io: Io, dir: []const u8, error_message: *[]const u8) !Store {
    var store: Store = .{
        .arena = arena,
        .gpa = gpa,
        .io = io,
        .dir = dir,
        .entries = .empty,
    };
    const path = try store.installedPath();
    const source = Io.Dir.cwd().readFileAllocOptions(io, path, arena, .limited(MAX_FILE_BYTES), .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound => return store,
        else => return err,
    };
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    if (std.zon.parse.fromSlice(struct { spec: u32 }, .{
        .gpa = gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    })) |head| {
        if (head.spec != spec_version) {
            error_message.* = try std.fmt.allocPrint(arena, "{s}: .spec = {d}, this ii reads .spec = {d}", .{ path, head.spec, spec_version });
            return error.StoreCorrupt;
        }
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {},
    }
    const file = std.zon.parse.fromSlice(InstalledFile, .{
        .gpa = gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            error_message.* = try std.fmt.allocPrint(arena, "{f}", .{diagnostics.fmt(path)});
            return error.StoreCorrupt;
        },
    };
    try store.entries.appendSlice(arena, file.installed);
    return store;
}

pub fn save(self: *Store) !void {
    try Io.Dir.cwd().createDirPath(self.io, self.dir);
    var out: Io.Writer.Allocating = .init(self.arena);
    try std.zon.stringify.serialize(InstalledFile{ .spec = spec_version, .installed = self.entries.items }, .{}, &out.writer);
    try out.writer.writeByte('\n');
    try writeFileAtomic(self.io, try self.installedPath(), out.written());
}

pub fn installedPath(self: Store) ![]const u8 {
    return std.fs.path.join(self.arena, &.{ self.dir, installed_file_name });
}

pub fn get(self: *Store, name: []const u8) ?*Installed {
    for (self.entries.items) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

pub fn put(self: *Store, value: Installed) !void {
    if (self.get(value.name)) |existing| {
        existing.* = value;
    } else {
        try self.entries.append(self.arena, value);
    }
}

pub fn remove(self: *Store, name: []const u8) void {
    for (self.entries.items, 0..) |entry, i| {
        if (std.mem.eql(u8, entry.name, name)) {
            _ = self.entries.orderedRemove(i);
            return;
        }
    }
}

/// where a build's binary is kept
pub fn buildPath(self: Store, name: []const u8, id: []const u8) ![]const u8 {
    return std.fs.path.join(self.arena, &.{ self.dir, "builds", name, id });
}

/// delete the stored builds of `name` that are not in its history
pub fn pruneBuilds(self: *Store, name: []const u8) !void {
    const dir_path = try std.fs.path.join(self.arena, &.{ self.dir, "builds", name });
    var dir = Io.Dir.cwd().openDir(self.io, dir_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(self.io);
    const history: []const Build = if (self.get(name)) |entry| entry.history else &.{};

    var stale: std.ArrayList([]const u8) = .empty;
    var iter = dir.iterate();
    while (try iter.next(self.io)) |entry| {
        const kept = for (history) |build| {
            if (std.mem.eql(u8, build.id, entry.name)) break true;
        } else false;
        if (!kept) try stale.append(self.arena, try self.arena.dupe(u8, entry.name));
    }
    for (stale.items) |id| try dir.deleteTree(self.io, id);
}

/// hex sha256 of a file
pub fn hashFile(self: Store, path: []const u8) ![]const u8 {
    const work_dir = util.WorkDir.cwd(self.io, undefined);
    var digest: [Sha256.digest_length]u8 = undefined;
    try work_dir.hashFilepathSha256(path, &digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return self.arena.dupe(u8, &hex);
}

/// copy `src` over `dest` through a temp file in dest's dir and a rename, so
/// `dest` is never half written and a running old binary is left alone
pub fn copyAtomic(self: Store, src: []const u8, dest: []const u8) !void {
    const dir = std.fs.path.dirname(dest) orelse ".";
    try Io.Dir.cwd().createDirPath(self.io, dir);
    const tmp_path = try std.fs.path.join(self.arena, &.{
        dir,
        try std.fmt.allocPrint(self.arena, ".{s}.ii-tmp", .{std.fs.path.basename(dest)}),
    });
    Io.Dir.cwd().deleteFile(self.io, tmp_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    try Io.Dir.copyFile(Io.Dir.cwd(), src, Io.Dir.cwd(), tmp_path, self.io, .{});
    errdefer Io.Dir.cwd().deleteFile(self.io, tmp_path) catch {};
    try Io.Dir.cwd().rename(tmp_path, Io.Dir.cwd(), dest, self.io);
}

fn writeFileAtomic(io: Io, path: []const u8, data: []const u8) !void {
    var tmp_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = try std.fmt.bufPrint(&tmp_buffer, "{s}.tmp", .{path});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_path, .data = data });
    try Io.Dir.cwd().rename(tmp_path, Io.Dir.cwd(), path, io);
}
