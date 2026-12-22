const std = @import("std");
const util = @import("../root.zig");
const builtin = @import("builtin");
const FilenameBumper = @import("./FilenameBumper.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const TrashPaths = util.trash_paths.TrashPaths;
const WorkDir = @This();
io: Io,
dir: Io.Dir,
/// used to resolve default trash locations
environ: *const util.env.Map,

pub fn init(io: Io, environ: *const util.env.Map, dir: Io.Dir) WorkDir {
    return .{
        .io = io,
        .dir = dir,
        .environ = environ,
    };
}

/// init with the current working directory
pub fn cwd(io: Io, environ: *const util.env.Map) WorkDir {
    return init(io, environ, Io.Dir.cwd());
}

/// move a path on the file system, falls back to copy+delete across mount points
pub fn move(self: WorkDir, path_src: []const u8, path_dest: []const u8) !void {
    self.dir.rename(path_src, self.dir, path_dest, self.io) catch |err| switch (err) {
        error.CrossDevice => return self.moveAcrossMountPoints(path_src, path_dest),
        else => return err,
    };
}

/// fallback for move across mount points: copy then delete the source
fn moveAcrossMountPoints(self: WorkDir, path_src: []const u8, path_dest: []const u8) !void {
    const source_stat = try self.statNoFollow(path_src) orelse return error.FileNotFound;
    switch (source_stat.kind) {
        .file => {
            try self.dir.copyFile(path_src, self.dir, path_dest, self.io, .{});
            try self.dir.deleteFile(self.io, path_src);
        },
        .sym_link => {
            var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const link_target = try self.readLink(path_src, &link_buffer);
            try self.dir.symLink(self.io, link_target, path_dest, .{});
            try self.dir.deleteFile(self.io, path_src);
        },
        .directory => {
            // A failed copy must not leave a partial tree at dest: callers treat
            // dest as "not created" on error, so the half copy would be orphaned.
            errdefer self.dir.deleteTree(self.io, path_dest) catch {};
            try self.copyDirRecursive(path_src, path_dest, 0);
            try self.dir.deleteTree(self.io, path_src);
        },
        else => return error.FileNotFound,
    }
}

/// Bounds copyDirRecursive. Each frame holds ~3 path buffers, so this keeps the
/// worst case well under the default 8 MiB main-thread stack.
const COPY_DEPTH_MAX: usize = 256;

/// recursively copy a directory tree from src to dest within self.dir.
/// Errors on any entry it cannot copy, because the caller deletes the source
/// afterwards and a skipped entry would be lost.
fn copyDirRecursive(self: WorkDir, src_path: []const u8, dest_path: []const u8, depth: usize) !void {
    if (depth >= COPY_DEPTH_MAX) return error.DirTreeTooDeep;

    // create the top-level destination directory
    self.dir.createDir(self.io, dest_path, .default_dir) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };

    var src_dir = try self.dir.openDir(self.io, src_path, .{ .iterate = true });
    defer src_dir.close(self.io);

    // use a fixed buffer allocator for path joins to avoid heap allocation
    var path_buffer: [2 * std.fs.max_path_bytes]u8 = undefined;
    var iter = src_dir.iterate();
    while (try iter.next(self.io)) |entry| {
        var fba = std.heap.FixedBufferAllocator.init(&path_buffer);
        const fba_allocator = fba.allocator();
        const child_src = try std.fs.path.join(fba_allocator, &.{ src_path, entry.name });
        const child_dest = try std.fs.path.join(fba_allocator, &.{ dest_path, entry.name });

        // Some filesystems (NFS, FUSE, xfs without ftype) report DT_UNKNOWN, so ask stat.
        const kind = switch (entry.kind) {
            .unknown => (try self.statNoFollow(child_src) orelse return error.FileNotFound).kind,
            else => entry.kind,
        };
        switch (kind) {
            .file => try self.dir.copyFile(child_src, self.dir, child_dest, self.io, .{}),
            .sym_link => {
                var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
                const link_target = try self.readLink(child_src, &link_buffer);
                try self.dir.symLink(self.io, link_target, child_dest, .{});
            },
            .directory => try self.copyDirRecursive(child_src, child_dest, depth + 1),
            else => return error.UnsupportedFileKind,
        }
    }
}

/// stat a path and get null if FileNotFound
pub fn stat(self: WorkDir, path: []const u8) !?Io.File.Stat {
    return self.dir.statFile(self.io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

/// stat a path without following symlinks, null instead of FileNotFound/NotDir
pub fn statNoFollow(self: WorkDir, sub_path: []const u8) !?Io.File.Stat {
    return self.dir.statFile(self.io, sub_path, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => null,
        else => err,
    };
}

/// read the target of a symlink into buffer
pub fn readLink(self: WorkDir, path: []const u8, buffer: []u8) ![]u8 {
    const len = try self.dir.readLink(self.io, path, buffer);
    return buffer[0..len];
}

/// absolute path of self.dir
pub fn realpathDir(self: WorkDir, buffer: []u8) ![]u8 {
    const len = try self.dir.realPath(self.io, buffer);
    return buffer[0..len];
}

/// consider using stat instead
/// checks if a path exists
pub fn exists(self: WorkDir, path: []const u8) !bool {
    if (try self.stat(path)) |_| {
        return true;
    }
    return false;
}

pub fn trashinfoWrite(self: WorkDir, allocator: Allocator, original_path: []const u8, trash_path: []const u8) !void {
    const trash_paths = try util.trash_paths.resolve(allocator, self.environ, .{});
    return self.trashinfoWriteAt(allocator, trash_paths, original_path, trash_path);
}

pub fn trashinfoWriteAt(self: WorkDir, allocator: Allocator, trash_paths: TrashPaths, original_path: []const u8, trash_path: []const u8) !void {
    var arena_instance = std.heap.ArenaAllocator.init(allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();

    // resolve original_path relative to self.dir (not process cwd) so
    // trashinfo records the correct absolute path even when WorkDir is
    // not the process cwd.
    const absolute_original_path = try self.absolutePathZ(arena, original_path);

    // macOS: record the trashed item's inode so a stale .trashinfo (its item was
    // emptied or put back by Finder, then an unrelated item took the same
    // name in the trash) is not used to restore the wrong item.
    const inode: ?u64 = if (builtin.os.tag == .macos)
        if (try self.statNoFollow(trash_path)) |trash_stat| @intCast(trash_stat.inode) else null
    else
        null;

    try self.dir.createDirPath(self.io, trash_paths.info_dir);
    const trashinfo_filepath = try util.trashinfo.filepathAt(arena, trash_paths.info_dir, std.fs.path.basename(trash_path));
    const file = try self.dir.createFile(self.io, trashinfo_filepath, .{});
    defer file.close(self.io);
    var buffer: [1024]u8 = undefined;
    var writer = file.writer(self.io, &buffer);
    try util.trashinfo.writeContent(&writer.interface, self.io, absolute_original_path, inode);
}

/// move a file, directory or sym_link to the trash
pub fn trash(self: WorkDir, allocator: Allocator, path: []const u8, kind: Io.File.Kind) ![]const u8 {
    const trash_paths = try util.trash_paths.resolve(allocator, self.environ, .{});
    return self.trashAt(allocator, trash_paths, path, kind);
}

pub fn trashAt(self: WorkDir, allocator: Allocator, trash_paths: TrashPaths, path: []const u8, kind: Io.File.Kind) ![]const u8 {
    switch (kind) {
        .file, .directory, .sym_link => {
            // runtime check (not comptime os) so the error set is the same on every os
            if (trash_paths.use_system_trash) {
                // resolve before trashing, path no longer exists afterwards
                const original_path = try self.absolutePathZ(allocator, path);
                if (try self.trashWithSystemCommand(allocator, path)) |trash_path| {
                    // other volumes trash into their own /Volumes/X/.Trashes/<uid>,
                    // revert and fetch only look in files_dir, so only those get a .trashinfo
                    if (isPathInDir(trash_path, trash_paths.files_dir)) {
                        try self.trashinfoWriteAt(allocator, trash_paths, original_path, trash_path);
                    }
                    return trash_path;
                }
            }

            // a fresh system (or a custom trash dir) may not have the trash dirs yet
            try self.dir.createDirPath(self.io, trash_paths.files_dir);
            try self.dir.createDirPath(self.io, trash_paths.info_dir);

            const file_name = std.fs.path.basename(path);

            var filename_bumper = FilenameBumper.parse(file_name);
            var trash_path_sa = util.StackFilepathAllocator.empty;
            var trash_path = try filename_bumper.fmtFilepath(trash_path_sa.allocatorInvalidatePrevious(), trash_paths.files_dir);

            while (try self.exists(trash_path)) {
                filename_bumper.bump();
                trash_path = try filename_bumper.fmtFilepath(trash_path_sa.allocatorInvalidatePrevious(), trash_paths.files_dir);
            }
            try self.move(path, trash_path);
            try self.trashinfoWriteAt(allocator, trash_paths, path, trash_path);
            return allocator.dupe(u8, trash_path);
        },
        else => {
            return error.TrashFileKindNotSupported;
        },
    }
}

/// true when `path`'s parent dir is `dir` (lexical, both absolute)
fn isPathInDir(path: []const u8, dir: []const u8) bool {
    const parent = std.fs.path.dirname(path) orelse return false;
    return std.mem.eql(u8, std.mem.trimEnd(u8, parent, "/"), std.mem.trimEnd(u8, dir, "/"));
}

/// macOS 15+ ships a trash command that trashes the same way Finder does
/// (per-volume trash, Finder naming for collisions).
pub const MACOS_TRASH_EXE = "/usr/bin/trash";

/// trash `path` with the macOS trash command, returns the absolute path the
/// item was moved to, or null when the command is not installed.
fn trashWithSystemCommand(self: WorkDir, allocator: Allocator, path: []const u8) !?[]const u8 {
    const absolute_path = try self.absolutePathZ(allocator, path);
    const result = std.process.run(allocator, self.io, .{
        .argv = &.{ MACOS_TRASH_EXE, "-v", absolute_path },
        .stdout_limit = .limited(16 * 1024),
        .stderr_limit = .limited(16 * 1024),
    }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    switch (result.term) {
        .exited => |code| if (code != 0) return error.SystemTrashFailed,
        else => return error.SystemTrashFailed,
    }
    return parseSystemTrashOutput(result.stdout, std.fs.path.basename(absolute_path)) orelse
        error.SystemTrashOutputUnrecognized;
}

/// parse `# Moved "<src>" to "<dest>"` and return dest. paths are not escaped,
/// so pick the separator whose left side ends with the trashed item's basename.
fn parseSystemTrashOutput(stdout: []const u8, basename: []const u8) ?[]const u8 {
    const prefix = "# Moved \"";
    const separator = "\" to \"";
    const line = std.mem.trimEnd(u8, stdout, "\r\n");
    if (std.mem.indexOfScalar(u8, line, '\n') != null) return null;
    if (!std.mem.startsWith(u8, line, prefix) or !std.mem.endsWith(u8, line, "\"")) return null;
    const body = line[prefix.len .. line.len - 1];

    var start: usize = 0;
    while (std.mem.indexOfPos(u8, body, start, separator)) |index| : (start = index + 1) {
        const src = body[0..index];
        if (std.mem.endsWith(u8, src, basename) and
            src.len > basename.len and src[src.len - basename.len - 1] == '/')
        {
            const dest = body[index + separator.len ..];
            if (dest.len == 0) return null;
            return dest;
        }
    }
    return null;
}

test "parseSystemTrashOutput" {
    const expectEqualStrings = std.testing.expectEqualStrings;
    try expectEqualStrings(
        "/Users/a/.Trash/x.txt",
        parseSystemTrashOutput("# Moved \"/tmp/x.txt\" to \"/Users/a/.Trash/x.txt\"\n", "x.txt").?,
    );
    try expectEqualStrings(
        "/Users/a/.Trash/x 09-07-25-397.txt",
        parseSystemTrashOutput("# Moved \"/tmp/x.txt\" to \"/Users/a/.Trash/x 09-07-25-397.txt\"\n", "x.txt").?,
    );
    try expectEqualStrings(
        "/Users/a/.Trash/q \" to \" x",
        parseSystemTrashOutput("# Moved \"/d \" to \"/q \" to \" x\" to \"/Users/a/.Trash/q \" to \" x\"\n", "q \" to \" x").?,
    );
    try std.testing.expect(parseSystemTrashOutput("", "x") == null);
    try std.testing.expect(parseSystemTrashOutput("garbage\n", "x") == null);
}

/// `path` made absolute against the cwd and cleaned up (`.` and `..` removed).
/// Symlinks are not resolved and the path doesn't need to exist, which is what
/// callers want for files about to be created, moved, or trashed.
pub fn absolutePathZ(self: WorkDir, allocator: Allocator, path: []const u8) ![:0]const u8 {
    if (std.fs.path.isAbsolute(path)) {
        var result_sa = util.StackFilepathAllocator.empty;
        const result = try std.fs.path.resolve(result_sa.allocatorInvalidatePrevious(), &.{path});
        return try allocator.dupeSentinel(u8, result, 0);
    } else {
        var cwd_path_buffer: util.FilepathBuffer = undefined;
        const cwd_path = try self.realpathDir(&cwd_path_buffer);
        var result_sa = util.StackFilepathAllocator.empty;
        const result = try std.fs.path.resolve(result_sa.allocatorInvalidatePrevious(), &.{ cwd_path, path });
        return try allocator.dupeSentinel(u8, result, 0);
    }
}

/// check if two paths resolve to same location on the filesystem
/// true when both paths name the same place. Each path's parent dir is resolved
/// with symlinks followed, so `link/f` and `real/f` match when link -> real.
/// The last component is not followed: a symlink and its target are different.
pub fn isPathSameLocation(self: WorkDir, path_a: []const u8, path_b: []const u8) !bool {
    var buffer: [8 * std.fs.max_path_bytes]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);
    const arena = fba.allocator();

    var cwd_path_buffer: util.FilepathBuffer = undefined;
    const cwd_path = try self.realpathDir(&cwd_path_buffer);
    const resolve_a = try self.resolveParent(arena, try std.fs.path.resolve(arena, &.{ cwd_path, path_a }));
    const resolve_b = try self.resolveParent(arena, try std.fs.path.resolve(arena, &.{ cwd_path, path_b }));
    return std.mem.eql(u8, resolve_a, resolve_b);
}

/// `path` made absolute against self.dir with its parent dir's symlinks resolved
/// (same resolution as isPathSameLocation). The last component is not followed.
pub fn resolvePath(self: WorkDir, arena: Allocator, path: []const u8) ![]const u8 {
    var cwd_path_buffer: util.FilepathBuffer = undefined;
    const cwd_path = try self.realpathDir(&cwd_path_buffer);
    return self.resolveParent(arena, try std.fs.path.resolve(arena, &.{ cwd_path, path }));
}

/// true when `path` is strictly below `dir` (lexical, component boundary)
pub fn isPathInside(path: []const u8, dir: []const u8) bool {
    const dir_trimmed = std.mem.trimEnd(u8, dir, "/");
    if (path.len <= dir_trimmed.len) return false;
    if (!std.mem.startsWith(u8, path, dir_trimmed)) return false;
    return path[dir_trimmed.len] == '/';
}

test "isPathInside" {
    try std.testing.expect(isPathInside("/a/b", "/a"));
    try std.testing.expect(isPathInside("/a/b/c", "/a/"));
    try std.testing.expect(!isPathInside("/a", "/a"));
    try std.testing.expect(!isPathInside("/ab", "/a"));
    try std.testing.expect(isPathInside("/a", "/"));
}

/// `absolute_path` with its parent dir's symlinks resolved, or unchanged when
/// the parent dir doesn't exist
fn resolveParent(self: WorkDir, arena: Allocator, absolute_path: []const u8) ![]const u8 {
    const parent = std.fs.path.dirname(absolute_path) orelse return absolute_path;
    const real_parent = self.dir.realPathFileAlloc(self.io, parent, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return absolute_path,
    };
    return std.fs.path.join(arena, &.{ real_parent, std.fs.path.basename(absolute_path) });
}

pub fn filepathOpen(self: WorkDir, filepath: []const u8, open_flags: Io.Dir.OpenFileOptions) !Io.File {
    return try self.dir.openFile(self.io, filepath, open_flags);
}

pub fn filepathRead(self: WorkDir, allocator: Allocator, filepath: []const u8) ![:0]const u8 {
    const file = try self.filepathOpen(filepath, .{});
    defer file.close(self.io);
    var file_reader = file.reader(self.io, &.{});
    return file_reader.interface.allocRemainingAlignedSentinel(allocator, .unlimited, .of(u8), 0) catch |err| switch (err) {
        error.ReadFailed => return file_reader.err.?,
        else => |e| return e,
    };
}

/// `options.source` is ignored and replaced with the file content
pub fn filepathParseZon(self: WorkDir, T: type, filepath: []const u8, options: std.zon.parse.Options) !T {
    const file_content = try self.filepathRead(options.gpa, filepath);
    defer options.gpa.free(file_content);
    var parse_options = options;
    parse_options.source = file_content;
    return try std.zon.parse.fromSlice(T, parse_options);
}

pub fn hashFileSha256(self: WorkDir, file: Io.File, digest_buffer: *[Sha256.digest_length]u8) !void {
    const Hashing = std.Io.Writer.Hashing(Sha256);
    var hashing_buffer: [1024]u8 = undefined;
    var hashing = Hashing.initHasher(Sha256.init(.{}), &hashing_buffer);

    var read_buffer: [1024]u8 = undefined;
    var file_reader = file.readerStreaming(self.io, &read_buffer);
    _ = try file_reader.interface.streamRemaining(&hashing.writer);
    try hashing.writer.flush();

    hashing.hasher.final(digest_buffer);
}

pub fn hashFilepathSha256(self: WorkDir, path: []const u8, digest_buffer: *[Sha256.digest_length]u8) !void {
    const file = try self.filepathOpen(path, .{});
    defer file.close(self.io);

    try self.hashFileSha256(file, digest_buffer);
}
