const std = @import("std");
const util = @import("../root.zig");

const Allocator = std.mem.Allocator;
const Io = std.Io;

/// Resolve the absolute path for an undo log file inside the XDG cache directory.
/// Creates the parent directory if it does not exist.
pub fn logPath(allocator: Allocator, io: Io, environ: *const util.env.Map, log_filename: []const u8) ![:0]const u8 {
    var cache_home_sa = util.StackFilepathAllocator.empty;
    const cache_home = try util.dirpath.xdgCacheHome(cache_home_sa.allocatorInvalidatePrevious(), environ);
    var dir_sa = util.StackFilepathAllocator.empty;
    const dir = try std.fs.path.join(dir_sa.allocatorInvalidatePrevious(), &.{ cache_home, "safeutils" });
    Io.Dir.cwd().createDirPath(io, dir) catch {};
    return util.fmtZ(allocator, "{s}/{s}", .{ dir, log_filename });
}

/// Generic undo log backed by a ZON file. Parameterized on the per-file
/// entry type so trash, move, and copy can share the same read/write logic.
pub fn UndoLog(comptime FileEntry: type) type {
    return struct {
        pub const Entry = struct {
            timestamp: i64,
            files: []const FileEntry,
        };

        pub const max_entries = 3;

        /// Read and parse the undo log. Returns an empty slice when the file
        /// is missing. Returns `error.UndoLogCorrupt` when the file exists
        /// but cannot be parsed.
        pub fn read(allocator: Allocator, io: Io, log_path: [:0]const u8) ![]const Entry {
            const file = Io.Dir.cwd().openFile(io, log_path, .{}) catch |err| switch (err) {
                error.FileNotFound => return &.{},
                else => return err,
            };
            defer file.close(io);

            var reader = file.reader(io, &.{});
            const content = reader.interface.allocRemainingAlignedSentinel(allocator, .unlimited, .of(u8), 0) catch
                return error.UndoLogCorrupt;
            if (content.len == 0) return &.{};
            var diagnostics: std.zon.parse.Diagnostics = undefined;
            return std.zon.parse.fromSlice([]const Entry, .{
                .gpa = allocator,
                .arena = allocator,
                .source = content,
                .diagnostics = &diagnostics,
            }) catch return error.UndoLogCorrupt;
        }

        /// Serialize entries and write to the log file.
        pub fn write(io: Io, log_path: [:0]const u8, entries: []const Entry) !void {
            const file = Io.Dir.cwd().createFile(io, log_path, .{}) catch
                return error.UndoLogWriteFailed;
            defer file.close(io);
            var write_buffer: [4 * 1024]u8 = undefined;
            var writer = file.writer(io, &write_buffer);
            std.zon.stringify.serialize(entries, .{}, &writer.interface) catch
                return error.UndoLogWriteFailed;
            writer.interface.flush() catch return error.UndoLogWriteFailed;
        }

        /// Read existing log, append a new entry, trim to max_entries, and
        /// write back. Intended for the happy-path after a successful command.
        /// Returns true if the existing log was corrupt and has been reset.
        pub fn appendAndSave(allocator: Allocator, io: Io, log_path: [:0]const u8, files: []const FileEntry) !bool {
            var was_corrupt = false;
            const existing = read(allocator, io, log_path) catch |err| switch (err) {
                error.UndoLogCorrupt => blk: {
                    was_corrupt = true;
                    break :blk &[_]Entry{};
                },
                else => return err,
            };
            const start = if (existing.len >= max_entries) existing.len - (max_entries - 1) else 0;
            const kept = existing[start..];

            var list = std.ArrayList(Entry).empty;
            try list.appendSlice(allocator, kept);
            try list.append(allocator, .{
                .timestamp = Io.Clock.real.now(io).toSeconds(),
                .files = files,
            });
            try write(io, log_path, list.items);
            return was_corrupt;
        }
    };
}
