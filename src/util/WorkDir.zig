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

/// like move, but error.PathAlreadyExists instead of replacing what is at path_dest
pub fn movePreserve(self: WorkDir, path_src: []const u8, path_dest: []const u8) !void {
    if (try self.statNoFollow(path_dest) != null) return error.PathAlreadyExists;
    self.dir.renamePreserve(path_src, self.dir, path_dest, self.io) catch |err| switch (err) {
        error.CrossDevice => return self.moveAcrossMountPoints(path_src, path_dest),
        // Some file systems have no exclusive rename, and not all of them say so with
        // OperationUnsupported. The check above has to do there; a real problem fails again.
        error.OperationUnsupported, error.PermissionDenied, error.Unexpected => {
            return self.dir.rename(path_src, self.dir, path_dest, self.io);
        },
        else => return err,
    };
}

/// fallback for move across mount points: copy then delete the source.
/// error.PathAlreadyExists when something is at path_dest.
fn moveAcrossMountPoints(self: WorkDir, path_src: []const u8, path_dest: []const u8) !void {
    const source_stat = try self.statNoFollow(path_src) orelse return error.FileNotFound;
    switch (source_stat.kind) {
        .file => {
            try self.copyFileWithMetadata(path_src, path_dest);
            // The source is still whole when deleting it fails, so undo the copy.
            errdefer self.dir.deleteFile(self.io, path_dest) catch {};
            try self.dir.deleteFile(self.io, path_src);
        },
        .sym_link => {
            var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
            const link_target = try self.readLink(path_src, &link_buffer);
            try self.dir.symLink(self.io, link_target, path_dest, .{});
            errdefer self.dir.deleteFile(self.io, path_dest) catch {};
            try self.dir.deleteFile(self.io, path_src);
        },
        .directory => {
            // Create dest here, before the cleanup is armed: an existing dest is an error
            // like it is for rename, and must be neither merged into nor cleaned up.
            try self.dir.createDir(self.io, path_dest, .fromMode(0o700));
            {
                // A failed copy must not leave a partial tree at dest: callers treat
                // dest as "not created" on error, so the half copy would be orphaned.
                errdefer self.dir.deleteTree(self.io, path_dest) catch {};
                try self.copyDirRecursive(path_src, path_dest, 0);
            }
            // Not covered by the errdefer: when this stops halfway, dest is the only full copy.
            try self.dir.deleteTree(self.io, path_src);
        },
        else => return error.UnsupportedFileKind,
    }
}

/// copyFile for a move, where the source is deleted afterwards
fn copyFileWithMetadata(self: WorkDir, path_src: []const u8, path_dest: []const u8) !void {
    try self.copyFile(path_src, path_dest);
    errdefer self.dir.deleteFile(self.io, path_dest) catch {};

    const source = try self.dir.openFile(self.io, path_src, .{});
    defer source.close(self.io);
    const source_stat = try source.stat(self.io);
    // Extended attributes can't be added to a file that is not writable.
    const writable_mode = source_stat.permissions.toMode() | 0o200;
    try self.dir.setFilePermissions(self.io, path_dest, .fromMode(writable_mode), .{});
    const dest = try self.dir.openFile(self.io, path_dest, .{});
    defer dest.close(self.io);
    try self.copyMetadata(source.handle, source_stat, dest.handle, path_dest);
}

/// Give the finished copy at path_dest what else a rename would have kept: extended
/// attributes and ACL (macOS: Finder tags, resource forks), mode, modification time.
/// Only the mode has to work. Not every file system can store the others, and the source is
/// deleted next, so there would be no use in failing here.
fn copyMetadata(self: WorkDir, source: std.posix.fd_t, source_stat: Io.File.Stat, dest: std.posix.fd_t, path_dest: []const u8) !void {
    if (builtin.os.tag == .macos) {
        _ = std.c.fcopyfile(source, dest, null, .{ .XATTR = true, .ACL = true });
    }
    try self.dir.setFilePermissions(self.io, path_dest, source_stat.permissions, .{});
    self.dir.setTimestamps(self.io, path_dest, .{ .modify_timestamp = .{ .new = source_stat.mtime } }) catch {};
}

/// Copy the content and mode of one file. error.PathAlreadyExists when something is at
/// path_dest: callers move conflicts away first, so anything there now is not theirs.
///
/// Used in place of Io.Dir.copyFile, which on macOS drops fcopyfile errors such as a
/// full disk (Zig 0.17.1) and reports a truncated copy as success.
pub fn copyFile(self: WorkDir, path_src: []const u8, path_dest: []const u8) !void {
    const source = try self.dir.openFile(self.io, path_src, .{});
    defer source.close(self.io);
    const source_stat = try source.stat(self.io);

    if (try self.statNoFollow(path_dest) != null) return error.PathAlreadyExists;
    var atomic_file = try self.dir.createFileAtomic(self.io, path_dest, .{
        .permissions = source_stat.permissions,
        // Asks for a named temp file, which the fallback below needs.
        .replace = true,
    });
    defer atomic_file.deinit(self.io);

    var file_reader = source.reader(self.io, &.{});
    var buffer: [64 * 1024]u8 = undefined;
    var file_writer = atomic_file.file.writer(self.io, &buffer);
    _ = file_writer.interface.sendFileReadingAll(&file_reader, .unlimited) catch |err| switch (err) {
        error.ReadFailed => return file_reader.err.?,
        error.WriteFailed => return file_writer.err.?,
    };
    file_writer.interface.flush() catch return file_writer.err.?;

    atomic_file.link(self.io) catch |err| switch (err) {
        // See movePreserve.
        error.OperationUnsupported, error.PermissionDenied, error.Unexpected => try atomic_file.replace(self.io),
        else => return err,
    };
}

/// Bounds copyDirRecursive. Each frame holds ~3 path buffers, so this keeps the
/// worst case well under the default 8 MiB main-thread stack.
const COPY_DEPTH_MAX: usize = 256;

/// recursively copy the content of a directory tree into the existing dir dest_path.
/// Errors on any entry it cannot copy, because the caller deletes the source
/// afterwards and a skipped entry would be lost.
fn copyDirRecursive(self: WorkDir, src_path: []const u8, dest_path: []const u8, depth: usize) !void {
    if (depth >= COPY_DEPTH_MAX) return error.DirTreeTooDeep;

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
            .file => try self.copyFileWithMetadata(child_src, child_dest),
            .sym_link => {
                var link_buffer: [std.fs.max_path_bytes]u8 = undefined;
                const link_target = try self.readLink(child_src, &link_buffer);
                try self.dir.symLink(self.io, link_target, child_dest, .{});
            },
            .directory => {
                try self.dir.createDir(self.io, child_dest, .fromMode(0o700));
                try self.copyDirRecursive(child_src, child_dest, depth + 1);
            },
            else => return error.UnsupportedFileKind,
        }
    }

    // Last, because a read-only dir could not be filled. Until then dest is private, so a
    // private tree is never readable by others halfway.
    // Adding the children also changed its modification time.
    const src_stat = try src_dir.stat(self.io);
    var dest_dir = try self.dir.openDir(self.io, dest_path, .{ .iterate = true });
    defer dest_dir.close(self.io);
    try self.copyMetadata(src_dir.handle, src_stat, dest_dir.handle, dest_path);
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

/// inode of what is at `path` itself, null when nothing is there
pub fn inodeOf(self: WorkDir, path: []const u8) !?u64 {
    const path_stat = try self.statNoFollow(path) orelse return null;
    return @intCast(path_stat.inode);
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

/// Absolute path of the .trashinfo of a trashed item, or "" when it has none. Not every
/// item gets one, see trashAt.
pub fn trashinfoPathAt(self: WorkDir, allocator: Allocator, trash_paths: TrashPaths, trash_path: []const u8) ![]const u8 {
    const info_path = try util.trashinfo.filepathAt(allocator, trash_paths.info_dir, std.fs.path.basename(trash_path));
    const info_stat = self.statNoFollow(info_path) catch |err| switch (err) {
        error.NameTooLong => return "",
        else => return err,
    };
    if (info_stat == null) return "";
    return try self.absolutePathZ(allocator, info_path);
}

/// trashinfoWriteAt, except that an item whose name has no room for the .trashinfo suffix
/// goes without. It is in the trash by now, so an error would hide that, and --undo and the
/// trash dir itself still work for it.
fn trashinfoWriteIfFits(self: WorkDir, allocator: Allocator, trash_paths: TrashPaths, original_path: []const u8, trash_path: []const u8) !void {
    self.trashinfoWriteAt(allocator, trash_paths, original_path, trash_path) catch |err| switch (err) {
        error.NameTooLong => {},
        else => return err,
    };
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

/// How many items of one name the trash can hold before trashing another fails.
const TRASH_NAME_ATTEMPTS_MAX: usize = 100_000;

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
                        try self.trashinfoWriteIfFits(allocator, trash_paths, original_path, trash_path);
                    }
                    return trash_path;
                }
            }

            // a fresh system (or a custom trash dir) may not have the trash dirs yet
            try self.dir.createDirPath(self.io, trash_paths.files_dir);
            try self.dir.createDirPath(self.io, trash_paths.info_dir);

            // Resolved first: a path through a symlink inside `path` is gone after the move.
            const original_path = try self.absolutePathZ(allocator, path);
            const file_name = std.fs.path.basename(path);

            var filename_bumper = FilenameBumper.parse(file_name);
            var trash_path_sa = util.StackFilepathAllocator.empty;
            var trash_path = try filename_bumper.fmtFilepath(trash_path_sa.allocatorInvalidatePrevious(), trash_paths.files_dir);

            // Claim the name with the move itself: checking first lets another trash running
            // at the same time take it in between, and one of the two items would be lost.
            for (0..TRASH_NAME_ATTEMPTS_MAX) |_| {
                self.movePreserve(path, trash_path) catch |err| switch (err) {
                    error.PathAlreadyExists => {
                        filename_bumper.bump();
                        trash_path = try filename_bumper.fmtFilepath(trash_path_sa.allocatorInvalidatePrevious(), trash_paths.files_dir);
                        continue;
                    },
                    else => return err,
                };
                break;
            } else return error.TrashNamesExhausted;
            try self.trashinfoWriteIfFits(allocator, trash_paths, original_path, trash_path);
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
///
/// The exception is a path with `..` in it: its parent dir is resolved. The file system
/// follows `link` before the `..` of `link/../f`, so cancelling the two out as text would
/// name a different file than the one the path opens.
pub fn absolutePathZ(self: WorkDir, allocator: Allocator, path: []const u8) ![:0]const u8 {
    if (hasParentComponent(path)) {
        if (try self.realParentPathZ(allocator, path)) |real_path| return real_path;
    }
    // Resolve with `allocator`: a long path needs several times its length while resolving,
    // which does not fit a stack buffer of max_path_bytes.
    var cwd_path_buffer: util.FilepathBuffer = undefined;
    const base = if (std.fs.path.isAbsolute(path)) "/" else try self.realpathDir(&cwd_path_buffer);
    const resolved = try std.fs.path.resolve(allocator, &.{ base, path });
    defer allocator.free(resolved);
    return try allocator.dupeSentinel(u8, resolved, 0);
}

fn hasParentComponent(path: []const u8) bool {
    var component_iterator = std.mem.splitScalar(u8, path, '/');
    while (component_iterator.next()) |component| {
        if (std.mem.eql(u8, component, "..")) return true;
    }
    return false;
}

/// `path` with its parent dir resolved by the file system, or null when that dir can't be
/// resolved (it may not exist yet)
fn realParentPathZ(self: WorkDir, allocator: Allocator, path: []const u8) !?[:0]const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    const basename = std.fs.path.basename(trimmed);
    // There is no last component to keep then.
    const is_dir_reference = isDotPath(trimmed);
    const real_part = if (is_dir_reference) trimmed else std.fs.path.dirname(trimmed) orelse return null;

    var real_path_buffer: util.FilepathBuffer = undefined;
    const real_path_len = self.dir.realPathFile(self.io, real_part, &real_path_buffer) catch return null;
    const real_path = real_path_buffer[0..real_path_len];
    if (is_dir_reference) return try allocator.dupeSentinel(u8, real_path, 0);
    return try std.fs.path.joinZ(allocator, &.{ real_path, basename });
}

/// true when both paths name the same place. Each path's parent dir is resolved
/// with symlinks followed, so `link/f` and `real/f` match when link -> real.
/// The last component is not followed: a symlink and its target are different.
pub fn isPathSameLocation(self: WorkDir, arena: Allocator, path_a: []const u8, path_b: []const u8) !bool {
    const resolve_a = try self.resolvePath(arena, path_a);
    const resolve_b = try self.resolvePath(arena, path_b);
    return std.mem.eql(u8, resolve_a, resolve_b);
}

/// `path` made absolute against self.dir with its parent dir's symlinks resolved
/// (same resolution as isPathSameLocation). The last component is not followed.
pub fn resolvePath(self: WorkDir, arena: Allocator, path: []const u8) ![]const u8 {
    return self.resolveParent(arena, try self.absolutePathZ(arena, path));
}

/// `resolved_path` (see resolvePath) the way the disk spells it, or unchanged when that can't
/// be found out. On a case-insensitive file system `foo` also opens `Foo`, but the resolved
/// paths of the things inside it all say `Foo`.
pub fn spelledOnDisk(self: WorkDir, arena: Allocator, resolved_path: []const u8) ![]const u8 {
    const stat_or_null = self.statNoFollow(resolved_path) catch return resolved_path;
    const path_stat = stat_or_null orelse return resolved_path;
    const is_known = switch (path_stat.kind) {
        .directory => true,
        // With hard links the answer could be the name of another link.
        .file => path_stat.nlink == 1,
        else => false,
    };
    if (!is_known) return resolved_path;
    return self.dir.realPathFileAlloc(self.io, resolved_path, arena) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        // It has to be opened for this, which its mode may not allow.
        else => return resolved_path,
    };
}

/// true when `path` is strictly below `dir` (lexical, component boundary)
pub fn isPathInside(path: []const u8, dir: []const u8) bool {
    const dir_trimmed = std.mem.trimEnd(u8, dir, "/");
    if (path.len <= dir_trimmed.len) return false;
    if (!std.mem.startsWith(u8, path, dir_trimmed)) return false;
    return path[dir_trimmed.len] == '/';
}

/// true when `resolved_path` (see resolvePath) is self.dir or a dir that holds it.
/// Moving that away would pull the cwd out from under the command and the user's shell.
pub fn isPathAroundCwd(self: WorkDir, resolved_path: []const u8) !bool {
    var cwd_path_buffer: util.FilepathBuffer = undefined;
    const cwd_path = try self.realpathDir(&cwd_path_buffer);
    return std.mem.eql(u8, cwd_path, resolved_path) or isPathInside(cwd_path, resolved_path);
}

/// A key that is equal for paths that may be the same place because the file system ignores
/// letter case, the default on macOS. Two paths with equal keys can still be different on a
/// case-sensitive volume, and only ASCII letters are folded.
pub fn caseFoldedKey(allocator: Allocator, resolved_path: []const u8) ![]const u8 {
    if (builtin.os.tag != .macos) return resolved_path;
    return std.ascii.allocLowerString(allocator, resolved_path);
}

/// `path` without trailing slashes, "/" stays "/"
pub fn trimTrailingSlashes(path: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    if (trimmed.len == 0) return path[0..@min(path.len, 1)];
    return trimmed;
}

/// true when the last component of `path` is `.` or `..`, which name a dir by where it is
/// and can't be renamed
pub fn isDotPath(path: []const u8) bool {
    const basename = std.fs.path.basename(path);
    return std.mem.eql(u8, basename, ".") or std.mem.eql(u8, basename, "..");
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

const t = std.testing;

/// A WorkDir on a tmp dir. The environ is only read to resolve the default trash dir.
fn testWorkDir(tmp: *const std.testing.TmpDir) WorkDir {
    return init(t.io, undefined, tmp.dir);
}

fn testExpectContent(work_dir: WorkDir, path: []const u8, expected: []const u8) !void {
    const content = try work_dir.filepathRead(t.allocator, path);
    defer t.allocator.free(content);
    try t.expectEqualStrings(expected, content);
}

test "TEST: copyFile keeps content and mode around the copy buffer size" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const work_dir = testWorkDir(&tmp);

    const content = try t.allocator.alloc(u8, 200_000);
    defer t.allocator.free(content);
    for (content, 0..) |*byte, index| byte.* = @truncate(index *% 31);

    for ([_]usize{ 0, 1, 64 * 1024, 64 * 1024 + 1, content.len }) |len| {
        try tmp.dir.writeFile(t.io, .{ .sub_path = "src", .data = content[0..len], .flags = .{ .permissions = .fromMode(0o750) } });
        try work_dir.copyFile("src", "dest");
        try testExpectContent(work_dir, "dest", content[0..len]);
        try t.expectEqual(0o750, (try work_dir.stat("dest")).?.permissions.toMode() & 0o777);
        try tmp.dir.deleteFile(t.io, "dest");
        try tmp.dir.deleteFile(t.io, "src");
    }
}

test "TEST: copyFile never replaces dest, not even a dangling symlink" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const work_dir = testWorkDir(&tmp);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "src", .data = "new" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "dest", .data = "old" });
    try tmp.dir.symLink(t.io, "missing", "link", .{});

    try t.expectError(error.PathAlreadyExists, work_dir.copyFile("src", "dest"));
    try t.expectError(error.PathAlreadyExists, work_dir.copyFile("src", "link"));
    try testExpectContent(work_dir, "dest", "old");
    try t.expect(try work_dir.stat("link") == null);
}

test "TEST: moving a dir across mount points keeps content, links and modes" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const work_dir = testWorkDir(&tmp);
    try tmp.dir.createDir(t.io, "src", .fromMode(0o750));
    try tmp.dir.createDir(t.io, "src/private", .fromMode(0o700));
    try tmp.dir.writeFile(t.io, .{ .sub_path = "src/private/key", .data = "secret", .flags = .{ .permissions = .fromMode(0o600) } });
    try tmp.dir.symLink(t.io, "missing", "src/link", .{});

    const old: Io.Timestamp = .{ .nanoseconds = 1_600_000_000 * std.time.ns_per_s };
    for ([_][]const u8{ "src/private/key", "src/private", "src" }) |path| {
        try tmp.dir.setTimestamps(t.io, path, .{ .modify_timestamp = .{ .new = old } });
    }

    // Called directly, since the test has no second file system to move to.
    try work_dir.moveAcrossMountPoints("src", "dest");
    try t.expect(try work_dir.statNoFollow("src") == null);
    try testExpectContent(work_dir, "dest/private/key", "secret");
    try t.expectEqual(0o750, (try work_dir.stat("dest")).?.permissions.toMode() & 0o777);
    try t.expectEqual(0o700, (try work_dir.stat("dest/private")).?.permissions.toMode() & 0o777);
    try t.expectEqual(0o600, (try work_dir.stat("dest/private/key")).?.permissions.toMode() & 0o777);
    for ([_][]const u8{ "dest/private/key", "dest/private", "dest" }) |path| {
        try t.expectEqual(old.nanoseconds, (try work_dir.stat(path)).?.mtime.nanoseconds);
    }
    var link_buffer: util.FilepathBuffer = undefined;
    try t.expectEqualStrings("missing", try work_dir.readLink("dest/link", &link_buffer));
}

test "TEST: moving across mount points refuses an existing dest and leaves both sides alone" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const work_dir = testWorkDir(&tmp);
    try tmp.dir.createDirPath(t.io, "src");
    try tmp.dir.createDirPath(t.io, "dest");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "src/f", .data = "src" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "dest/f", .data = "dest" });

    try t.expectError(error.PathAlreadyExists, work_dir.moveAcrossMountPoints("src", "dest"));
    try t.expectError(error.PathAlreadyExists, work_dir.moveAcrossMountPoints("src/f", "dest/f"));
    try testExpectContent(work_dir, "src/f", "src");
    try testExpectContent(work_dir, "dest/f", "dest");
}

test "TEST: a dir move across mount points that can't delete all of src keeps the full copy" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const work_dir = testWorkDir(&tmp);
    try tmp.dir.createDirPath(t.io, "src/locked");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "src/a", .data = "a" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "src/locked/b", .data = "b" });
    // Entries of a dir without the write bit can be read but not deleted.
    try tmp.dir.setFilePermissions(t.io, "src/locked", .fromMode(0o500), .{});
    defer for ([_][]const u8{ "src/locked", "dest/locked" }) |path| {
        tmp.dir.setFilePermissions(t.io, path, .fromMode(0o700), .{}) catch {};
    };

    if (work_dir.moveAcrossMountPoints("src", "dest")) |_| {
        // Root ignores the mode, and then there is nothing to test.
        return error.SkipZigTest;
    } else |_| {}
    try testExpectContent(work_dir, "dest/a", "a");
    try testExpectContent(work_dir, "dest/locked/b", "b");
}

test "TEST: trashing the same name twice keeps both, also when the first is a dangling symlink" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const work_dir = testWorkDir(&tmp);
    var arena_instance = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    const trash_paths: TrashPaths = .{ .files_dir = "trash/files", .info_dir = "trash/info" };

    try tmp.dir.symLink(t.io, "missing", "item", .{});
    const first = try work_dir.trashAt(arena, trash_paths, "item", .sym_link);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "item", .data = "file" });
    const second = try work_dir.trashAt(arena, trash_paths, "item", .file);

    try t.expect(!std.mem.eql(u8, first, second));
    try t.expectEqual(.sym_link, (try work_dir.statNoFollow(first)).?.kind);
    try testExpectContent(work_dir, second, "file");
}

test "TEST: absolutePathZ follows a symlink before the .. after it" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const work_dir = testWorkDir(&tmp);
    var arena_instance = std.heap.ArenaAllocator.init(t.allocator);
    defer arena_instance.deinit();
    const arena = arena_instance.allocator();
    try tmp.dir.createDirPath(t.io, "other/dir");
    try tmp.dir.symLink(t.io, "other/dir", "link", .{});
    var root_buffer: util.FilepathBuffer = undefined;
    const root = try work_dir.realpathDir(&root_buffer);

    const Case = struct { path: []const u8, expected: []const u8 };
    const cases = [_]Case{
        .{ .path = "link/../f", .expected = "/other/f" },
        .{ .path = "link/../f/", .expected = "/other/f" },
        .{ .path = "link/..", .expected = "/other" },
        .{ .path = "other/../f", .expected = "/f" },
        .{ .path = "link", .expected = "/link" },
        .{ .path = "./link/f", .expected = "/link/f" },
        // Nothing to resolve yet, so `..` is cancelled out as text.
        .{ .path = "missing/../f", .expected = "/f" },
    };
    for (cases) |case| {
        const expected = try std.mem.concat(arena, u8, &.{ root, case.expected });
        try t.expectEqualStrings(expected, try work_dir.absolutePathZ(arena, case.path));
        const absolute_input = try std.fs.path.join(arena, &.{ root, case.path });
        try t.expectEqualStrings(expected, try work_dir.absolutePathZ(arena, absolute_input));
    }
}

test "TEST: absolutePathZ handles paths close to the length limit" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const work_dir = testWorkDir(&tmp);
    // A '/' every 10 bytes, ending in a name.
    var long: [1001]u8 = @splat('a');
    for (0..100) |index| long[index * 10] = '/';
    const result = try work_dir.absolutePathZ(t.allocator, &long);
    defer t.allocator.free(result);
    try t.expectEqualStrings(&long, result);
}
