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

/// ensures the original_path is an absolute path and write trashinfo content to the writer.
/// Path is percent-encoded and DeletionDate is written, per the freedesktop trash spec,
/// so other trash tools on linux read these files correctly.
pub fn writeContent(w: *std.Io.Writer, io: std.Io, original_path: []const u8, inode: ?u64) !void {
    var absolute_path_sa = util.StackFilepathAllocator.empty;
    const revert_path = try util.dirpath.cwdAbsoluteFilepath(
        absolute_path_sa.allocatorInvalidatePrevious(),
        io,
        original_path,
    );
    try w.writeAll("[Trash Info]\nPath=");
    try writePathEncoded(w, revert_path);
    // Zig std has no time zone database, so the date is UTC rather than local time.
    const now = std.Io.Clock.real.now(io);
    const seconds: u64 = @intCast(@max(0, @divFloor(now.nanoseconds, std.time.ns_per_s)));
    try writeDate(w, seconds);
    if (inode) |value| try w.print("\n" ++ INODE_KEY ++ "{d}", .{value});
    try w.flush();
}

fn writeDate(w: *std.Io.Writer, seconds: u64) !void {
    const epoch_seconds = std.time.epoch.EpochSeconds{ .secs = seconds };
    const year_day = epoch_seconds.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_seconds = epoch_seconds.getDaySeconds();
    try w.print("\nDeletionDate={d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u8, month_day.day_index) + 1,
        day_seconds.getHoursIntoDay(),
        day_seconds.getMinutesIntoHour(),
        day_seconds.getSecondsIntoMinute(),
    });
}

fn isPathByteUnreserved(char: u8) bool {
    if (std.ascii.isAlphanumeric(char)) return true;
    return switch (char) {
        '-', '.', '_', '~', '/' => true,
        else => false,
    };
}

/// percent-encode a path as the trash spec requires (RFC 2396 escaping, '/' kept)
pub fn writePathEncoded(w: *std.Io.Writer, path: []const u8) !void {
    for (path) |char| {
        if (isPathByteUnreserved(char)) {
            try w.writeByte(char);
        } else {
            try w.print("%{X:0>2}", .{char});
        }
    }
}

/// decode a percent-encoded Path= value. Invalid escapes are kept as written,
/// so a raw path from an older safeutils still decodes to itself when it has no '%'.
pub fn decodePath(allocator: Allocator, encoded: []const u8) ![]u8 {
    var result = try std.ArrayList(u8).initCapacity(allocator, encoded.len);
    var index: usize = 0;
    while (index < encoded.len) : (index += 1) {
        const char = encoded[index];
        if (char == '%' and index + 2 < encoded.len) {
            if (std.fmt.parseInt(u8, encoded[index + 1 .. index + 3], 16)) |byte| {
                result.appendAssumeCapacity(byte);
                index += 2;
                continue;
            } else |_| {}
        }
        result.appendAssumeCapacity(char);
    }
    return result.toOwnedSlice(allocator);
}

const t = std.testing;

test "TEST: trashinfo path encoding round trips spaces, percent and newline" {
    var buffer: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try writePathEncoded(&w, "/home/u/my file 50%.txt\n");
    try t.expectEqualStrings("/home/u/my%20file%2050%25.txt%0A", w.buffered());
    const decoded = try decodePath(t.allocator, w.buffered());
    defer t.allocator.free(decoded);
    try t.expectEqualStrings("/home/u/my file 50%.txt\n", decoded);
}

test "TEST: trashinfo decodePath keeps invalid escapes" {
    const decoded = try decodePath(t.allocator, "/a%zz/b%2");
    defer t.allocator.free(decoded);
    try t.expectEqualStrings("/a%zz/b%2", decoded);
}

test "TEST: trashinfo date is ISO 8601 without zone" {
    var buffer: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buffer);
    try writeDate(&w, 1_700_000_000);
    try t.expectEqualStrings("\nDeletionDate=2023-11-14T22:13:20", w.buffered());
}
