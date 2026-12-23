const std = @import("std");
const util = @import("../root.zig");

const Allocator = std.mem.Allocator;
const WorkDir = util.WorkDir;

/// Per-item clobber metadata captured during a clobber operation. Empty
/// strings mean no clobber occurred for that field.
pub const ClobberInfo = struct {
    clobber_trash_path: []const u8 = "",
    clobber_trashinfo_path: []const u8 = "",
    clobber_backup_path: []const u8 = "",
    clobber_backup_trash_path: []const u8 = "",
    clobber_backup_trashinfo_path: []const u8 = "",
    /// inode of the item at clobber_trash_path or clobber_backup_path, so undo never puts
    /// back a different item that later took the same name. null in entries written before
    /// this field existed.
    clobber_inode: ?u64 = null,
    /// the same for clobber_backup_trash_path
    clobber_backup_trash_inode: ?u64 = null,

    /// The clobber fields of a move or copy undo entry, which stores them flat.
    pub fn fromEntry(entry: anytype) ClobberInfo {
        return .{
            .clobber_trash_path = entry.clobber_trash_path,
            .clobber_trashinfo_path = entry.clobber_trashinfo_path,
            .clobber_backup_path = entry.clobber_backup_path,
            .clobber_backup_trash_path = entry.clobber_backup_trash_path,
            .clobber_backup_trashinfo_path = entry.clobber_backup_trashinfo_path,
            .clobber_inode = entry.clobber_inode,
            .clobber_backup_trash_inode = entry.clobber_backup_trash_inode,
        };
    }

    pub fn hasClobber(self: ClobberInfo) bool {
        return self.clobber_trash_path.len > 0 or self.clobber_backup_path.len > 0;
    }
};

/// Compute the trashinfo path for a trash file using default trash path resolution.
pub fn trashinfoPathFor(allocator: Allocator, cwd: WorkDir, trash_path: []const u8) ![]const u8 {
    const trash_paths = try util.trash_paths.resolve(allocator, cwd.environ, .{});
    return cwd.trashinfoPathAt(allocator, trash_paths, trash_path);
}

pub const Problem = struct {
    path: []const u8,
    /// completes "undo failed: clobber path .."
    reason: []const u8,
};

/// Check that every non-empty clobber path still holds the item that was put there.
/// Returns the first problem, or null if undo can go ahead.
pub fn preflight(cwd: WorkDir, info: ClobberInfo) !?Problem {
    const Item = struct { path: []const u8, inode: ?u64 };
    const items = [_]Item{
        .{ .path = info.clobber_trash_path, .inode = info.clobber_inode },
        .{ .path = info.clobber_backup_path, .inode = info.clobber_inode },
        .{ .path = info.clobber_backup_trash_path, .inode = info.clobber_backup_trash_inode },
    };
    for (items) |item| {
        if (item.path.len == 0) continue;
        const inode = try cwd.inodeOf(item.path) orelse return .{ .path = item.path, .reason = "missing" };
        const expected = item.inode orelse continue;
        if (inode != expected) return .{ .path = item.path, .reason = "was replaced by a different item" };
    }
    return null;
}

/// Reverse a clobber operation, restoring the original item at dest_path.
///
/// Trash clobber: move clobber_trash_path back to dest_path, delete trashinfo.
/// Backup clobber: move clobber_backup_path back to dest_path, then restore
/// the backup chain (backup-trash → backup) if recorded.
///
/// error.PathAlreadyExists when something is in the way, it is never replaced.
pub fn execute(cwd: WorkDir, dest_path: []const u8, info: ClobberInfo) !void {
    if (info.clobber_trash_path.len > 0) {
        try cwd.movePreserve(info.clobber_trash_path, dest_path);
        if (info.clobber_trashinfo_path.len > 0) {
            cwd.dir.deleteFile(cwd.io, info.clobber_trashinfo_path) catch {};
        }
    } else if (info.clobber_backup_path.len > 0) {
        try cwd.movePreserve(info.clobber_backup_path, dest_path);
        if (info.clobber_backup_trash_path.len > 0) {
            try cwd.movePreserve(info.clobber_backup_trash_path, info.clobber_backup_path);
            if (info.clobber_backup_trashinfo_path.len > 0) {
                cwd.dir.deleteFile(cwd.io, info.clobber_backup_trashinfo_path) catch {};
            }
        }
    }
}
