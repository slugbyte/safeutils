//! The ii version store: every installed build is kept so `--undo` can go back.
//!
//! <dir>/installed.zon           install history per installed name
//! <dir>/<key>/<id>/<key>        a build (or an adopted original file)
//! <dir>/<key>/<id>/meta.zon     what that build is
//! <bin_dir>/<key> -> <dir>/<key>/<id>/<key>
//!
//! `key` is the name in the bin dir: the target's bin, or `<bin>-dev`.
const std = @import("std");
const util = @import("util");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const zon_map = util.zon_map;

const Store = @This();

pub const installed_file_name = "installed.zon";
pub const meta_file_name = "meta.zon";
pub const adopted_prefix = "adopted-";
const MAX_FILE_BYTES: usize = 4 * 1024 * 1024;

/// stored next to each build as meta.zon
pub const Meta = struct {
    kind: Kind,
    target: []const u8 = "",
    repo: []const u8 = "",
    variant: []const u8 = "",
    version: []const u8 = "",
    desc: []const u8 = "",
    date: []const u8 = "",
    commit: []const u8 = "",
    dirty: bool = false,
    /// adopted only: where the original file was
    original_path: []const u8 = "",

    pub const Kind = enum { build, adopted };
};

/// one entry of installed.zon
pub const Installed = struct {
    target: []const u8,
    /// absolute dir holding the ii.zon it was built from
    repo: []const u8,
    bin_dir: []const u8,
    /// store ids, oldest first, last is what the bin dir points at
    history: []const []const u8,
};

pub const Entry = zon_map.Entry(Installed);

arena: Allocator,
gpa: Allocator,
io: Io,
/// absolute
dir: []const u8,
entries: std.ArrayList(Entry),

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
    const entries = zon_map.parse(Installed, .{
        .gpa = gpa,
        .arena = arena,
        .source = source,
        .path = path,
        .error_message = error_message,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => return error.StoreCorrupt,
    };
    try store.entries.appendSlice(arena, entries);
    return store;
}

pub fn save(self: *Store) !void {
    try Io.Dir.cwd().createDirPath(self.io, self.dir);
    var out: Io.Writer.Allocating = .init(self.arena);
    try zon_map.serialize(Installed, self.entries.items, &out.writer);
    try writeFileAtomic(self.io, try self.installedPath(), out.written());
}

pub fn installedPath(self: Store) ![]const u8 {
    return std.fs.path.join(self.arena, &.{ self.dir, installed_file_name });
}

pub fn get(self: *Store, key: []const u8) ?*Installed {
    for (self.entries.items) |*entry| {
        if (std.mem.eql(u8, entry.name, key)) return &entry.value;
    }
    return null;
}

pub fn put(self: *Store, key: []const u8, value: Installed) !void {
    if (self.get(key)) |existing| {
        existing.* = value;
    } else {
        try self.entries.append(self.arena, .{ .name = key, .value = value });
    }
}

pub fn remove(self: *Store, key: []const u8) void {
    for (self.entries.items, 0..) |entry, i| {
        if (std.mem.eql(u8, entry.name, key)) {
            _ = self.entries.orderedRemove(i);
            return;
        }
    }
}

pub fn keyDir(self: Store, key: []const u8) ![]const u8 {
    return std.fs.path.join(self.arena, &.{ self.dir, key });
}

pub fn versionDir(self: Store, key: []const u8, id: []const u8) ![]const u8 {
    return std.fs.path.join(self.arena, &.{ self.dir, key, id });
}

pub fn versionBin(self: Store, key: []const u8, id: []const u8) ![]const u8 {
    return std.fs.path.join(self.arena, &.{ self.dir, key, id, key });
}

/// null if missing or unreadable
pub fn readMeta(self: Store, key: []const u8, id: []const u8) ?Meta {
    const path = std.fs.path.join(self.arena, &.{ self.dir, key, id, meta_file_name }) catch return null;
    const source = Io.Dir.cwd().readFileAllocOptions(self.io, path, self.arena, .limited(MAX_FILE_BYTES), .of(u8), 0) catch return null;
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(Meta, .{
        .gpa = self.gpa,
        .arena = self.arena,
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    }) catch null;
}

pub fn writeMeta(self: Store, key: []const u8, id: []const u8, meta: Meta) !void {
    const path = try std.fs.path.join(self.arena, &.{ self.dir, key, id, meta_file_name });
    var out: Io.Writer.Allocating = .init(self.arena);
    try std.zon.stringify.serialize(meta, .{}, &out.writer);
    try out.writer.writeByte('\n');
    try writeFileAtomic(self.io, path, out.written());
}

pub fn exists(self: Store, path: []const u8) bool {
    _ = Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false }) catch return false;
    return true;
}

/// true when `path` is a symlink into this store's dir for `key`
pub fn isManagedLink(self: Store, path: []const u8, key: []const u8) !bool {
    const stat = Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return false,
        else => return err,
    };
    if (stat.kind != .sym_link) return false;
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const len = try Io.Dir.cwd().readLink(self.io, path, &buffer);
    const key_dir = try self.keyDir(key);
    const link = buffer[0..len];
    return std.mem.startsWith(u8, link, key_dir) and link.len > key_dir.len and link[key_dir.len] == '/';
}

/// point `link_path` at `target` by renaming a new symlink over it, so the
/// name is never missing and a running old binary is left alone
pub fn swapLink(self: Store, link_path: []const u8, target: []const u8) !void {
    const dir = std.fs.path.dirname(link_path) orelse ".";
    const tmp_path = try std.fs.path.join(self.arena, &.{
        dir,
        try std.fmt.allocPrint(self.arena, ".{s}.ii-tmp", .{std.fs.path.basename(link_path)}),
    });
    Io.Dir.cwd().deleteFile(self.io, tmp_path) catch |err| switch (err) {
        error.FileNotFound => {},
        else => return err,
    };
    try Io.Dir.cwd().symLink(self.io, target, tmp_path, .{});
    errdefer Io.Dir.cwd().deleteFile(self.io, tmp_path) catch {};
    try Io.Dir.cwd().rename(tmp_path, Io.Dir.cwd(), link_path, self.io);
}

fn writeFileAtomic(io: Io, path: []const u8, data: []const u8) !void {
    var tmp_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = try std.fmt.bufPrint(&tmp_buffer, "{s}.tmp", .{path});
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = tmp_path, .data = data });
    try Io.Dir.cwd().rename(tmp_path, Io.Dir.cwd(), path, io);
}
