//! The ii install history: every installed build is kept so `--undo` can go back.
//!
//! <dir>/installed.zon                what ii installed, an `InstalledFile`
//! <dir>/builds/<name>/<id>/<n>       install number n of a build: a file or a tree
//!
//! A build installs one or more things: `installs[0]` is always the bin, the
//! rest come from the target's `.install` list. Every destination is a plain
//! copy. ii knows a file or directory is its own when its hash is recorded for
//! that path in the name's history, anything else is left alone unless --trash
//! or --backup says otherwise.
//!
//! installed.zon is the source of truth. `builds/` is owned by it: a stored
//! build is deleted when its history entry is dropped (pruneBuilds).
const std = @import("std");
const util = @import("util");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

const Store = @This();

arena: Allocator,
gpa: Allocator,
io: Io,
/// absolute
dir: []const u8,
entries: std.ArrayList(Installed),
/// True when installed.zon was read as spec 1: the stored builds are still
/// single files and have to be moved by `migrate` before anything is written.
needs_migration: bool,

pub const installed_file_name = "installed.zon";
/// builds kept per name, older ones are dropped from the history and deleted
pub const keep_builds = 5;
/// the file format version of installed.zon
pub const spec_version: u32 = 2;
/// The most files one installed directory may hold. Bounds every tree walk.
pub const TREE_FILES_MAX: usize = 4096;
/// The deepest a file may sit inside an installed directory.
pub const TREE_DEPTH_MAX: usize = 32;

const MAX_FILE_BYTES: usize = 4 * 1024 * 1024;

/// installed.zon
const InstalledFile = struct {
    spec: u32,
    installed: []const Installed,
};

pub const InstallKind = enum { file, dir };

/// one thing a build put on disk
pub const Install = struct {
    /// absolute destination path
    to: []const u8,
    kind: InstallKind,
    /// hex sha256: of the contents for a file, of the tree for a dir (see hashTree)
    sha256: []const u8,
};

/// one build that was installed
pub const Build = struct {
    /// `<version>-<hash prefix>`, only ever compared for equality
    id: []const u8,
    /// the target and the absolute dir holding the ii.zon it was built from
    target: []const u8,
    repo: []const u8,
    version: []const u8,
    desc: []const u8,
    date: []const u8,
    commit: []const u8,
    dirty: bool,
    /// what the build installed, the bin first
    installs: []const Install,

    /// the index of the install that goes to `to`
    pub fn indexOf(self: Build, to: []const u8) ?usize {
        for (self.installs, 0..) |install, index| {
            if (std.mem.eql(u8, install.to, to)) return index;
        }
        return null;
    }

    /// true when both builds install to the same paths, in the same order
    pub fn sameDestinations(self: Build, other: Build) bool {
        if (self.installs.len != other.installs.len) return false;
        for (self.installs, other.installs) |a, b| {
            if (!std.mem.eql(u8, a.to, b.to)) return false;
        }
        return true;
    }
};

/// one entry of installed.zon: everything installed under `name`
pub const Installed = struct {
    name: []const u8,
    /// oldest first, the last one is what is on disk
    history: []const Build,

    pub fn current(self: Installed) ?Build {
        return if (self.history.len == 0) null else self.history[self.history.len - 1];
    }

    /// true when `sha256` is recorded for the destination `to` by any build of this name
    pub fn knows(self: Installed, to: []const u8, sha256: []const u8) bool {
        for (self.history) |build| {
            for (build.installs) |install| {
                if (std.mem.eql(u8, install.to, to) and std.mem.eql(u8, install.sha256, sha256)) return true;
            }
        }
        return false;
    }
};

/// installed.zon as it was with .spec = 1: one file per build, in `bin_dir`
const InstalledFileV1 = struct {
    spec: u32,
    installed: []const InstalledV1,
};

const InstalledV1 = struct {
    name: []const u8,
    bin_dir: []const u8,
    history: []const BuildV1,
};

const BuildV1 = struct {
    id: []const u8,
    sha256: []const u8,
    variant: []const u8,
    target: []const u8,
    repo: []const u8,
    version: []const u8,
    desc: []const u8,
    date: []const u8,
    commit: []const u8,
    dirty: bool,
};

/// one regular file inside a tree
pub const TreeFile = struct {
    /// relative to the tree root, with `/` separators
    path: []const u8,
    /// any exec bit is set
    exec: bool,
};

pub const TreeError = error{
    /// a symlink or special file, ii only installs plain files and dirs
    TreeNotPlain,
    TreeTooManyFiles,
    TreeTooDeep,
    TreeEmpty,
};

/// error.StoreCorrupt sets `error_message`. Reading never changes the store,
/// a spec 1 file is converted in memory only (see `migrate`).
pub fn load(arena: Allocator, gpa: Allocator, io: Io, dir: []const u8, error_message: *[]const u8) !Store {
    var store: Store = .{
        .arena = arena,
        .gpa = gpa,
        .io = io,
        .dir = dir,
        .entries = .empty,
        .needs_migration = false,
    };
    const path = try store.installedPath();
    const source = Io.Dir.cwd().readFileAllocOptions(io, path, arena, .limited(MAX_FILE_BYTES), .of(u8), 0) catch |err| switch (err) {
        error.FileNotFound => return store,
        else => return err,
    };
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    var spec: u32 = spec_version;
    if (std.zon.parse.fromSlice(struct { spec: u32 }, .{
        .gpa = gpa,
        .arena = arena,
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    })) |head| {
        if (head.spec != spec_version and head.spec != 1) {
            error_message.* = try std.fmt.allocPrint(arena, "{s}: .spec = {d}, this ii reads .spec = {d}", .{ path, head.spec, spec_version });
            return error.StoreCorrupt;
        }
        spec = head.spec;
    } else |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // The full parse below reports why.
        error.ParseZon => {},
    }

    if (spec == 1) {
        const file = std.zon.parse.fromSlice(InstalledFileV1, .{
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
        for (file.installed) |old| try store.entries.append(arena, try convertV1(arena, old));
        store.needs_migration = true;
        return store;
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
    for (file.installed) |entry| {
        for (entry.history) |build| {
            if (build.installs.len == 0) {
                error_message.* = try std.fmt.allocPrint(arena, "{s}: build {s} of {s} has no installs", .{ path, build.id, entry.name });
                return error.StoreCorrupt;
            }
        }
    }
    try store.entries.appendSlice(arena, file.installed);
    return store;
}

/// A spec 1 entry in today's shape: each build installed one file, the bin.
/// Ids are kept, so a build stays the same build across the migration.
fn convertV1(arena: Allocator, old: InstalledV1) !Installed {
    const history = try arena.alloc(Build, old.history.len);
    for (old.history, history) |old_build, *build| {
        const installs = try arena.alloc(Install, 1);
        installs[0] = .{
            .to = try std.fs.path.join(arena, &.{ old.bin_dir, old.name }),
            .kind = .file,
            .sha256 = old_build.sha256,
        };
        build.* = .{
            .id = old_build.id,
            .target = old_build.target,
            .repo = old_build.repo,
            .version = old_build.version,
            .desc = old_build.desc,
            .date = old_build.date,
            .commit = old_build.commit,
            .dirty = old_build.dirty,
            .installs = installs,
        };
    }
    return .{ .name = old.name, .history = history };
}

/// Move a store read as spec 1 to today's layout, then write installed.zon.
/// Call before the first write. Each stored build `builds/<name>/<id>` (a
/// file) becomes `builds/<name>/<id>/0`. Every step is safe to repeat, so a
/// crash halfway is finished by the next run. A missing stored build is
/// skipped: undo already reports one.
pub fn migrate(self: *Store) !void {
    if (!self.needs_migration) return;
    for (self.entries.items) |entry| {
        for (entry.history) |build| {
            const build_dir = try self.buildDir(entry.name, build.id);
            const moving_path = try std.fmt.allocPrint(self.arena, "{s}.ii-migrate", .{build_dir});
            const stat = Io.Dir.cwd().statFile(self.io, build_dir, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            if (stat != null and stat.?.kind == .file) {
                try Io.Dir.cwd().rename(build_dir, Io.Dir.cwd(), moving_path, self.io);
            }
            const moving = Io.Dir.cwd().statFile(self.io, moving_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
                error.FileNotFound => null,
                else => return err,
            };
            if (moving != null) {
                try Io.Dir.cwd().createDirPath(self.io, build_dir);
                try Io.Dir.cwd().rename(moving_path, Io.Dir.cwd(), try self.installPath(entry.name, build.id, 0), self.io);
            }
        }
    }
    self.needs_migration = false;
    try self.save();
}

pub fn save(self: *Store) !void {
    // Writing spec 2 while the stored builds are still spec 1 files would lose them.
    std.debug.assert(!self.needs_migration);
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

/// The name, other than `name`, that has a build installed to `to`, inside it, or around
/// it. Nested destinations count: each install would make the other's directory foreign.
pub fn otherOwner(self: *Store, name: []const u8, to: []const u8) ?[]const u8 {
    for (self.entries.items) |entry| {
        if (std.mem.eql(u8, entry.name, name)) continue;
        for (entry.history) |build| {
            for (build.installs) |install| {
                if (pathsOverlap(install.to, to)) return entry.name;
            }
        }
    }
    return null;
}

/// True when one path is the other or inside it. ASCII case is ignored,
/// because the default macOS volume treats `Foo.app` and `foo.app` as one.
pub fn pathsOverlap(a: []const u8, b: []const u8) bool {
    const short = if (a.len <= b.len) a else b;
    const long = if (a.len <= b.len) b else a;
    if (!std.ascii.startsWithIgnoreCase(long, short)) return false;
    return long.len == short.len or long[short.len] == '/';
}

/// where a build's installs are kept
pub fn buildDir(self: Store, name: []const u8, id: []const u8) ![]const u8 {
    return std.fs.path.join(self.arena, &.{ self.dir, "builds", name, id });
}

/// where install number `index` of a build is kept: a file or a tree
pub fn installPath(self: Store, name: []const u8, id: []const u8, index: usize) ![]const u8 {
    return std.fs.path.join(self.arena, &.{ self.dir, "builds", name, id, try std.fmt.allocPrint(self.arena, "{d}", .{index}) });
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

/// Every regular file under `root`, sorted by path. A symlink or special file
/// is an error, and `bad_path` then names it. Iterative, bounded by
/// TREE_FILES_MAX and TREE_DEPTH_MAX. Empty directories are not listed.
pub fn walkTree(self: Store, root: []const u8, bad_path: *[]const u8) ![]TreeFile {
    const arena = self.arena;
    const Pending = struct { path: []const u8, depth: usize };
    var files: std.ArrayList(TreeFile) = .empty;
    var pending: std.ArrayList(Pending) = .empty;
    try pending.append(arena, .{ .path = "", .depth = 0 });

    // Each directory is pushed once and each push is paid for by a directory
    // entry, so the file and depth limits bound this loop on any real tree.
    // The explicit count stops a pathological tree of empty directories.
    const directories_max = TREE_FILES_MAX * TREE_DEPTH_MAX;
    var directories_seen: usize = 0;
    while (pending.pop()) |item| {
        directories_seen += 1;
        if (directories_seen > directories_max) return error.TreeTooManyFiles;
        const dir_path = try std.fs.path.join(arena, &.{ root, item.path });
        var dir = try Io.Dir.cwd().openDir(self.io, dir_path, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(self.io);
        var iter = dir.iterate();
        while (try iter.next(self.io)) |entry| {
            const path = if (item.path.len == 0)
                try arena.dupe(u8, entry.name)
            else
                try std.fmt.allocPrint(arena, "{s}/{s}", .{ item.path, entry.name });
            // The entry kind can be unknown on some filesystems, and the exec bit is needed anyway.
            const stat = try dir.statFile(self.io, entry.name, .{ .follow_symlinks = false });
            switch (stat.kind) {
                .file => {
                    if (files.items.len == TREE_FILES_MAX) return error.TreeTooManyFiles;
                    try files.append(arena, .{ .path = path, .exec = stat.permissions.toMode() & 0o111 != 0 });
                },
                .directory => {
                    if (item.depth + 1 > TREE_DEPTH_MAX) {
                        bad_path.* = path;
                        return error.TreeTooDeep;
                    }
                    try pending.append(arena, .{ .path = path, .depth = item.depth + 1 });
                },
                else => {
                    bad_path.* = path;
                    return error.TreeNotPlain;
                },
            }
        }
    }
    if (files.items.len == 0) return error.TreeEmpty;
    std.debug.assert(files.items.len <= TREE_FILES_MAX);

    std.mem.sort(TreeFile, files.items, {}, struct {
        fn lessThan(_: void, a: TreeFile, b: TreeFile) bool {
            return std.mem.lessThan(u8, a.path, b.path);
        }
    }.lessThan);
    return files.items;
}

/// Hex sha256 of a directory: one line per file, sorted by path,
/// `<path>\0<1 if exec else 0>\0<file sha256>\n`. Two trees have the same
/// hash exactly when they hold the same files, contents, and exec bits.
pub fn hashTree(self: Store, root: []const u8, bad_path: *[]const u8) ![]const u8 {
    const files = try self.walkTree(root, bad_path);
    var hasher = Sha256.init(.{});
    for (files) |file| {
        const file_sha256 = try self.hashFile(try std.fs.path.join(self.arena, &.{ root, file.path }));
        hasher.update(file.path);
        hasher.update(&.{0});
        hasher.update(if (file.exec) "1" else "0");
        hasher.update(&.{0});
        hasher.update(file_sha256);
        hasher.update("\n");
    }
    var digest: [Sha256.digest_length]u8 = undefined;
    hasher.final(&digest);
    const hex = std.fmt.bytesToHex(digest, .lower);
    return self.arena.dupe(u8, &hex);
}

/// Copy the plain files of the tree `src` to `dest`, keeping their exec bits.
/// `dest` should not exist. Not atomic: callers copy to a temp name and rename.
pub fn copyTree(self: Store, src: []const u8, dest: []const u8, bad_path: *[]const u8) !void {
    const files = try self.walkTree(src, bad_path);
    for (files) |file| {
        const dest_path = try std.fs.path.join(self.arena, &.{ dest, file.path });
        try Io.Dir.cwd().createDirPath(self.io, std.fs.path.dirname(dest_path).?);
        // With no permissions given, copyFile keeps the source file's.
        try Io.Dir.copyFile(Io.Dir.cwd(), try std.fs.path.join(self.arena, &.{ src, file.path }), Io.Dir.cwd(), dest_path, self.io, .{});
    }
}

/// `<dir of dest>/.<name of dest><suffix>`, where ii stages and parks things beside a destination
pub fn besidePath(self: Store, dest: []const u8, suffix: []const u8) ![]const u8 {
    return std.fs.path.join(self.arena, &.{
        std.fs.path.dirname(dest) orelse ".",
        try std.fmt.allocPrint(self.arena, ".{s}{s}", .{ std.fs.path.basename(dest), suffix }),
    });
}

/// copy `src` over `dest` through a temp file in dest's dir and a rename, so
/// `dest` is never half written and a running old binary is left alone
pub fn copyAtomic(self: Store, src: []const u8, dest: []const u8) !void {
    const dir = std.fs.path.dirname(dest) orelse ".";
    try Io.Dir.cwd().createDirPath(self.io, dir);
    const tmp_path = try self.besidePath(dest, ".ii-tmp");
    // A leftover from a crashed run may be a file or a half-copied tree.
    try Io.Dir.cwd().deleteTree(self.io, tmp_path);
    errdefer Io.Dir.cwd().deleteFile(self.io, tmp_path) catch {};
    try Io.Dir.copyFile(Io.Dir.cwd(), src, Io.Dir.cwd(), tmp_path, self.io, .{});
    try Io.Dir.cwd().rename(tmp_path, Io.Dir.cwd(), dest, self.io);
}

/// Put a copy of the tree `src` at `dest`, replacing a directory that is
/// there. The copy is staged beside `dest`, the old directory is parked as
/// `.<name>.ii-old` for the swap, and put back if the swap fails, so `dest`
/// is never a mix of old and new. The caller makes sure no `.ii-old` is left
/// over and that what is at `dest` may be replaced.
pub fn replaceTree(self: Store, src: []const u8, dest: []const u8, bad_path: *[]const u8) !void {
    const cwd = Io.Dir.cwd();
    try cwd.createDirPath(self.io, std.fs.path.dirname(dest) orelse ".");
    const tmp_path = try self.besidePath(dest, ".ii-tmp");
    const old_path = try self.besidePath(dest, ".ii-old");
    try cwd.deleteTree(self.io, tmp_path);
    errdefer cwd.deleteTree(self.io, tmp_path) catch {};
    try self.copyTree(src, tmp_path, bad_path);

    const dest_exists = if (cwd.statFile(self.io, dest, .{ .follow_symlinks = false })) |_| true else |err| switch (err) {
        error.FileNotFound => false,
        else => return err,
    };
    if (!dest_exists) {
        try cwd.rename(tmp_path, cwd, dest, self.io);
        return;
    }
    try cwd.rename(dest, cwd, old_path, self.io);
    cwd.rename(tmp_path, cwd, dest, self.io) catch |err| {
        // Put the old directory back so the destination is never left missing.
        cwd.rename(old_path, cwd, dest, self.io) catch {};
        return err;
    };
    // The swap is done, so dest holds the new tree. Failing here would report an
    // install that actually happened; a leftover .ii-old is cleaned up next run.
    cwd.deleteTree(self.io, old_path) catch {};
}

/// Write through a temp file, sync it, then rename over `path`. Without the sync a
/// crash after the rename can leave installed.zon empty, and it is the only record
/// of what ii installed.
fn writeFileAtomic(io: Io, path: []const u8, data: []const u8) !void {
    var tmp_buffer: [std.fs.max_path_bytes]u8 = undefined;
    const tmp_path = try std.fmt.bufPrint(&tmp_buffer, "{s}.tmp", .{path});
    const cwd = Io.Dir.cwd();
    {
        const file = try cwd.createFile(io, tmp_path, .{});
        defer file.close(io);
        var writer = file.writer(io, &.{});
        try writer.interface.writeAll(data);
        try writer.interface.flush();
        try file.sync(io);
    }
    try cwd.rename(tmp_path, cwd, path, io);
}
