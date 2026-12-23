const std = @import("std");
const util = @import("util");
const builtin = @import("builtin");
const build_option = @import("build_option");

const assert = std.debug.assert;
const dirname = std.fs.path.dirname;
const basename = std.fs.path.basename;
const Allocator = std.mem.Allocator;
const ArgIterator = util.ArgIterator;
const FlagParser = util.FlagParser;
const Reporter = util.Reporter;
const WorkDir = util.WorkDir;
const ClobberInfo = util.clobber_undo.ClobberInfo;

const MoveUndoData = struct {
    src_path: []const u8,
    dest_path: []const u8,
    clobber_trash_path: []const u8,
    clobber_trashinfo_path: []const u8,
    clobber_backup_path: []const u8,
    clobber_backup_trash_path: []const u8,
    clobber_backup_trashinfo_path: []const u8,
    /// see ClobberInfo
    clobber_inode: ?u64 = null,
    clobber_backup_trash_inode: ?u64 = null,
};

const MoveUndoLog = util.UndoLog.UndoLog(MoveUndoData);

pub const help_msg =
    \\Usage: move src.. dest (--flags)
    \\  Move or rename a file, or move multiple files into a directory.
    \\  When moving files into a directory dest must have '/' at the end.
    \\  When moving multiple files last path must be a directory and have a '/' at the end.
    \\
    \\  All src.. paths are checked first, and nothing moves if one has a problem.
    \\
    \\  Undo:
    \\    -u --undo     Undo the most recent move operation.
    \\
    \\  Clobber Style:
    \\    (default)     Print error and exit
    \\    -t --trash    Move original dest to trash
    \\    -b --backup   Rename original dest (original).backup~
    \\
    \\    If both clobber flags are found it will choose backup over trash.
    \\
    \\  Rename:
    \\    -r --rename   Replace only the src basename with dest.
    \\                  Only works with one src path.
    \\    example:
    \\      ($ move --rename /example/oldname.zig newname.zig) results in /example/newname.zig
    \\
    \\  Other Flags:
    \\    -s --silent   Only print errors
    \\    -v --version  Print version
    \\    -h --help     Print this help
;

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
        util.log("move version: {s}", .{build_option.version_line});
        ctx.reporter.EXIT_WITH_REPORT(0);
    }

    if (ctx.flag_undo) {
        if (ctx.positionals.len > 0) {
            try ctx.reporter.pushError("--undo takes no arguments", .{});
            ctx.reporter.EXIT_WITH_REPORT(1);
        }
        return undoMove(&ctx);
    }

    if (ctx.positionals.len > 1) {
        for (ctx.positionals[0 .. ctx.positionals.len - 1]) |*src_path| {
            // `link/` names the dir behind the symlink. Moving that would leave the link
            // dangling and undo could not put it back, so take it as the link itself.
            src_path.* = try arena.dupeSentinel(u8, WorkDir.trimTrailingSlashes(src_path.*), 0);
            if (WorkDir.isDotPath(src_path.*)) {
                try ctx.reporter.pushError("cannot move '.' or '..': ({s})", .{src_path.*});
            }
        }
        if (ctx.positionals[ctx.positionals.len - 1].len == 0) {
            // "" would resolve to the cwd. It usually comes from an unset shell variable.
            try ctx.reporter.pushError("dest is empty", .{});
        }
        if (ctx.reporter.isError()) {
            ctx.reporter.EXIT_WITH_REPORT(1);
        }
    }

    switch (ctx.positionals.len) {
        0, 1 => {
            util.log("USAGE: move src.. dest\n    (clobber flags --trash --backup)", .{});
            ctx.reporter.EXIT_WITH_REPORT(1);
        },
        2 => {
            const src_path = ctx.positionals[0];
            var dest_path = ctx.positionals[1];
            var same_location_dest_path: []const u8 = dest_path;

            // CHECK SRC EXISTS
            if (try ctx.cwd.statNoFollow(src_path) == null) {
                try ctx.reporter.pushError("src not found: ({s})", .{src_path});
            }
            if (ctx.reporter.isError() or ctx.reporter.isWarning()) {
                return ctx.reporter.EXIT_WITH_REPORT(1);
            }

            // APPLY --rename REWRITE (must happen before dest validation)
            if (ctx.flag_rename) {
                if (std.mem.indexOf(u8, dest_path, "/")) |_| {
                    try ctx.reporter.pushError("--rename value may not include a '/'", .{});
                }
                dest_path = try util.fmtZ(arena, "{s}/{s}", .{ dirname(src_path) orelse "./", dest_path });
                if (ctx.reporter.isError() or ctx.reporter.isWarning()) {
                    return ctx.reporter.EXIT_WITH_REPORT(1);
                }
            }

            // A case-only rename on a case-insensitive fs: dest "exists" but is src itself,
            // so skip the clobber checks; clobbering would trash src.
            const case_only = try isCaseOnlyRename(&ctx, src_path, dest_path);

            // CHECK DEST AND CLOBBER
            if (case_only) {} else if (try ctx.cwd.statNoFollow(dest_path)) |dest_stat| {
                const is_parent = try checkDest(&ctx, dest_path, dest_stat, false);
                if (ctx.reporter.isError() or ctx.reporter.isWarning()) {
                    return ctx.reporter.EXIT_WITH_REPORT(1);
                }

                if (is_parent) {
                    const real_dest_path = try util.fmt(arena, "{s}{s}", .{ dest_path, basename(src_path) });
                    same_location_dest_path = real_dest_path;
                    if (try ctx.cwd.statNoFollow(real_dest_path)) |real_dest_stat| {
                        _ = try checkDest(&ctx, real_dest_path, real_dest_stat, true);
                    }
                }
            }

            // CHECK SAME LOCATION
            if (try ctx.cwd.isPathSameLocation(arena, src_path, same_location_dest_path)) {
                try ctx.reporter.pushError("src and dest cannot be same location: ({s} == {s})", .{ src_path, same_location_dest_path });
            } else if (!case_only) {
                try checkMovePair(&ctx, src_path, same_location_dest_path);
            }

            if (ctx.reporter.isError() or ctx.reporter.isWarning()) {
                return ctx.reporter.EXIT_WITH_REPORT(1);
            }

            const undo_data = move(&ctx, src_path, dest_path) catch |err| {
                try ctx.reporter.pushError("move failed, {t}: ({s} > {s})", .{ err, src_path, dest_path });
                ctx.reporter.EXIT_WITH_REPORT(1);
            };
            MoveUndoLog.record(ctx.arena, ctx.io, ctx.cwd.environ, "move-undo.zon", &.{undo_data});
        },
        else => {
            const src_path_list = ctx.positionals[0 .. ctx.positionals.len - 1];
            const dest_path: [:0]const u8 = ctx.positionals[ctx.positionals.len - 1];

            if (ctx.flag_rename) {
                try ctx.reporter.pushError("--rename only works with one src path", .{});
                return ctx.reporter.EXIT_WITH_REPORT(1);
            }

            { // CHECK SRC PATHS EXIST
                for (src_path_list) |src_path| {
                    if (try ctx.cwd.statNoFollow(src_path) == null) {
                        try ctx.reporter.pushError("src not found: ({s})", .{src_path});
                    }
                }
                if (ctx.reporter.isError() or ctx.reporter.isWarning()) {
                    try ctx.reporter.pushError("moved 0/{d} files", .{src_path_list.len});
                    return ctx.reporter.EXIT_WITH_REPORT(1);
                }
            }

            { // CHECK DEST IS A VALID DIRECTORY WITH TRAILING SLASH
                if (try ctx.cwd.statNoFollow(dest_path)) |dest_stat| {
                    if (dest_stat.kind != .directory) {
                        try ctx.reporter.pushError("multi-source dest must be a directory: ({s})", .{dest_path});
                    } else if (!util.endsWith(dest_path, "/")) {
                        try ctx.reporter.pushError("multi-source dest must have a trailing '/': ({s})", .{dest_path});
                    }
                } else {
                    try ctx.reporter.pushError("dest not found: ({s})", .{dest_path});
                }
                if (ctx.reporter.isError() or ctx.reporter.isWarning()) {
                    try ctx.reporter.pushError("moved 0/{d} files", .{src_path_list.len});
                    return ctx.reporter.EXIT_WITH_REPORT(1);
                }
            }

            { // CHECK REAL DEST PATHS ARE VALID
                // Two srcs with the same basename would land on the same dest: the second
                // would clobber the first, so refuse before anything moves.
                var seen_dest_paths = std.StringHashMap([]const u8).init(arena);
                for (src_path_list) |src_path| {
                    const real_dest_path = try util.fmt(arena, "{s}{s}", .{ dest_path, basename(src_path) });
                    const resolved_dest = try ctx.cwd.resolvePath(arena, real_dest_path);
                    const seen = try seen_dest_paths.getOrPut(try WorkDir.caseFoldedKey(arena, resolved_dest));
                    if (seen.found_existing and !std.mem.eql(u8, basename(seen.value_ptr.*), basename(src_path))) {
                        try ctx.reporter.pushError("src names differ only by upper/lower case and may land on the same dest, move them one at a time: ({s}) and ({s})", .{ seen.value_ptr.*, src_path });
                        continue;
                    }
                    if (seen.found_existing) {
                        try ctx.reporter.pushError("src paths have the same dest: ({s}) and ({s}) both move to ({s})", .{ seen.value_ptr.*, src_path, real_dest_path });
                        continue;
                    }
                    seen.value_ptr.* = src_path;

                    if (try ctx.cwd.statNoFollow(real_dest_path)) |real_dest_stat| {
                        _ = try checkDest(&ctx, real_dest_path, real_dest_stat, true);
                    }
                    if (try ctx.cwd.isPathSameLocation(arena, src_path, real_dest_path)) {
                        try ctx.reporter.pushError("src and dest cannot be same location: ({s} == {s})", .{ src_path, real_dest_path });
                    } else {
                        try checkMovePair(&ctx, src_path, real_dest_path);
                    }
                }
                try checkSourceOverlap(&ctx, src_path_list, dest_path);
                if (ctx.reporter.isError() or ctx.reporter.isWarning()) {
                    try ctx.reporter.pushError("moved 0/{d} files", .{src_path_list.len});
                    return ctx.reporter.EXIT_WITH_REPORT(1);
                }
            }
            // GO FOR IT
            var undo_list = std.ArrayList(MoveUndoData).empty;
            for (ctx.positionals[0 .. ctx.positionals.len - 1]) |src_path| {
                const undo_data = move(&ctx, src_path, dest_path) catch |err| {
                    try ctx.reporter.pushError("move failed, {t}: ({s} > {s})", .{ err, src_path, dest_path });
                    try ctx.reporter.pushError("moved {d}/{d} files, not saved for --undo", .{ undo_list.items.len, src_path_list.len });
                    ctx.reporter.EXIT_WITH_REPORT(1);
                };
                try undo_list.append(arena, undo_data);
            }
            MoveUndoLog.record(ctx.arena, ctx.io, ctx.cwd.environ, "move-undo.zon", undo_list.items);
            if (!ctx.flag_silent) util.log("moved {d}/{d} files", .{ src_path_list.len, src_path_list.len });
        },
    }

    const status: u8 = if (ctx.reporter.isError()) 1 else 0;
    ctx.reporter.EXIT_WITH_REPORT(status);
}

/// Push errors for src/dest pairs where clobbering dest would destroy src, or where
/// src would move into itself. Called after the same-location check.
fn checkMovePair(ctx: *Context, src_path: []const u8, real_dest_path: []const u8) !void {
    const src_resolved = try ctx.cwd.resolvePath(ctx.arena, src_path);
    const dest_resolved = try ctx.cwd.resolvePath(ctx.arena, real_dest_path);
    if (WorkDir.isPathInside(dest_resolved, src_resolved)) {
        try ctx.reporter.pushError("cannot move a directory into itself: ({s} > {s})", .{ src_path, real_dest_path });
    }
    const src_stat = try ctx.cwd.statNoFollow(src_path) orelse return;
    if (WorkDir.isPathInside(src_resolved, try dirSpelledOnDisk(ctx, dest_resolved))) {
        try ctx.reporter.pushError("dest contains src, clobbering dest would also remove src: ({s} > {s})", .{ src_path, real_dest_path });
    }
    if (ctx.flag_clobber_style == .Backup) {
        // What is at the backup path is trashed to make room for the backup.
        const backup_resolved = try util.fmt(ctx.arena, "{s}.backup~", .{dest_resolved});
        const is_src = if (try ctx.cwd.statNoFollow(backup_resolved)) |backup_stat|
            backup_stat.inode == src_stat.inode and backup_stat.kind == src_stat.kind
        else
            false;
        if (is_src or WorkDir.isPathInside(src_resolved, try dirSpelledOnDisk(ctx, backup_resolved))) {
            try ctx.reporter.pushError("dest's backup path is or contains src, backing up dest would trash src: ({s})", .{src_path});
        }
    }
    if (ctx.flag_clobber_style != .NoClobber and try ctx.cwd.isPathAroundCwd(dest_resolved)) {
        try ctx.reporter.pushError("dest is or contains the current dir, add '/' to move into it: ({s})", .{real_dest_path});
    }
    // A hard link (or the same file reached through another spelling) is the same file
    // under another name: clobbering dest would destroy src.
    const dest_stat = try ctx.cwd.statNoFollow(real_dest_path) orelse return;
    if (src_stat.inode == dest_stat.inode and src_stat.kind == dest_stat.kind) {
        try ctx.reporter.pushError("src and dest are the same file: ({s} == {s})", .{ src_path, real_dest_path });
    }
}

/// `resolved_path` the way the disk spells it when it is a dir, else unchanged. The paths
/// of things inside it are spelled that way, also on a case-insensitive file system.
fn dirSpelledOnDisk(ctx: *Context, resolved_path: []const u8) ![]const u8 {
    const stat = try ctx.cwd.statNoFollow(resolved_path) orelse return resolved_path;
    if (stat.kind != .directory) return resolved_path;
    return ctx.cwd.dir.realPathFileAlloc(ctx.io, resolved_path, ctx.arena);
}

/// Push errors for srcs that would be gone by the time it is their turn: because a dir
/// that holds them moves first, or because the dest of another src is clobbered.
fn checkSourceOverlap(ctx: *Context, src_path_list: []const [:0]const u8, dest_path: []const u8) !void {
    // Resolved paths that move away, mapped to the src that causes it.
    var clobbered_paths = std.StringHashMap([]const u8).init(ctx.arena);
    for (src_path_list) |src_path| {
        const real_dest_path = try util.fmt(ctx.arena, "{s}{s}", .{ dest_path, basename(src_path) });
        if (try ctx.cwd.statNoFollow(real_dest_path) == null) continue;
        const dest_resolved = try ctx.cwd.resolvePath(ctx.arena, real_dest_path);
        try clobbered_paths.put(try dirSpelledOnDisk(ctx, dest_resolved), src_path);
        if (ctx.flag_clobber_style == .Backup) {
            const backup_resolved = try util.fmt(ctx.arena, "{s}.backup~", .{dest_resolved});
            try clobbered_paths.put(try dirSpelledOnDisk(ctx, backup_resolved), src_path);
        }
    }

    var earlier_srcs = std.StringHashMap([]const u8).init(ctx.arena);
    for (src_path_list) |src_path| {
        const src_resolved = try ctx.cwd.resolvePath(ctx.arena, src_path);
        // Bounded by the number of path components.
        var ancestor: ?[]const u8 = src_resolved;
        while (ancestor) |key| : (ancestor = dirname(key)) {
            if (earlier_srcs.get(key)) |parent_src| {
                try ctx.reporter.pushError("src is inside a src that moves before it: ({s}) is in ({s})", .{ src_path, parent_src });
                break;
            }
            if (clobbered_paths.get(key)) |other_src| {
                try ctx.reporter.pushError("clobbering the dest of ({s}) would also remove src: ({s})", .{ other_src, src_path });
                break;
            }
        }
        try earlier_srcs.put(src_resolved, src_path);
    }
}

/// true when dest names src itself with different letter case, which happens on
/// case-insensitive filesystems (macOS default). The rename must then skip clobbering.
fn isCaseOnlyRename(ctx: *Context, src_path: []const u8, real_dest_path: []const u8) !bool {
    const src_stat = try ctx.cwd.statNoFollow(src_path) orelse return false;
    const dest_stat = try ctx.cwd.statNoFollow(real_dest_path) orelse return false;
    if (src_stat.inode != dest_stat.inode) return false;
    const src_resolved = try ctx.cwd.resolvePath(ctx.arena, src_path);
    const dest_resolved = try ctx.cwd.resolvePath(ctx.arena, real_dest_path);
    if (std.mem.eql(u8, src_resolved, dest_resolved)) return false;
    return std.ascii.eqlIgnoreCase(src_resolved, dest_resolved);
}

// returns true if dest is a valid parent directory
pub fn checkDest(
    ctx: *Context,
    dest_path: []const u8,
    dest_stat: std.Io.File.Stat,
    /// dest_is_into_path is a strange name.. it just means that dest_path has been created from og_dest/og_src
    dest_is_into_path: bool,
) !bool {
    switch (dest_stat.kind) {
        .directory => {
            if (!dest_is_into_path) {
                if (util.endsWith(dest_path, "/")) {
                    if (ctx.flag_rename) {
                        try ctx.reporter.pushError("--rename cannot be used when moving into a directory", .{});
                    }
                    return true;
                }
                if (ctx.flag_clobber_style == .NoClobber) {
                    try ctx.reporter.pushError("dest is a directory, add '/' to move into it or use a clobber flag (--trash --backup)", .{});
                }
            } else {
                if (ctx.flag_clobber_style == .NoClobber) {
                    try ctx.reporter.pushError("dest already exists: ({s}), use a clobber flag (--trash --backup)", .{dest_path});
                }
            }
        },
        .file, .sym_link => {
            if (ctx.flag_clobber_style == .NoClobber) {
                if (dest_is_into_path) {
                    try ctx.reporter.pushError("dest already exists: ({s}), use a clobber flag (--trash --backup)", .{dest_path});
                } else {
                    try ctx.reporter.pushError("dest path exists, choose a clobber flag (--trash --backup)", .{});
                }
            }
        },
        else => {
            switch (ctx.flag_clobber_style) {
                .NoClobber => {
                    try ctx.reporter.pushError("dest path exists, choose a clobber flag (--trash --backup)", .{});
                },
                .Trash => {
                    try ctx.reporter.pushError("--trash does not support file type '{t}': ({s}), use --backup", .{
                        dest_stat.kind, dest_path,
                    });
                },
                .Backup => {},
            }
        },
    }
    return false;
}

/// Asserts that everything has been prevalidated. Returns undo metadata.
pub fn move(ctx: *Context, src_path: [:0]const u8, dest_path: [:0]const u8) !MoveUndoData {
    var rename_buffer: [std.fs.max_path_bytes]u8 = undefined;
    var real_dest_path = dest_path;

    if (std.mem.endsWith(u8, real_dest_path, "/")) {
        const file_name = std.fs.path.basename(src_path);
        real_dest_path = try std.fmt.bufPrintSentinel(&rename_buffer, "{s}{s}", .{ real_dest_path, file_name }, 0);
    }

    const abs_src = try ctx.cwd.absolutePathZ(ctx.arena, src_path);
    const abs_dest = try ctx.cwd.absolutePathZ(ctx.arena, real_dest_path);
    var undo = MoveUndoData{
        .src_path = abs_src,
        .dest_path = abs_dest,
        .clobber_trash_path = "",
        .clobber_trashinfo_path = "",
        .clobber_backup_path = "",
        .clobber_backup_trash_path = "",
        .clobber_backup_trashinfo_path = "",
    };

    const case_only = try isCaseOnlyRename(ctx, src_path, real_dest_path);
    if (case_only) {} else if (try ctx.cwd.statNoFollow(real_dest_path)) |dest_stat| {
        switch (ctx.flag_clobber_style) {
            // Checked before, so it appeared since then.
            .NoClobber => return error.PathAlreadyExists,
            .Trash => {
                const trash_path = try ctx.cwd.trash(ctx.arena, real_dest_path, dest_stat.kind);
                undo.clobber_trash_path = try ctx.cwd.absolutePathZ(ctx.arena, trash_path);
                undo.clobber_trashinfo_path = try util.clobber_undo.trashinfoPathFor(ctx.arena, ctx.cwd, trash_path);
                undo.clobber_inode = try ctx.cwd.inodeOf(trash_path);
            },
            .Backup => {
                const path_destinaton_backup = try util.fmtZ(ctx.arena, "{s}.backup~", .{real_dest_path});
                undo.clobber_backup_path = try ctx.cwd.absolutePathZ(ctx.arena, path_destinaton_backup);
                if (try ctx.cwd.statNoFollow(path_destinaton_backup)) |backup_stat| {
                    const trash_path = try ctx.cwd.trash(ctx.arena, path_destinaton_backup, backup_stat.kind);
                    undo.clobber_backup_trash_path = try ctx.cwd.absolutePathZ(ctx.arena, trash_path);
                    undo.clobber_backup_trashinfo_path = try util.clobber_undo.trashinfoPathFor(ctx.arena, ctx.cwd, trash_path);
                    undo.clobber_backup_trash_inode = try ctx.cwd.inodeOf(trash_path);
                }
                ctx.cwd.movePreserve(real_dest_path, path_destinaton_backup) catch |err| {
                    if (undo.clobber_backup_trash_path.len > 0) {
                        try ctx.reporter.pushError("the old backup of dest is in the trash: ({s})", .{undo.clobber_backup_trash_path});
                    }
                    return err;
                };
                undo.clobber_inode = try ctx.cwd.inodeOf(path_destinaton_backup);
            },
        }
    }
    if (case_only) {
        // dest is src itself, which an exclusive rename would refuse.
        try ctx.cwd.move(src_path, real_dest_path);
    } else {
        // Anything at dest by now was not there for the checks, so never replace it.
        ctx.cwd.movePreserve(src_path, real_dest_path) catch |err| {
            try putBackDest(ctx, real_dest_path, ClobberInfo.fromEntry(undo));
            return err;
        };
    }
    if (!ctx.flag_silent) {
        // After the move, because a failed move puts dest back.
        if (undo.clobber_trash_path.len > 0) {
            try ctx.reporter.pushWarning("trashed: {s} > $trash/{s}", .{ real_dest_path, basename(undo.clobber_trash_path) });
        }
        if (undo.clobber_backup_trash_path.len > 0) {
            try ctx.reporter.pushWarning("trashed: {s}.backup~ > $trash/{s}", .{ real_dest_path, basename(undo.clobber_backup_trash_path) });
        }
        if (undo.clobber_backup_path.len > 0) {
            try ctx.reporter.pushWarning("backup created: {s}.backup~", .{real_dest_path});
        }
        util.log("{s} > {s}", .{ src_path, real_dest_path });
    }
    return undo;
}

/// After a failed move, restore the dest that was clobbered for it, or say where it is.
fn putBackDest(ctx: *Context, dest_path: []const u8, clobber: ClobberInfo) !void {
    if (!clobber.hasClobber()) return;
    // A move across disks can fail while deleting src. dest is then the only full copy.
    if (try ctx.cwd.statNoFollow(dest_path) == null) {
        if (util.clobber_undo.execute(ctx.cwd, dest_path, clobber)) |_| {
            try ctx.reporter.pushError("dest was put back: ({s})", .{dest_path});
            return;
        } else |_| {}
    }
    const moved_to = if (clobber.clobber_trash_path.len > 0) clobber.clobber_trash_path else clobber.clobber_backup_path;
    try ctx.reporter.pushError("the old dest was not put back, it is at: ({s})", .{moved_to});
}

pub fn undoMove(ctx: *Context) !void {
    const log_path = try util.UndoLog.logPath(ctx.arena, ctx.io, ctx.cwd.environ, "move-undo.zon");
    const entries = MoveUndoLog.read(ctx.arena, ctx.io, log_path) catch |err| switch (err) {
        error.UndoLogCorrupt => {
            try MoveUndoLog.write(ctx.io, log_path, &.{});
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
    for (files, 0..) |file, file_index| {
        if (try ctx.cwd.statNoFollow(file.dest_path) == null) {
            try ctx.reporter.pushError("undo failed: dest file missing: ({s})", .{file.dest_path});
            preflight_ok = false;
        }
        if (try ctx.cwd.statNoFollow(file.src_path) != null and !try isCaseOnlyRename(ctx, file.dest_path, file.src_path)) {
            try ctx.reporter.pushError("undo failed: original path already exists: ({s})", .{file.src_path});
            preflight_ok = false;
        }
        const clobber = ClobberInfo.fromEntry(file);
        if (try util.clobber_undo.preflight(ctx.cwd, clobber)) |problem| {
            try ctx.reporter.pushError("undo failed: clobber path {s}: ({s})", .{ problem.reason, problem.path });
            preflight_ok = false;
        }
        // Follow symlinks: a parent like /tmp is a symlink on macOS and is still a dir.
        if (dirname(file.src_path)) |parent| {
            const parent_stat = try ctx.cwd.stat(parent);
            const parent_exists = parent_stat != null and parent_stat.?.kind == .directory;
            if (!parent_exists and !isRestoredBy(files[file_index + 1 ..], parent)) {
                try ctx.reporter.pushError("undo failed: parent directory missing: ({s})", .{parent});
                preflight_ok = false;
            }
        }
        if (clobber.hasClobber()) {
            if (dirname(file.dest_path)) |parent| {
                const parent_stat = try ctx.cwd.stat(parent);
                if (parent_stat == null or parent_stat.?.kind != .directory) {
                    try ctx.reporter.pushError("undo failed: clobber restore parent missing: ({s})", .{parent});
                    preflight_ok = false;
                }
            }
        }
    }
    if (!preflight_ok) {
        ctx.reporter.EXIT_WITH_REPORT(1);
    }

    // Execute: move dest back to src, then reverse clobber. Restore in reverse order
    // so a later item that touched an earlier item's path is undone first.
    var index = files.len;
    while (index > 0) {
        index -= 1;
        const file = files[index];
        if (try isCaseOnlyRename(ctx, file.dest_path, file.src_path)) {
            try ctx.cwd.move(file.dest_path, file.src_path);
        } else {
            try ctx.cwd.movePreserve(file.dest_path, file.src_path);
        }
        const clobber = ClobberInfo.fromEntry(file);
        try util.clobber_undo.execute(ctx.cwd, file.dest_path, clobber);
        if (!ctx.flag_silent) util.log("restored: {s}", .{file.src_path});
    }

    // Remove the entry from the log only after successful undo.
    try MoveUndoLog.write(ctx.io, log_path, entries[0 .. entries.len - 1]);
}

/// true when undoing one of `files` brings back `dir`, as it does after `move a/x a dest/`
fn isRestoredBy(files: []const MoveUndoData, dir: []const u8) bool {
    for (files) |file| {
        if (std.mem.eql(u8, dir, file.src_path)) return true;
        if (WorkDir.isPathInside(dir, file.src_path)) return true;
    }
    return false;
}

const Context = struct {
    arena: Allocator,
    io: std.Io,
    reporter: Reporter,
    cwd: WorkDir,

    args: util.ArgIterator = undefined,
    positionals: [][:0]const u8 = undefined,
    flag_help: bool = false,
    flag_version: bool = false,
    flag_undo: bool = false,
    flag_rename: bool = false,
    flag_silent: bool = false,
    flag_clobber_style: util.ClobberStyle = .NoClobber,
    flag_parser: FlagParser = .{
        .parseFn = Context.implParseFn,
        .setProgramPathFn = FlagParser.noopSetProgramPath,
        .setArgIteratorFn = FlagParser.autoSetArgIterator(Context, "flag_parser", "args"),
        .setPositionalListFn = FlagParser.autoSetPositionalList(Context, "flag_parser", "positionals"),
    },

    pub fn init(arena: Allocator, process: std.process.Init) !Context {
        const reporter = Reporter.init(arena);
        const work_dir = WorkDir.cwd(process.io, process.environ_map);
        var result: Context = .{
            .arena = arena,
            .io = process.io,
            .cwd = work_dir,
            .reporter = reporter,
        };
        try result.flag_parser.parseProcessArgs(arena, process.minimal.args);
        return result;
    }

    pub fn debugPrint(self: *Context) void {
        std.debug.print("---------------------------------------------------------------------------------\n", .{});
        util.debugPrintArgIterator(&self.args, "ARGS", true);
        util.debugPrintPositionalList(self.positionals, "POSITIONALS");
        util.debugPrintFlagFields(Context, self.*);
        std.debug.print("---------------------------------------------------------------------------------\n", .{});
    }

    pub const Flags = enum {
        @"--help",
        h,
        @"--version",
        v,
        @"--undo",
        u,
        @"--trash",
        t,
        @"--backup",
        b,
        @"--rename",
        r,
        @"--silent",
        s,
    };

    pub fn implParseFn(flag_parser: *FlagParser, arg: [:0]const u8, _: *util.ArgIterator) FlagParser.Error!FlagParser.ArgType {
        var self: *Context = @fieldParentPtr("flag_parser", flag_parser);
        var flag_iter = util.FlagIterator(Flags).init(arg);
        while (flag_iter.next()) |result| {
            switch (result) {
                .Flag => |flag| switch (flag) {
                    .h, .@"--help" => self.flag_help = true,
                    .v, .@"--version" => self.flag_version = true,
                    .u, .@"--undo" => self.flag_undo = true,
                    .s, .@"--silent" => self.flag_silent = true,
                    .r, .@"--rename" => self.flag_rename = true,
                    .t, .@"--trash" => self.flag_clobber_style.prioritySet(.Trash),
                    .b, .@"--backup" => self.flag_clobber_style.prioritySet(.Backup),
                },
                .UnknownLong => |unknown| {
                    try self.reporter.pushError("unknown flag: {s}", .{unknown});
                },
                .UnknownShort => |unknown| {
                    try self.reporter.pushError("unknown flag: -{c}", .{unknown});
                },
            }
        }
        if (flag_iter.isFlag()) return .NotPositional;
        return .Positional;
    }
};
