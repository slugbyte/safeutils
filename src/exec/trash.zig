const std = @import("std");
const util = @import("util");
const builtin = @import("builtin");
const build_option = @import("build_option");

const Allocator = std.mem.Allocator;
const WorkDir = util.WorkDir;
const Reporter = util.Reporter;
const FlagParser = util.FlagParser;
const NullByteDetectorWriter = util.NullByteDetectorWriter;
const TrashPaths = util.trash_paths.TrashPaths;

pub const help_msg =
    \\USAGE: trash files.. (--flags)
    \\  Move files to the trash.
    \\  Revert trash fetch back to where they came from.
    \\  Fetch trash files to current dir.
    \\
    \\  Undo:
    \\    -u --undo                 Undo the most recent trash operation.
    \\
    \\  Revert and Fetch:
    \\    -r --revert trashfile     Revert a trash file to its original location.
    \\    -f --fetch  trashfile     Fetch a trash file to the current directory.
    \\                              Fetch and Revert also manage .trashinfo files.
    \\                              linux: $XDG_DATA_HOME/Trash/info
    \\                              macOS: $XDG_CACHE_HOME/safeutils/trash
    \\
    \\    FZF:
    \\    -R --revert-fzf           Use fzf to revert a trash file.
    \\    -F --fetch-fzf            Use fzf to fetch a trash file to the current dir.
    \\
    \\    Prune:
    \\    --prune                   Delete .trashinfo files whose trash file is gone
    \\                              (trash emptied or restored outside safeutils), or,
    \\                              on macOS, was replaced by a different item.
    \\
    \\    FZF Preview Options: (Combine with --revert-fzf or --fetch-fzf)
    \\    --viu                  Add support for viu block image display in fzf preview.
    \\    --viu-width            Overwrite the width viu images are displayed at.
    \\    --fzf-preview-window   Overwrite the --preview-window fzf flag. (see fzf --help)
    \\
    \\  Other Flags:
    \\  --trash-dir             Override trash files dir. env: SAFEUTILS_TRASH_DIR
    \\  --trash-info-dir        Override trash info dir. env: SAFEUTILS_TRASH_INFO_DIR
    \\  -s --silent               Only print errors.
    \\  -v --version              Print version.
    \\  -h --help                 Display this help.
    \\
    \\  OPTIONAL DEPS:
    \\  fzf: https://github.com/junegunn/fzf (fuzzy find)
    \\  viu: https://github.com/atanunq/viu  (image preview)
;

const FZFMode = enum {
    Revert,
    Fetch,
};

const MAX_FZF_SELECTION_BYTES: usize = 1024 * 1024;

const UndoData = struct {
    original_path: []const u8,
    trash_path: []const u8,
    trashinfo_path: []const u8,
    /// inode of the trashed item, so undo never restores a different item that later
    /// took the same trash name. null in entries written before this field existed.
    inode: ?u64 = null,
};

const TrashUndoLog = util.UndoLog.UndoLog(UndoData);

pub fn main(init: std.process.Init) !void {
    // process arena -- freed on process exit
    const arena = init.arena.allocator();

    var ctx = try Context.init(arena, init);
    if (builtin.mode == .debug) ctx.debugPrint();
    if (ctx.reporter.isError()) {
        ctx.reporter.EXIT_WITH_REPORT(1);
    }

    if (ctx.flag_help) {
        util.log("{s}\n\n  Version:\n    {s}", .{ help_msg, build_option.version_line });
        ctx.reporter.EXIT_WITH_REPORT(0);
    }
    if (ctx.flag_version) {
        util.log("trash version: {s}", .{build_option.version_line});
        ctx.reporter.EXIT_WITH_REPORT(0);
    }

    if (ctx.flag_revert) |value| {
        return revertTrash(&ctx, value);
    }

    if (ctx.flag_fetch) |value| {
        return fetchTrash(&ctx, value);
    }

    if (ctx.flag_revert_fzf) {
        return fzfTrash(&ctx, .Revert);
    }

    if (ctx.flag_fetch_fzf) {
        return fzfTrash(&ctx, .Fetch);
    }

    if (ctx.flag_fzf_preview) |value| {
        return fzfPreview(&ctx, value);
    }

    if (ctx.flag_prune) {
        if (ctx.positionals.len > 0) {
            try ctx.reporter.pushError("--prune takes no arguments", .{});
            ctx.reporter.EXIT_WITH_REPORT(1);
        }
        return pruneTrash(&ctx);
    }

    if (ctx.flag_undo) {
        if (ctx.positionals.len > 0) {
            try ctx.reporter.pushError("--undo takes no arguments", .{});
            ctx.reporter.EXIT_WITH_REPORT(1);
        }
        return undoTrash(&ctx);
    }

    if (ctx.positionals.len == 0) {
        util.log("USAGE: trash [file]...", .{});
        std.process.exit(1);
    }

    var undo_files = std.ArrayList(UndoData).empty;
    var success_count: usize = 0;
    var fail_count: usize = 0;
    for (ctx.positionals) |path_input| {
        // `link/` names the dir behind the symlink, and trashing that would leave the link
        // dangling. Tab completion adds the slash, so take it as the link itself.
        const path = WorkDir.trimTrailingSlashes(path_input);
        if (WorkDir.isDotPath(path)) {
            fail_count +|= 1;
            try ctx.reporter.pushWarning("refusing to trash '.' or '..': ({s})", .{path_input});
            continue;
        }

        const stat_or_null = ctx.cwd.statNoFollow(path) catch |err| {
            fail_count +|= 1;
            try ctx.reporter.pushWarning("{t}, unable to trash: ({s})", .{ err, path });
            continue;
        };
        const stat = stat_or_null orelse {
            try ctx.reporter.pushWarning("file not found: ({s})", .{path});
            continue;
        };

        // Capture absolute original path before trashing.
        const original_path = try ctx.cwd.absolutePathZ(ctx.arena, path);

        const trash_path = ctx.cwd.trashAt(ctx.arena, ctx.trash_paths, path, stat.kind) catch |err| switch (err) {
            error.OutOfMemory => return err,
            // One item that can't be trashed (permissions, name length) must not stop the rest.
            else => {
                fail_count +|= 1;
                try ctx.reporter.pushWarning("{t}, unable to trash: ({s})", .{ err, path });
                continue;
            },
            error.TrashFileKindNotSupported => {
                fail_count +|= 1;
                try ctx.reporter.pushWarning("trash does not support '{t}' files, unable to trash: ({s})", .{ stat.kind, path });
                continue;
            },
            error.SystemTrashFailed => {
                fail_count +|= 1;
                try ctx.reporter.pushWarning("{s} failed, unable to trash: ({s})", .{ util.WorkDir.MACOS_TRASH_EXE, path });
                continue;
            },
            error.SystemTrashOutputUnrecognized => {
                success_count +|= 1;
                try ctx.reporter.pushWarning("trashed but could not read where to, undo will skip: ({s})", .{path});
                continue;
            },
        };

        // Record undo metadata for this file.
        const abs_trash_path = try ctx.cwd.absolutePathZ(ctx.arena, trash_path);
        const abs_trashinfo_path = try ctx.cwd.trashinfoPathAt(ctx.arena, ctx.trash_paths, trash_path);
        try undo_files.append(ctx.arena, .{
            .original_path = original_path,
            .trash_path = abs_trash_path,
            .trashinfo_path = abs_trashinfo_path,
            .inode = try ctx.cwd.inodeOf(abs_trash_path),
        });

        success_count +|= 1;
        if (!ctx.flag_silent) util.log("{s} > $trash/{s}", .{ path, std.fs.path.basename(trash_path) });
    }
    if (fail_count > 0) {
        try ctx.reporter.pushWarning("{d} files failed to trash. trashed {d}/{d} files.", .{ fail_count, success_count, success_count + fail_count });
    }
    if (ctx.reporter.isWarning() and undo_files.items.len > 0) {
        // --undo would otherwise quietly undo an older command.
        try ctx.reporter.pushWarning("not saved for --undo, because not every file was trashed", .{});
    }
    ctx.reporter.report();
    if (success_count > 1 and fail_count == 0) {
        util.log("trashed {d}/{d} files", .{ success_count, success_count + fail_count });
    }

    const status: u8 = if (ctx.reporter.isError() or ctx.reporter.isWarning()) 1 else 0;

    // Only persist undo log when the entire command succeeded.
    if (status == 0 and undo_files.items.len > 0) {
        TrashUndoLog.record(ctx.arena, ctx.io, ctx.cwd.environ, "trash-undo.zon", undo_files.items);
    }

    // Not EXIT_WITH_REPORT, the warnings are already printed above.
    std.process.exit(status);
}

pub const RevertInfo = struct {
    trash_path: []const u8,
    trash_stat: std.Io.File.Stat,
    trashinfo_path: []const u8,
    revert_path: []const u8,
    /// if trash_stat is a link this describes where it links to
    trash_link: ?[]const u8,

    pub fn init(ctx: *Context, trash_name: []const u8) !RevertInfo {
        const basename = std.fs.path.basename(trash_name);
        const trash_path = try std.fs.path.join(ctx.arena, &.{
            ctx.trash_paths.files_dir,
            basename,
        });
        const trashinfo_path = try util.trashinfo.filepathAt(ctx.arena, ctx.trash_paths.info_dir, basename);

        const link_buffer = try ctx.arena.alloc(u8, std.fs.max_path_bytes);
        const trash_link = ctx.cwd.readLink(trash_path, link_buffer) catch null;
        const trash_stat = try ctx.cwd.statNoFollow(trash_path);
        const trashinfo_stat = try ctx.cwd.statNoFollow(trashinfo_path);

        if (trash_stat == null) {
            try ctx.reporter.pushError("trash file not found: ({s})", .{trash_path});
        }
        if (trashinfo_stat == null) {
            try ctx.reporter.pushError("trashinfo file not found: ({s})", .{trashinfo_path});
        }
        if (ctx.reporter.isError()) {
            ctx.reporter.EXIT_WITH_REPORT(1);
        }

        const trashinfo = try Trashinfo.parse(ctx.arena, try ctx.cwd.filepathRead(ctx.arena, trashinfo_path));
        const revert_path = trashinfo.revert_path orelse {
            try ctx.reporter.pushError("trashinfo missing Path= entry: ({s})", .{trashinfo_path});
            ctx.reporter.EXIT_WITH_REPORT(1);
        };
        if (trashinfo.isStaleFor(trash_stat.?)) {
            try ctx.reporter.pushError("trashinfo is stale, the trash file was replaced: ({s})", .{trashinfo_path});
            ctx.reporter.EXIT_WITH_REPORT(1);
        }

        return .{
            .trash_path = trash_path,
            .trash_stat = trash_stat.?,
            .trashinfo_path = trashinfo_path,
            .revert_path = revert_path,
            .trash_link = trash_link,
        };
    }
};

/// parsed .trashinfo content
const Trashinfo = struct {
    revert_path: ?[]const u8 = null,
    /// macOS only, inode of the trash file when it was trashed
    inode: ?u64 = null,

    fn parse(arena: Allocator, content: []const u8) !Trashinfo {
        var result: Trashinfo = .{};
        var iter_lines = std.mem.splitScalar(u8, content, '\n');
        while (iter_lines.next()) |line_raw| {
            // Only strip CR: a path may really begin or end with a space.
            const line = std.mem.trimEnd(u8, line_raw, "\r");
            if (result.revert_path == null and line.len > 5 and util.startsWithIgnoreCase(line, "path=")) {
                // Path= is percent-encoded per the trash spec (other tools write "my%20file").
                result.revert_path = try util.trashinfo.decodePath(arena, line[5..]);
            } else if (std.mem.startsWith(u8, line, util.trashinfo.INODE_KEY)) {
                result.inode = std.fmt.parseInt(u64, util.trim(line[util.trashinfo.INODE_KEY.len..]), 10) catch null;
            }
        }
        return result;
    }

    /// the trash file is not the item this trashinfo was written for
    fn isStaleFor(self: Trashinfo, trash_stat: std.Io.File.Stat) bool {
        const inode = self.inode orelse return false;
        return inode != @as(u64, @intCast(trash_stat.inode));
    }
};

pub fn fzfPreview(ctx: *Context, trash_name: []const u8) !void {
    const revert_info = try RevertInfo.init(ctx, trash_name);
    var stdout_buffer: [4 * 1024]u8 = undefined;
    var stdout = std.Io.File.stdout().writer(ctx.io, &stdout_buffer);
    defer stdout.interface.flush() catch {};
    try stdout.interface.print("-----------------------------------------------------\n", .{});
    try stdout.interface.print("Path: {s}\n", .{revert_info.revert_path});
    try stdout.interface.print("Kind: {t}\n", .{revert_info.trash_stat.kind});
    if (revert_info.trash_stat.kind == .file) {
        try stdout.interface.print("Size: {d}\n", .{revert_info.trash_stat.size});
    }
    try stdout.interface.print("-----------------------------------------------------\n", .{});

    switch (revert_info.trash_stat.kind) {
        else => {},
        .sym_link => {
            var path_buffer: util.FilepathBuffer = undefined;
            const link = try ctx.cwd.readLink(revert_info.trash_path, &path_buffer);
            try stdout.interface.print("links to: {s}/\n", .{link});
        },
        .directory => {
            var dir = try ctx.cwd.dir.openDir(ctx.io, revert_info.trash_path, .{ .iterate = true });
            defer dir.close(ctx.io);

            try stdout.interface.print("{s}/\n", .{std.fs.path.basename(revert_info.trash_path)});
            var iter = dir.iterate();
            var total_count: usize = 0;

            const max_display = 20;
            const Entry = struct { name: [std.fs.max_name_bytes]u8, name_len: usize, stat: ?std.Io.File.Stat };
            var entries: [max_display]Entry = undefined;
            var display_count: usize = 0;

            while (try iter.next(ctx.io)) |entry| {
                if (display_count < max_display) {
                    // statFile follows symlinks, so dangling symlinks will fail with
                    // FileNotFound. Catch all stat errors and show the entry without
                    // size/kind info rather than crashing the preview.
                    const entry_stat: ?std.Io.File.Stat = dir.statFile(ctx.io, entry.name, .{}) catch null;
                    var name_buf: [std.fs.max_name_bytes]u8 = undefined;
                    @memcpy(name_buf[0..entry.name.len], entry.name);
                    entries[display_count] = .{ .name = name_buf, .name_len = entry.name.len, .stat = entry_stat };
                    display_count += 1;
                }
                total_count += 1;
            }

            // Draw tree: we collect entries first because Dir.Iterator.index and
            // end_index are internal buffer byte offsets, not entry counts. They
            // only reflect the current kernel readdir buffer batch, so comparing
            // them cannot reliably detect the last directory entry.
            for (entries[0..display_count], 0..) |entry, i| {
                const is_last = i == display_count - 1 and total_count <= max_display;
                const prefix: []const u8 = if (is_last) "  └─ " else "  ├─ ";
                if (entry.stat) |stat| {
                    try stdout.interface.print("{s}({t} {d}) {s}\n", .{ prefix, stat.kind, stat.size, entry.name[0..entry.name_len] });
                } else {
                    try stdout.interface.print("{s}(? ?) {s}\n", .{ prefix, entry.name[0..entry.name_len] });
                }
            }
            if (total_count > max_display) {
                try stdout.interface.print("  ...\n", .{});
            }
            try stdout.interface.print("  {d} children\n", .{total_count});
        },
        .file => {
            const file = try ctx.cwd.filepathOpen(revert_info.trash_path, .{});
            defer file.close(ctx.io);
            var reader = file.reader(ctx.io, &.{});
            var null_detector_buffer: [1024]u8 = undefined;
            var null_detector = try NullByteDetectorWriter.init(&null_detector_buffer);
            _ = reader.interface.streamRemaining(&null_detector.interface) catch {};
            // Bytes are only scanned on drain, so flush to scan the final partial buffer.
            null_detector.interface.flush() catch {};

            // fzf --preview doenst pass a tty as stdout so we caint use util.term.winwidth to set the
            // viu width. my workaroud is that i pass a --viu-width flag when seting the --preview command
            // and trash -F and -R do have access to a tty so they just get winwidth.col to pass along
            const width = if (ctx.flag_fzf_preview_viu_width) |width| try util.fmt(ctx.arena, "{d}", .{width}) else "50";
            if (null_detector.contains_null) {
                const is_image = util.endsWithAnyIgnoreCase(revert_info.revert_path, &.{ ".png", ".gif", ".jpg", ".jpeg" });
                if (ctx.flag_fzf_preview_viu and is_image and try util.exec.exists(ctx.io, "viu")) {
                    var viu = try util.exec.spawn(ctx.io, .{
                        .stdout = .pipe,
                        .args = &.{
                            "viu",
                            "-w",
                            width,
                            "-b",
                            util.trim(revert_info.trash_path),
                        },
                    });
                    var viu_reader = viu.stdout.?.readerStreaming(ctx.io, &.{});
                    _ = try viu_reader.interface.streamRemaining(&stdout.interface);
                    viu.stdout.?.close(ctx.io);
                    viu.stdout = null;
                    _ = try viu.wait(ctx.io);
                } else {
                    _ = try stdout.interface.write("binary data\n");
                }
            } else {
                try reader.seekTo(0);
                _ = reader.interface.streamRemaining(&stdout.interface) catch {};
            }
        },
    }
}

/// trash_name gets basenamed, so it can be a path (but the dirname will be ignored).
pub fn revertTrash(ctx: *Context, trash_name: []const u8) !void {
    const revert_info = try RevertInfo.init(ctx, trash_name);
    if (try ctx.cwd.statNoFollow(revert_info.revert_path) != null) {
        try ctx.reporter.pushError("revert dest already exists: ({s})", .{revert_info.revert_path});
        ctx.reporter.EXIT_WITH_REPORT(1);
    }
    // The trash spec stores a relative path in the trash of another volume. Taking it as
    // relative to the cwd would restore to a place the item never was.
    if (!std.fs.path.isAbsolute(revert_info.revert_path)) {
        try ctx.reporter.pushError("trashinfo Path= is not absolute: ({s}), use --fetch instead", .{revert_info.revert_path});
        ctx.reporter.EXIT_WITH_REPORT(1);
    }
    if (std.fs.path.dirname(revert_info.revert_path)) |parent| {
        if (!try isDir(ctx, parent)) {
            try ctx.reporter.pushError("revert parent directory missing: ({s}), create it or use --fetch", .{parent});
            ctx.reporter.EXIT_WITH_REPORT(1);
        }
    }
    try ctx.cwd.movePreserve(revert_info.trash_path, revert_info.revert_path);
    try ctx.cwd.dir.deleteFile(ctx.io, revert_info.trashinfo_path);
    forgetUndo(ctx, revert_info);
    util.log("restored: {s}", .{revert_info.revert_path});
    return;
}

/// Take an item that just left the trash out of the undo log. --undo could not restore it any
/// more, and would fail on it instead of undoing what was trashed before it.
fn forgetUndo(ctx: *Context, revert_info: RevertInfo) void {
    forgetUndoOrFail(ctx, revert_info) catch |err| {
        util.log("warning: could not update undo history ({t})", .{err});
    };
}

fn forgetUndoOrFail(ctx: *Context, revert_info: RevertInfo) !void {
    const log_path = try util.UndoLog.logPath(ctx.arena, ctx.io, ctx.cwd.environ, "trash-undo.zon");
    const entries = try TrashUndoLog.read(ctx.arena, ctx.io, log_path);
    const trash_path = try ctx.cwd.absolutePathZ(ctx.arena, revert_info.trash_path);
    const inode: u64 = @intCast(revert_info.trash_stat.inode);

    var is_changed = false;
    var kept_entries = std.ArrayList(TrashUndoLog.Entry).empty;
    for (entries) |entry| {
        var kept_files = std.ArrayList(UndoData).empty;
        for (entry.files) |file| {
            // Trash names are used again, so an older entry can have the same path.
            const is_same_item = std.mem.eql(u8, file.trash_path, trash_path) and (file.inode orelse inode) == inode;
            if (is_same_item) {
                is_changed = true;
            } else {
                try kept_files.append(ctx.arena, file);
            }
        }
        if (kept_files.items.len == 0) continue;
        try kept_entries.append(ctx.arena, .{ .timestamp = entry.timestamp, .files = kept_files.items });
    }
    if (is_changed) try TrashUndoLog.write(ctx.io, log_path, kept_entries.items);
}

/// true when `path` is a dir. Follows symlinks: a parent like /tmp is one on macOS.
fn isDir(ctx: *Context, path: []const u8) !bool {
    const stat = try ctx.cwd.stat(path) orelse return false;
    return stat.kind == .directory;
}

/// trash_name gets basenamed, so it can be a path (but the dirname will be ignored).
pub fn fetchTrash(ctx: *Context, trash_name: []const u8) !void {
    const revert_info = try RevertInfo.init(ctx, trash_name);
    const fetch_basename = std.fs.path.basename(revert_info.revert_path);
    if (try ctx.cwd.statNoFollow(fetch_basename) != null) {
        try ctx.reporter.pushError("fetch dest already exists: (./{s})", .{fetch_basename});
        ctx.reporter.EXIT_WITH_REPORT(1);
    }
    try ctx.cwd.movePreserve(revert_info.trash_path, fetch_basename);
    try ctx.cwd.dir.deleteFile(ctx.io, revert_info.trashinfo_path);
    forgetUndo(ctx, revert_info);
    util.log("fetched: ./{s}", .{fetch_basename});
    return;
}

/// delete .trashinfo files in the info dir that no longer describe an item in
/// the trash: the trash file is gone, or (macOS) its inode does not match.
pub fn pruneTrash(ctx: *Context) !void {
    var info_dir = ctx.cwd.dir.openDir(ctx.io, ctx.trash_paths.info_dir, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => {
            if (!ctx.flag_silent) util.log("pruned 0 trashinfo files", .{});
            return;
        },
        else => return err,
    };
    defer info_dir.close(ctx.io);

    // collect first, deleting while iterating is not safe
    var dead_list = std.ArrayList([]const u8).empty;
    var iter = info_dir.iterate();
    while (try iter.next(ctx.io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.name, ".trashinfo")) continue;
        const trash_name = entry.name[0 .. entry.name.len - ".trashinfo".len];
        if (trash_name.len == 0) continue;

        const trash_path = try std.fs.path.join(ctx.arena, &.{ ctx.trash_paths.files_dir, trash_name });
        const is_dead = if (try ctx.cwd.statNoFollow(trash_path)) |trash_stat| blk: {
            const trashinfo_path = try std.fs.path.join(ctx.arena, &.{ ctx.trash_paths.info_dir, entry.name });
            const trashinfo = try Trashinfo.parse(ctx.arena, try ctx.cwd.filepathRead(ctx.arena, trashinfo_path));
            break :blk trashinfo.isStaleFor(trash_stat);
        } else true;

        if (is_dead) try dead_list.append(ctx.arena, try ctx.arena.dupe(u8, entry.name));
    }

    for (dead_list.items) |name| {
        try info_dir.deleteFile(ctx.io, name);
        if (!ctx.flag_silent) util.log("pruned: {s}", .{name});
    }
    if (!ctx.flag_silent) util.log("pruned {d} trashinfo files", .{dead_list.items.len});
}

pub fn undoTrash(ctx: *Context) !void {
    const log_path = try util.UndoLog.logPath(ctx.arena, ctx.io, ctx.cwd.environ, "trash-undo.zon");
    const entries = TrashUndoLog.read(ctx.arena, ctx.io, log_path) catch |err| switch (err) {
        error.UndoLogCorrupt => {
            try TrashUndoLog.write(ctx.io, log_path, &.{});
            util.log("warning: undo history was corrupt and has been reset", .{});
            util.log("nothing to undo", .{});
            return;
        },
        else => return err,
    };
    if (entries.len == 0) {
        util.log("nothing to undo", .{});
        return;
    }
    const files = entries[entries.len - 1].files;

    // Pre-flight: validate every restore target before moving anything.
    var preflight_ok = true;
    for (files, 0..) |file, index| {
        if (try ctx.cwd.statNoFollow(file.trash_path)) |trash_stat| {
            if (file.inode) |inode| {
                if (inode != @as(u64, @intCast(trash_stat.inode))) {
                    try ctx.reporter.pushError("undo failed: trash file was replaced by a different item: ({s})", .{file.trash_path});
                    preflight_ok = false;
                }
            }
        } else {
            try ctx.reporter.pushError("undo failed: trash file missing: ({s})", .{file.trash_path});
            preflight_ok = false;
        }
        if (try ctx.cwd.statNoFollow(file.original_path) != null) {
            try ctx.reporter.pushError("undo failed: original path already exists: ({s})", .{file.original_path});
            preflight_ok = false;
        }
        if (std.fs.path.dirname(file.original_path)) |parent| {
            if (!try isDir(ctx, parent) and !isRestoredBy(files[index + 1 ..], parent)) {
                try ctx.reporter.pushError("undo failed: parent directory missing: ({s})", .{parent});
                preflight_ok = false;
            }
        }
    }
    if (!preflight_ok) {
        ctx.reporter.EXIT_WITH_REPORT(1);
    }

    // Execute: restore each file to its original location. In reverse order, so a dir that
    // was trashed after one of its children is back before that child.
    var restore_index = files.len;
    while (restore_index > 0) {
        restore_index -= 1;
        const file = files[restore_index];
        try ctx.cwd.movePreserve(file.trash_path, file.original_path);
        if (file.trashinfo_path.len > 0) {
            ctx.cwd.dir.deleteFile(ctx.io, file.trashinfo_path) catch {};
        }
        if (!ctx.flag_silent) util.log("restored: {s}", .{file.original_path});
    }

    // Remove the entry from the log only after successful undo.
    try TrashUndoLog.write(ctx.io, log_path, entries[0 .. entries.len - 1]);
}

/// true when restoring one of `files` brings back `dir`
fn isRestoredBy(files: []const UndoData, dir: []const u8) bool {
    for (files) |file| {
        if (std.mem.eql(u8, dir, file.original_path)) return true;
        if (WorkDir.isPathInside(dir, file.original_path)) return true;
    }
    return false;
}

/// POSIX single-quote `value` (`'` becomes `'\''`). fish accepts the same form.
fn appendShellQuoted(arena: Allocator, list: *std.ArrayList(u8), value: []const u8) !void {
    try list.append(arena, '\'');
    for (value) |char| {
        if (char == '\'') {
            try list.appendSlice(arena, "'\\''");
        } else {
            try list.append(arena, char);
        }
    }
    try list.append(arena, '\'');
}

test "TEST: appendShellQuoted wraps and escapes single quotes" {
    var list = std.ArrayList(u8).empty;
    defer list.deinit(std.testing.allocator);
    try appendShellQuoted(std.testing.allocator, &list, "/tmp/it's; rm x");
    try std.testing.expectEqualStrings("'/tmp/it'\\''s; rm x'", list.items);
}

pub fn fzfTrash(ctx: *Context, fzf_mode: FZFMode) !void {
    if (!try util.term.isTTY(ctx.io)) {
        try ctx.reporter.pushError("fzf needs stdout to be a tty", .{});
        ctx.reporter.EXIT_WITH_REPORT(1);
    }
    var trash_dir = try ctx.cwd.dir.openDir(ctx.io, ctx.trash_paths.files_dir, .{ .iterate = true });
    defer trash_dir.close(ctx.io);

    var fzf_option_list = std.ArrayList(u8).empty;
    var iter = trash_dir.iterate();
    while (try iter.next(ctx.io)) |entry| {
        // fzf does not print bytes that are not UTF-8 back unchanged, so the selected name
        // would not be found. macOS puts non-ASCII in its own screenshot names, keep those.
        if (!std.unicode.utf8ValidateSlice(entry.name)) continue;

        const trashinfo_path = try ctx.cwd.trashinfoPathAt(ctx.arena, ctx.trash_paths, entry.name);
        if (trashinfo_path.len > 0) {
            // skip stale macOS trashinfo, its item is gone and a new one took the name
            if (builtin.os.tag == .macos) {
                const trash_entry_path = try std.fs.path.join(ctx.arena, &.{ ctx.trash_paths.files_dir, entry.name });
                const trash_stat = try ctx.cwd.statNoFollow(trash_entry_path) orelse continue;
                const trashinfo = try Trashinfo.parse(ctx.arena, try ctx.cwd.filepathRead(ctx.arena, trashinfo_path));
                if (trashinfo.isStaleFor(trash_stat)) continue;
            }
            try fzf_option_list.appendSlice(ctx.arena, entry.name);
            // A name can hold a newline, but never a NUL.
            try fzf_option_list.append(ctx.arena, 0);
        }
    }

    const winsize = try util.term.winsize();
    const fzf_prompt = switch (fzf_mode) {
        .Fetch => "fetch> ",
        .Revert => "revert> ",
    };
    const preview_horizontal = winsize.col < 170;
    const preview_command_viu_flags: []const u8 = blk: {
        if (ctx.flag_fzf_preview_viu) {
            if (!(try util.exec.exists(ctx.io, "viu"))) {
                try ctx.reporter.pushError("--viu requires viu to be installed", .{});
                ctx.reporter.EXIT_WITH_REPORT(1);
            }
            const viu_width_default: usize = if (preview_horizontal) winsize.col else @intFromFloat(@as(f32, @floatFromInt(winsize.col)) * 0.6);
            const viu_width = ctx.flag_fzf_preview_viu_width orelse viu_width_default;
            break :blk try util.fmt(ctx.arena, "--viu --viu-width {d}", .{viu_width});
        } else {
            break :blk "";
        }
    };
    const preview_command_trash_flags: []const u8 = blk: {
        var flags = std.ArrayList(u8).empty;
        // fzf runs --preview through $SHELL, so quote paths to keep spaces and
        // shell syntax in a dir name from splitting or running as commands.
        if (ctx.flag_trash_dir) |path| {
            try flags.appendSlice(ctx.arena, " --trash-dir ");
            try appendShellQuoted(ctx.arena, &flags, path);
        }
        if (ctx.flag_trash_info_dir) |path| {
            try flags.appendSlice(ctx.arena, " --trash-info-dir ");
            try appendShellQuoted(ctx.arena, &flags, path);
        }
        break :blk flags.items;
    };
    const preview_command = try util.fmt(ctx.arena, "trash --fzf-preview {{}} {s}{s}", .{ preview_command_viu_flags, preview_command_trash_flags });
    const preview_window_default = if (preview_horizontal) "top:80%" else "right:60%";
    const preview_window = ctx.flag_fzf_preview_window orelse preview_window_default;
    var child = try util.exec.spawn(ctx.io, .{
        .stdin = .pipe,
        .stdout = .pipe,
        .args = &.{
            "fzf",
            "-m",
            "--read0",
            "--print0",
            "--style",
            "minimal",
            "--prompt",
            fzf_prompt,
            "--preview",
            preview_command,
            "--preview-window",
            preview_window,
        },
    });
    try child.stdin.?.writeStreamingAll(ctx.io, std.mem.trimEnd(u8, fzf_option_list.items, &.{0}));
    child.stdin.?.close(ctx.io);
    child.stdin = null;
    var child_stdout_reader = child.stdout.?.readerStreaming(ctx.io, &.{});
    const selection = child_stdout_reader.interface.allocRemaining(ctx.arena, .limited(MAX_FZF_SELECTION_BYTES)) catch |err| switch (err) {
        error.ReadFailed => return child_stdout_reader.err.?,
        error.StreamTooLong => {
            try ctx.reporter.pushError(
                "fzf selection output exceeded {d} bytes; reduce selected items or narrow the query",
                .{MAX_FZF_SELECTION_BYTES},
            );
            ctx.reporter.EXIT_WITH_REPORT(1);
        },
        else => return err,
    };
    const term = try child.wait(ctx.io);

    switch (term) {
        .exited => |code| switch (code) {
            0 => {},
            // fzf exit 1 = no match, 130 = interrupted (Ctrl+C / ESC)
            1, 130 => return,
            // fzf exit 2 = error
            else => {
                try ctx.reporter.pushError("fzf exited with error code {d}", .{code});
                ctx.reporter.EXIT_WITH_REPORT(1);
            },
        },
        else => {
            try ctx.reporter.pushError("fzf terminated abnormally", .{});
            ctx.reporter.EXIT_WITH_REPORT(1);
        },
    }

    // Not trimmed: a name can begin or end with a space.
    var iter_path = std.mem.tokenizeScalar(u8, selection, 0);
    while (iter_path.next()) |p| {
        switch (fzf_mode) {
            .Fetch => try fetchTrash(ctx, p),
            .Revert => try revertTrash(ctx, p),
        }
    }
    return;
}

const Context = struct {
    arena: Allocator,
    io: std.Io,
    reporter: Reporter,
    cwd: WorkDir,
    trash_paths: TrashPaths = undefined,

    args: util.ArgIterator = undefined,
    positionals: [][:0]const u8 = undefined,
    flag_help: bool = false,
    flag_undo: bool = false,
    flag_prune: bool = false,
    flag_revert: ?[:0]const u8 = null,
    flag_revert_fzf: bool = false,
    flag_fetch: ?[:0]const u8 = null,
    flag_fetch_fzf: bool = false,
    flag_fzf_preview: ?[:0]const u8 = null,
    flag_fzf_preview_viu: bool = false,
    flag_fzf_preview_viu_width: ?usize = null,
    flag_fzf_preview_window: ?[:0]const u8 = null,
    flag_trash_dir: ?[:0]const u8 = null,
    flag_trash_info_dir: ?[:0]const u8 = null,
    flag_version: bool = false,
    flag_silent: bool = false,
    flag_parser: FlagParser = .{
        .parseFn = Context.implParseFn,
        .setProgramPathFn = FlagParser.noopSetProgramPath,
        .setArgIteratorFn = FlagParser.autoSetArgIterator(Context, "flag_parser", "args"),
        .setPositionalListFn = FlagParser.autoSetPositionalList(Context, "flag_parser", "positionals"),
    },

    pub fn init(arena: Allocator, process: std.process.Init) !Context {
        var result = Context{
            .arena = arena,
            .io = process.io,
            .cwd = WorkDir.cwd(process.io, process.environ_map),
            .reporter = Reporter.init(arena),
        };
        try result.flag_parser.parseProcessArgs(arena, process.minimal.args);

        // Mode flags are mutually exclusive.
        var mode_count: u8 = 0;
        if (result.flag_undo) mode_count += 1;
        if (result.flag_prune) mode_count += 1;
        if (result.flag_revert != null) mode_count += 1;
        if (result.flag_fetch != null) mode_count += 1;
        if (result.flag_revert_fzf) mode_count += 1;
        if (result.flag_fetch_fzf) mode_count += 1;
        if (result.flag_fzf_preview != null) mode_count += 1;
        if (mode_count > 1) {
            try result.reporter.pushError("--undo, --prune, --revert, --fetch, --revert-fzf, --fetch-fzf, and --fzf-preview are mutually exclusive", .{});
        }

        // These used to be ignored, which looked like they were restored too.
        const takes_no_positionals = result.flag_revert != null or result.flag_fetch != null or
            result.flag_revert_fzf or result.flag_fetch_fzf or result.flag_fzf_preview != null;
        if (takes_no_positionals and result.positionals.len > 0) {
            try result.reporter.pushError("unexpected argument: ({s}), --revert and --fetch take one trash file", .{result.positionals[0]});
        }

        result.trash_paths = util.trash_paths.resolve(arena, process.environ_map, .{
            .cli_trash_dir = result.flag_trash_dir,
            .cli_trash_info_dir = result.flag_trash_info_dir,
        }) catch |err| switch (err) {
            error.InvalidTrashFilesDir => {
                try result.reporter.pushError("--trash-dir must include a parent directory", .{});
                return result;
            },
            else => return err,
        };
        return result;
    }

    pub fn debugPrint(self: *Context) void {
        std.debug.print("---------------------------------------------------------------------------------\n", .{});
        util.debugPrintArgIterator(&self.args, "ARGS", true);
        util.debugPrintPositionalList(self.positionals, "POSITIONALS");
        util.debugPrintFlagFields(Context, self.*);
        std.debug.print("---------------------------------------------------------------------------------\n", .{});
    }

    const Flags = enum {
        @"--help",
        h,
        @"--version",
        v,
        @"--silent",
        s,
        @"--undo",
        u,
        @"--prune",
        @"--fetch",
        f,
        @"--fetch-fzf",
        F,
        @"--revert",
        r,
        @"--revert-fzf",
        R,
        @"--fzf-preview",
        @"--fzf-preview-window",
        @"--trash-dir",
        @"--trash-info-dir",
        @"--viu",
        @"--viu-width",
    };

    pub fn implParseFn(flag_parser: *FlagParser, arg: [:0]const u8, iter: *util.ArgIterator) FlagParser.Error!FlagParser.ArgType {
        var self: *Context = @fieldParentPtr("flag_parser", flag_parser);

        var flag_iter = util.FlagIterator(Flags).init(arg);
        while (flag_iter.next()) |result| {
            switch (result) {
                .Flag => |flag| {
                    switch (flag) {
                        .h, .@"--help" => self.flag_help = true,
                        .v, .@"--version" => self.flag_version = true,
                        .s, .@"--silent" => self.flag_silent = true,
                        .u, .@"--undo" => self.flag_undo = true,
                        .@"--prune" => self.flag_prune = true,
                        .F, .@"--fetch-fzf" => self.flag_fetch_fzf = true,
                        .f, .@"--fetch" => {
                            if (self.flag_fetch != null) {
                                try self.reporter.pushError("--fetch can only be used once", .{});
                            }
                            self.flag_fetch = iter.next();
                            if (self.flag_fetch == null) {
                                try self.reporter.pushError("--fetch value missing", .{});
                            }
                        },
                        .R, .@"--revert-fzf" => self.flag_revert_fzf = true,
                        .r, .@"--revert" => {
                            if (self.flag_revert != null) {
                                try self.reporter.pushError("--revert can only be used once", .{});
                            }
                            self.flag_revert = iter.next();
                            if (self.flag_revert == null) {
                                try self.reporter.pushError("--revert value missing", .{});
                            }
                        },
                        .@"--fzf-preview" => {
                            self.flag_fzf_preview = iter.next();
                            if (self.flag_fzf_preview == null) {
                                try self.reporter.pushError("--fzf-preview value missing", .{});
                            }
                        },
                        .@"--fzf-preview-window" => {
                            self.flag_fzf_preview_window = iter.next();
                            if (self.flag_fzf_preview_window == null) {
                                try self.reporter.pushError("--fzf-preview-window value missing", .{});
                            }
                        },
                        .@"--trash-dir" => {
                            self.flag_trash_dir = iter.next();
                            if (self.flag_trash_dir == null) {
                                try self.reporter.pushError("--trash-dir value missing", .{});
                            }
                        },
                        .@"--trash-info-dir" => {
                            self.flag_trash_info_dir = iter.next();
                            if (self.flag_trash_info_dir == null) {
                                try self.reporter.pushError("--trash-info-dir value missing", .{});
                            }
                        },
                        .@"--viu" => self.flag_fzf_preview_viu = true,
                        .@"--viu-width" => {
                            self.flag_fzf_preview_viu_width = iter.nextInt(usize, 10) catch {
                                try self.reporter.pushError("--viu-width requires a valid number", .{});
                                break;
                            };
                        },
                    }
                },
                .UnknownLong => |unknown_long| {
                    try self.reporter.pushError("unknown flag: {s}", .{unknown_long});
                },
                .UnknownShort => |unknown_short| {
                    try self.reporter.pushError("unknown flag: -{c}", .{unknown_short});
                },
            }
        }

        if (flag_iter.isFlag()) return .NotPositional;
        return .Positional;
    }
};
