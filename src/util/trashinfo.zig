const std = @import("std");
const util = @import("../root.zig");
const Allocator = std.mem.Allocator;

pub fn filepath(allocator: Allocator, environ: *const util.env.Map, filename: []const u8) ![]const u8 {
    var trash_dirpath_sa = util.StackFilepathAllocator.empty;
    const trash_dirpath = try util.dirpath.trashInfo(trash_dirpath_sa.allocatorInvalidatePrevious(), environ);

    return filepathAt(allocator, trash_dirpath, filename);
}

pub fn filepathAt(allocator: Allocator, info_dirpath: []const u8, filename: []const u8) ![]const u8 {
    var trashinfo_name_sa = util.StackFilenameAllocator.empty;
    const trashinfo_name = try util.fmt(
        trashinfo_name_sa.allocatorInvalidatePrevious(),
        "{s}.trashinfo",
        .{filename},
    );

    return std.fs.path.join(allocator, &.{
        info_dirpath,
        trashinfo_name,
    });
}

/// non-standard key, written on macOS: inode of the item in the trash
pub const INODE_KEY = "X-Safeutils-Inode=";

// TODO: add date
/// ensures the original_path is an absolute path and write trashinfo content to the writer
pub fn writeContent(w: *std.Io.Writer, io: std.Io, original_path: []const u8, inode: ?u64) !void {
    var absolute_path_sa = util.StackFilepathAllocator.empty;
    const revert_path = try util.dirpath.cwdAbsoluteFilepath(
        absolute_path_sa.allocatorInvalidatePrevious(),
        io,
        original_path,
    );
    try w.print(
        \\[Trash Info]
        \\Path={s}
    , .{revert_path});
    if (inode) |value| try w.print("\n" ++ INODE_KEY ++ "{d}", .{value});
    try w.flush();
}
