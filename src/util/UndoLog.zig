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

        /// Serialize entries and write to the log file. Goes through a temp file and a
        /// rename, so a full disk or a crash leaves the old log instead of a cut off one.
        pub fn write(io: Io, log_path: [:0]const u8, entries: []const Entry) !void {
            var atomic_file = Io.Dir.cwd().createFileAtomic(io, log_path, .{ .replace = true }) catch
                return error.UndoLogWriteFailed;
            defer atomic_file.deinit(io);
            var write_buffer: [4 * 1024]u8 = undefined;
            var writer = atomic_file.file.writer(io, &write_buffer);
            std.zon.stringify.serialize(entries, .{}, &writer.interface) catch
                return error.UndoLogWriteFailed;
            writer.interface.flush() catch return error.UndoLogWriteFailed;
            atomic_file.replace(io) catch return error.UndoLogWriteFailed;
        }

        /// Add an entry for a command that just did its work. Never fails, because it is too
        /// late for that, but says so: without a new entry --undo would undo an older command.
        pub fn record(allocator: Allocator, io: Io, environ: *const util.env.Map, log_filename: []const u8, files: []const FileEntry) void {
            const was_reset = recordOrFail(allocator, io, environ, log_filename, files) catch |err| {
                util.log("warning: could not save undo history ({t}), --undo will not undo this", .{err});
                return;
            };
            if (was_reset) util.log("warning: undo history was corrupt and has been reset", .{});
        }

        fn recordOrFail(allocator: Allocator, io: Io, environ: *const util.env.Map, log_filename: []const u8, files: []const FileEntry) !bool {
            const log_path = try logPath(allocator, io, environ, log_filename);
            return appendAndSave(allocator, io, log_path, files);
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
