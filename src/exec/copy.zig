const std = @import("std");
const util = @import("util");
const builtin = @import("builtin");
const build_option = @import("build_option");

const path = std.fs.path;
const Allocator = std.mem.Allocator;
const FlagParser = util.FlagParser;
const FlagIterator = util.FlagIterator;
const ArgIterator = util.ArgIterator;
const ClobberInfo = util.clobber_undo.ClobberInfo;

const CopyUndoKind = enum {
    file,
    directory,
    sym_link,
};

const CopyUndoData = struct {
    dest_path: []const u8,
    kind: CopyUndoKind,
    dir_created: bool,
    clobber_trash_path: []const u8,
    clobber_trashinfo_path: []const u8,
    clobber_backup_path: []const u8,
    clobber_backup_trash_path: []const u8,
    clobber_backup_trashinfo_path: []const u8,
    /// see ClobberInfo
    clobber_inode: ?u64 = null,
    clobber_backup_trash_inode: ?u64 = null,
};

const CopyUndoLog = util.UndoLog.UndoLog(CopyUndoData);

// VALIDATE SRC INPUT
// VALIDATE DEST
// CLOBBER IF NEEDED
// EXECUTE

pub const help_msg =
    \\Usage: copy src.. dest (--flags)
    \\  Copy a files and a directories.
    \\
    \\  -u --undo            undo the most recent copy operation
    \\
    \\  -d --dir             dirs copy recursively, and clobber conflicts
    \\  -m --merge           dirs copy recursively, but src_dirs dont clobber dest_dirs
    \\  -t --trash           trash conflicting files
    \\  -c --create          create dest dir if not exists
    \\  -b --backup          backup conflicting files
    \\
    \\  -s --silent          only print errors
    \\  -v --version         print this version
    \\  -h --help            print this help
    \\ 
    \\  EXAMPLES:
    \\  copy boom.zig bap.zig     Copy boom.zig to bap.zig
    \\  copy -dt util src         Copy util to src (trash src if exists)
    \\  copy -db util src/        Copy util to src/util (backup src/util if exists)
    \\  copy -m util test src/    Merge util and test dirs into src dir (error if conflicts)
    \\  copy -mt util test src/   Copy test and util into src (src/util src/test) (trash non dir-on-dir conflicts)
    \\  copy -c **.png img        Create img dir and put all the pngs in it.      
;

pub fn main(init: std.process.Init) !void {
    // process arena -- freed on process exit
    var ctx = try Context.init(init.arena.allocator(), init);
    if (ctx.reporter.isError() or ctx.reporter.isWarning()) {
        ctx.reporter.EXIT_WITH_REPORT(1);
    }

    if (ctx.flag_help) {
        util.log("{s}\n\n  Version:\n    {s}", .{ help_msg, build_option.version_line });
        ctx.reporter.EXIT_WITH_REPORT(0);
    }

    if (ctx.flag_version) {
        util.log("copy version: {s}", .{build_option.version_line});
        ctx.reporter.EXIT_WITH_REPORT(0);
    }

    if (ctx.flag_undo) {
        if (ctx.positionals.len > 0) {
            try ctx.reporter.pushError("--undo takes no arguments", .{});
            ctx.reporter.EXIT_WITH_REPORT(1);
        }
        return undoCopy(&ctx);
    }

    if (ctx.positionals.len <= 1) {
        logUsage();
        ctx.reporter.EXIT_WITH_REPORT(1);
    }

    const src_input = ctx.positionals[0 .. ctx.positionals.len - 1];
    const dest_input = ctx.positionals[ctx.positionals.len - 1];

    if (dest_input.len == 0) {
        // "" would resolve to the cwd. It usually comes from an unset shell variable.
        try ctx.reporter.pushError("dest is empty", .{});
        ctx.reporter.EXIT_WITH_REPORT(1);
    }

    const should_join_src_to_dest = try resolveDestination(&ctx, src_input, dest_input);
    if (ctx.reporter.isError()) {
        ctx.reporter.EXIT_WITH_REPORT(1);
    }

    const copy_list = try expandSources(&ctx, src_input, dest_input, should_join_src_to_dest);
    try checkConflicts(&ctx, copy_list, src_input, should_join_src_to_dest);
    if (ctx.reporter.isError()) {
        ctx.reporter.EXIT_WITH_REPORT(1);
    }

    const clobber_results = try clobberDestinations(&ctx, copy_list, dest_input);
    if (ctx.reporter.isError()) {
        ctx.reporter.EXIT_WITH_REPORT(1);
    }

    const dir_created_list = try performCopies(&ctx, copy_list);

    // Persist undo log on success.
    try persistUndoLog(&ctx, copy_list, clobber_results, dir_created_list);

    ctx.reporter.EXIT_WITH_REPORT(0);
}

/// The queued warnings say where clobbered items went, which matters most when the copy
/// that was going to take their place failed.
fn exitCopyFailed(ctx: *Context, err: anyerror, src: []const u8) noreturn {
    ctx.reporter.pushError("copy failed, {t}: ({s})", .{ err, src }) catch {};
    ctx.reporter.EXIT_WITH_REPORT(1);
}

/// Resolve the destination path: check existence, create with --create,
/// and determine whether src basenames should be joined onto dest.
fn resolveDestination(ctx: *Context, src_input: [][:0]const u8, dest_input: [:0]const u8) !bool {
    var should_join_src_to_dest = false;

    const dest_stat = if (ctx.flag_dir_style == .Merge)
        try ctx.cwd.stat(dest_input)
    else
        try ctx.cwd.statNoFollow(dest_input);

    // Merge follows the dest symlink above, but clobber() does not, so a symlink dest
    // would be trashed instead of merged into. Refuse it; "link/" still works.
    if (ctx.flag_dir_style == .Merge and !util.endsWith(dest_input, "/")) {
        if (try ctx.cwd.statNoFollow(dest_input)) |link_stat| {
            if (link_stat.kind == .sym_link) {
                try ctx.reporter.pushError("dest is a symlink, pass the real dir path or add '/': ({s})", .{dest_input});
                return false;
            }
        }
    }

    if (dest_stat) |stat| {
        if (ctx.flag_create) {
            ctx.flag_create = false;
        }
        if (stat.kind == .directory) {
            if (util.endsWith(dest_input, "/")) {
                should_join_src_to_dest = true;
            } else {
                if (ctx.flag_dir_style != .Merge and ctx.flag_clobber_style == .NoClobber) {
                    try ctx.reporter.pushError("use clobber flags or add '/' to copy into dir", .{});
                }
            }
        } else {
            if (src_input.len > 1 and ctx.flag_dir_style != .Merge) {
                try ctx.reporter.pushError("to copy multiple src files dest must be a dir", .{});
            }
        }
    } else {
        if (ctx.flag_create) {
            try ctx.cwd.dir.createDirPath(ctx.io, dest_input);
            should_join_src_to_dest = true;
            ctx.flag_create = false;
        } else if (util.endsWith(dest_input, "/")) {
            // A trailing '/' asks to copy into a dir; creating a file named like it is wrong.
            try ctx.reporter.pushError("dest dir not found: ({s}), use --create", .{dest_input});
        } else {
            if (src_input.len > 1 and ctx.flag_dir_style != .Merge) {
                try ctx.reporter.pushError("to copy multiple src files dest must be a dir", .{});
            }
        }
    }

    return should_join_src_to_dest;
}

/// Expand src paths into a flat list of copy operations, walking
/// directories recursively when --dir or --merge is set.
fn expandSources(ctx: *Context, src_input: [][:0]const u8, dest_input: [:0]const u8, should_join_src_to_dest: bool) ![]CopyItem {
    var copy_list = try std.ArrayList(CopyItem).initCapacity(ctx.arena, src_input.len);

    for (src_input) |src_path| {
        if (try ctx.cwd.statNoFollow(src_path)) |src_stat| {
            switch (src_stat.kind) {
                .directory, .file, .sym_link => {},
                else => {
                    try ctx.reporter.pushError("unsupported file type '{t}': ({s})", .{ src_stat.kind, src_path });
                    continue;
                },
            }
            const dest_name = dest: {
                if (should_join_src_to_dest) {
                    // Take the basename of the resolved src: basename(".") is "." and
                    // joining it would name dest itself instead of a child of dest.
                    const src_name = path.basename(try ctx.cwd.absolutePathZ(ctx.arena, src_path));
                    if (src_name.len == 0) {
                        try ctx.reporter.pushError("cannot copy the root dir into a dir: ({s})", .{src_path});
                        continue;
                    }
                    break :dest try ctx.cwd.absolutePathZ(ctx.arena, try path.joinZ(ctx.arena, &.{ dest_input, src_name }));
                } else {
                    break :dest try ctx.cwd.absolutePathZ(ctx.arena, dest_input);
                }
            };
            // Resolve symlinked parents once per top-level item; children reuse it.
            const top_dest_key = try ctx.cwd.resolvePath(ctx.arena, dest_name);
            try copy_list.append(ctx.arena, .{
                .src = src_path,
                .dest = dest_name,
                .dest_key = top_dest_key,
                .kind = src_stat.kind,
                .is_top = true,
            });
            if (src_stat.kind == .directory) {
                if (ctx.flag_dir_style == .NoCopy) {
                    try ctx.reporter.pushError("copy dir requires --dir or --merge: ({s})", .{src_path});
                    continue;
                }
                var dir = try ctx.cwd.dir.openDir(ctx.io, src_path, .{ .iterate = true });
                defer dir.close(ctx.io);
                var walker = try dir.walk(ctx.arena);
                defer walker.deinit();
                while (try walker.next(ctx.io)) |item| {
                    switch (item.kind) {
                        .file, .directory, .sym_link => {
                            try copy_list.append(ctx.arena, .{
                                .kind = item.kind,
                                .src = try path.joinZ(ctx.arena, &.{ src_path, item.path }),
                                .dest = try path.joinZ(ctx.arena, &.{ dest_name, item.path }),
                                .dest_key = try path.join(ctx.arena, &.{ top_dest_key, item.path }),
                                .is_top = false,
                            });
                        },
                        else => {
                            try ctx.reporter.pushError("unsupported file type '{t}': ({s})", .{
                                item.kind,
                                try path.joinZ(ctx.arena, &.{ src_path, item.path }),
                            });
                        },
                    }
                }
            }
        } else {
            try ctx.reporter.pushError("src not found: ({s})", .{src_path});
        }
    }

    return copy_list.items;
}

/// Check for dir/merge constraint violations, conflicting destinations,
/// and self-copy attempts.
fn checkConflicts(ctx: *Context, copy_list: []const CopyItem, src_input: [][:0]const u8, should_join_src_to_dest: bool) !void {
    // Walked children say nothing about src_input, so only count what was named.
    var dir_count: usize = 0;
    for (copy_list) |item| {
        if (item.is_top and item.kind == .directory) dir_count += 1;
    }

    if (ctx.flag_dir_style == .Dir and ctx.flag_clobber_style != .NoClobber and !should_join_src_to_dest and src_input.len > 1) {
        try ctx.reporter.pushError("--dir can only have one src file if dest is clobbered. add '/' or use --merge", .{});
        ctx.reporter.EXIT_WITH_REPORT(1);
    }

    // QUESTION: maby i should limit merge dirs clobbering dest to 1? when would this even be useful? seems foot-gunny
    if (ctx.flag_dir_style == .Merge and !should_join_src_to_dest and src_input.len != dir_count) {
        try ctx.reporter.pushError("merge only works if all src paths are dirs", .{});
        ctx.reporter.EXIT_WITH_REPORT(1);
    }

    // dest_key is the dest with symlinked parents resolved, so a hash set finds
    // duplicates in O(n) instead of resolving every pair.
    var seen_dests = std.StringHashMap([:0]const u8).init(ctx.arena);
    for (copy_list) |item| {
        const seen = try seen_dests.getOrPut(item.dest_key);
        if (seen.found_existing) {
            try ctx.reporter.pushError("src items have conflicting dest: ({s}) and ({s})", .{ seen.value_ptr.*, item.src });
        } else {
            seen.value_ptr.* = item.src;
        }
    }

    // Only for the srcs that were named: for these it is easy to copy one at a time. In a big
    // tree, copyFile stops at the second name instead of replacing the first.
    var seen_folded = std.StringHashMap([:0]const u8).init(ctx.arena);
    for (copy_list) |item| {
        if (!item.is_top or !should_join_src_to_dest) continue;
        const seen = try seen_folded.getOrPut(try util.WorkDir.caseFoldedKey(ctx.arena, item.dest_key));
        if (!seen.found_existing) {
            seen.value_ptr.* = item.src;
        } else if (!std.mem.eql(u8, path.basename(item.dest), path.basename(seen.value_ptr.*))) {
            try ctx.reporter.pushError("src names differ only by upper/lower case and may land on the same dest, copy them one at a time: ({s}) and ({s})", .{ seen.value_ptr.*, item.src });
        }
    }
    if (ctx.reporter.isError()) {
        ctx.reporter.EXIT_WITH_REPORT(1);
    }

    // Children follow their top-level item, so only top-level items need the self checks.
    for (copy_list) |item| {
        if (!item.is_top) continue;
        const src_key = try ctx.cwd.resolvePath(ctx.arena, item.src);
        if (std.mem.eql(u8, src_key, item.dest_key)) {
            try ctx.reporter.pushError("item cannot be copied to itself: ({s})", .{item.src});
            continue;
        }
    }
    if (ctx.reporter.isError()) return;
    try checkClobberPaths(ctx, copy_list);
}

/// Clobbering moves things away before anything is copied. Refuse when that would move away
/// a src or the cwd, or put a backup where another item is about to be copied.
fn checkClobberPaths(ctx: *Context, copy_list: []const CopyItem) !void {
    if (ctx.flag_clobber_style == .NoClobber) return;

    // Resolved paths that clobber() will move away, mapped to the dest that causes it.
    var moved_paths = std.StringHashMap([:0]const u8).init(ctx.arena);
    var backup_paths = std.StringHashMap([:0]const u8).init(ctx.arena);
    for (copy_list) |item| {
        const dest_stat = try ctx.cwd.statNoFollow(item.dest) orelse continue;
        // A dir comes before its children in the list. When it is moved away they go along,
        // and no longer conflict on their own.
        if (path.dirname(item.dest_key)) |parent_key| {
            if (moved_paths.contains(parent_key)) {
                try moved_paths.put(item.dest_key, item.dest);
                continue;
            }
        }
        const is_merge_dir = ctx.flag_dir_style == .Merge and dest_stat.kind == .directory and item.kind == .directory;
        if (is_merge_dir) continue;

        if (try ctx.cwd.isPathAroundCwd(item.dest_key)) {
            try ctx.reporter.pushError("dest is or contains the current dir, add '/' to copy into it: ({s})", .{item.dest});
        }
        try moved_paths.put(item.dest_key, item.dest);
        if (dest_stat.kind == .directory) {
            // Case-insensitive file systems: srcs inside it resolve to the spelling on disk.
            try moved_paths.put(try ctx.cwd.dir.realPathFileAlloc(ctx.io, item.dest, ctx.arena), item.dest);
        }
        if (ctx.flag_clobber_style == .Backup) {
            const backup_key = try util.fmt(ctx.arena, "{s}.backup~", .{item.dest_key});
            // What is there now is trashed to make room for the backup.
            try moved_paths.put(backup_key, item.dest);
            try backup_paths.put(backup_key, item.dest);
        }

        const src_stat = try ctx.cwd.statNoFollow(item.src) orelse continue;
        const src_key = try ctx.cwd.resolvePath(ctx.arena, item.src);
        if (src_stat.inode == dest_stat.inode and std.ascii.eqlIgnoreCase(src_key, item.dest_key)) {
            try ctx.reporter.pushError("item cannot be copied to itself: ({s})", .{item.src});
        }
    }
    if (moved_paths.count() == 0) return;

    var top_src: []const u8 = "";
    var top_src_key: []const u8 = "";
    for (copy_list) |item| {
        if (backup_paths.get(item.dest_key)) |dest| {
            try ctx.reporter.pushError("the backup of ({s}) would be in the way of ({s}), use --trash", .{ dest, item.src });
        }

        // Children reuse the resolved top path. Their parents up to it were checked with it.
        var src_key: []const u8 = undefined;
        if (item.is_top) {
            top_src = item.src;
            top_src_key = try ctx.cwd.resolvePath(ctx.arena, item.src);
            src_key = top_src_key;
        } else {
            src_key = try path.join(ctx.arena, &.{ top_src_key, std.mem.trimStart(u8, item.src[top_src.len..], "/") });
        }
        // Bounded by the number of path components.
        var ancestor: ?[]const u8 = src_key;
        while (ancestor) |key| : (ancestor = path.dirname(key)) {
            if (!item.is_top and key.len <= top_src_key.len) break;
            if (moved_paths.get(key)) |dest| {
                try ctx.reporter.pushError("clobbering dest would also remove src: ({s} > {s})", .{ item.src, dest });
                break;
            }
        }
    }
}

/// Trash or backup existing destination paths, then create dest dir if needed.
/// Returns per-item clobber metadata for undo recording.
fn clobberDestinations(ctx: *Context, copy_list: []const CopyItem, dest_input: [:0]const u8) ![]ClobberInfo {
    var results = try std.ArrayList(ClobberInfo).initCapacity(ctx.arena, copy_list.len);
    for (copy_list) |item| {
        const result = clobber(ctx, item.dest, item.kind) catch |err| exitCopyFailed(ctx, err, item.src);
        try results.append(ctx.arena, result);
    }

    if (ctx.flag_create) {
        ctx.cwd.dir.createDirPath(ctx.io, dest_input) catch {};
    }
    return results.items;
}

/// Perform all file, directory, and symlink copy operations.
/// Returns a per-item boolean indicating whether each directory was created
/// (true) or pre-existed (false). Non-directory items are always false.
fn performCopies(ctx: *Context, copy_list: []const CopyItem) ![]bool {
    var dir_created_list = try ctx.arena.alloc(bool, copy_list.len);
    for (copy_list, 0..) |item, i| {
        if (!ctx.flag_silent) util.log("{s} -> {s}", .{ item.src, item.dest });
        dir_created_list[i] = performCopy(ctx, item) catch |err| exitCopyFailed(ctx, err, item.src);
    }
    return dir_created_list;
}

/// Copy one item, true when that created a directory.
fn performCopy(ctx: *Context, item: CopyItem) !bool {
    switch (item.kind) {
        .file => try copyFile(ctx, item),
        .directory => {
            const existed = try ctx.cwd.exists(item.dest);
            try copyDir(ctx, item);
            return !existed;
        },
        .sym_link => try copySymLink(ctx, item),
        else => unreachable,
    }
    return false;
}

const CopyItem = struct {
    src: [:0]const u8,
    dest: [:0]const u8,
    /// dest with symlinked parent dirs resolved, used to detect conflicting dests
    dest_key: []const u8,
    kind: std.Io.File.Kind,
    /// true for an item named on the command line, false for a walked child
    is_top: bool,
};

inline fn copyFile(ctx: *Context, item: CopyItem) !void {
    util.assert(item.kind == .file);
    try ctx.cwd.copyFile(item.src, item.dest);
}

inline fn copySymLink(ctx: *Context, item: CopyItem) !void {
    util.assert(item.kind == .sym_link);
    var link_buffer: util.FilepathBuffer = undefined;
    const link = try ctx.cwd.readLink(item.src, &link_buffer);
    try ctx.cwd.dir.symLink(ctx.io, link, item.dest, .{});
}

inline fn copyDir(ctx: *Context, item: CopyItem) !void {
    util.assert(item.kind == .directory);
    // Keep the src dir's group/other bits so private dirs (0700) stay private. The owner
    // always gets rwx because the children still have to be copied into the new dir.
    const src_stat = try ctx.cwd.stat(item.src) orelse return error.FileNotFound;
    const dir_mode = src_stat.permissions.toMode() | 0o700;
    ctx.cwd.dir.createDir(ctx.io, item.dest, .fromMode(dir_mode)) catch |err| switch (err) {
        error.PathAlreadyExists => {
            if (ctx.flag_dir_style != .Merge) {
                return err;
            }
        },
        else => return err,
    };
}

pub fn clobber(ctx: *Context, clobber_path: []const u8, src_kind: std.Io.File.Kind) !ClobberInfo {
    var result = ClobberInfo{};
    if (try ctx.cwd.statNoFollow(clobber_path)) |stat| {
        // In merge mode, only dir-on-dir conflicts are merged. All other
        // combinations (file->dir, link->dir, etc.) follow normal clobber rules.
        const is_merge_dir = ctx.flag_dir_style == .Merge and stat.kind == .directory and src_kind == .directory;
        switch (ctx.flag_clobber_style) {
            .NoClobber => {
                if (!is_merge_dir) {
                    try ctx.reporter.pushError("dest already exists: ({s}), use a clobber flag (--trash --backup)", .{clobber_path});
                }
            },
            .Trash => {
                if (!is_merge_dir) {
                    const trashpath = try ctx.cwd.trash(ctx.arena, clobber_path, stat.kind);
                    result.clobber_trash_path = try ctx.cwd.absolutePathZ(ctx.arena, trashpath);
                    result.clobber_inode = try ctx.cwd.inodeOf(trashpath);
                    result.clobber_trashinfo_path = try util.clobber_undo.trashinfoPathFor(ctx.arena, ctx.cwd, trashpath);
                    try ctx.reporter.pushWarning("trashed: $trash/{s}", .{path.basename(trashpath)});
                }
            },
            .Backup => {
                if (!is_merge_dir) {
                    const backup_path = try util.fmt(ctx.arena, "{s}.backup~", .{clobber_path});
                    result.clobber_backup_path = try ctx.cwd.absolutePathZ(ctx.arena, backup_path);
                    if (try ctx.cwd.statNoFollow(backup_path)) |backup_stat| {
                        const trashpath = try ctx.cwd.trash(ctx.arena, backup_path, backup_stat.kind);
                        result.clobber_backup_trash_path = try ctx.cwd.absolutePathZ(ctx.arena, trashpath);
                        result.clobber_backup_trash_inode = try ctx.cwd.inodeOf(trashpath);
                        result.clobber_backup_trashinfo_path = try util.clobber_undo.trashinfoPathFor(ctx.arena, ctx.cwd, trashpath);
                        try ctx.reporter.pushWarning("trashed: $trash/{s}", .{path.basename(trashpath)});
                    }
                    try ctx.cwd.movePreserve(clobber_path, backup_path);
                    result.clobber_inode = try ctx.cwd.inodeOf(backup_path);
                    try ctx.reporter.pushWarning("backup: {s}", .{backup_path});
                }
            },
        }
    }
    return result;
}

fn toCopyUndoKind(kind: std.Io.File.Kind) CopyUndoKind {
    return switch (kind) {
        .file => .file,
        .directory => .directory,
        .sym_link => .sym_link,
        else => unreachable,
    };
}

fn persistUndoLog(ctx: *Context, copy_list: []const CopyItem, clobber_results: []const ClobberInfo, dir_created_list: []const bool) !void {
    util.assert(copy_list.len == clobber_results.len);
    util.assert(copy_list.len == dir_created_list.len);
    var undo_list = try std.ArrayList(CopyUndoData).initCapacity(ctx.arena, copy_list.len);
    for (copy_list, 0..) |item, i| {
        const abs_dest = try ctx.cwd.absolutePathZ(ctx.arena, item.dest);
        const cr = clobber_results[i];
        try undo_list.append(ctx.arena, .{
            .dest_path = abs_dest,
            .kind = toCopyUndoKind(item.kind),
            .dir_created = dir_created_list[i],
            .clobber_trash_path = cr.clobber_trash_path,
            .clobber_trashinfo_path = cr.clobber_trashinfo_path,
            .clobber_backup_path = cr.clobber_backup_path,
            .clobber_backup_trash_path = cr.clobber_backup_trash_path,
            .clobber_backup_trashinfo_path = cr.clobber_backup_trashinfo_path,
            .clobber_inode = cr.clobber_inode,
            .clobber_backup_trash_inode = cr.clobber_backup_trash_inode,
        });
    }
    CopyUndoLog.record(ctx.arena, ctx.io, ctx.cwd.environ, "copy-undo.zon", undo_list.items);
}

pub fn undoCopy(ctx: *Context) !void {
    const log_path = try util.UndoLog.logPath(ctx.arena, ctx.io, ctx.cwd.environ, "copy-undo.zon");
    const entries = CopyUndoLog.read(ctx.arena, ctx.io, log_path) catch |err| switch (err) {
        error.UndoLogCorrupt => {
            try CopyUndoLog.write(ctx.io, log_path, &.{});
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

    // Pre-flight: validate every dest file/symlink still exists and clobber paths are intact.
    var preflight_ok = true;
    for (files) |file| {
        if (file.kind != .directory) {
            if (try ctx.cwd.statNoFollow(file.dest_path) == null) {
                try ctx.reporter.pushError("undo failed: dest file missing: ({s})", .{file.dest_path});
                preflight_ok = false;
            }
        }
        const clobber_info = ClobberInfo.fromEntry(file);
        if (try util.clobber_undo.preflight(ctx.cwd, clobber_info)) |problem| {
            try ctx.reporter.pushError("undo failed: clobber path {s}: ({s})", .{ problem.reason, problem.path });
            preflight_ok = false;
        }
        if (clobber_info.hasClobber()) {
            // Follow symlinks: a parent like /tmp is a symlink on macOS and is still a dir.
            if (std.fs.path.dirname(file.dest_path)) |parent| {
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

    // Step 1: Trash copied files and symlinks. Trash rather than delete: the user may
    // have edited the copy since, and undo must never destroy data.
    for (files) |file| {
        if (file.kind == .file or file.kind == .sym_link) {
            const dest_stat = try ctx.cwd.statNoFollow(file.dest_path) orelse continue;
            const trash_path = try ctx.cwd.trash(ctx.arena, file.dest_path, dest_stat.kind);
            if (!ctx.flag_silent) util.log("trashed: {s} > $trash/{s}", .{ file.dest_path, path.basename(trash_path) });
        }
    }

    // Step 2: Delete dir_created directories deepest-first (reverse order).
    var i = files.len;
    while (i > 0) {
        i -= 1;
        const file = files[i];
        if (file.kind == .directory and file.dir_created) {
            ctx.cwd.dir.deleteDir(ctx.io, file.dest_path) catch |err| switch (err) {
                // Already gone, or replaced by the user: nothing of ours is left to remove.
                error.FileNotFound, error.NotDir => {},
                error.DirNotEmpty => {
                    if (!ctx.flag_silent) util.log("warning: directory not empty, skipped: {s}", .{file.dest_path});
                },
                else => return err,
            };
        }
    }

    // Step 3: Reverse clobber for all items, last one first.
    i = files.len;
    while (i > 0) {
        i -= 1;
        const file = files[i];
        const clobber_info = ClobberInfo.fromEntry(file);
        if (clobber_info.hasClobber()) {
            // What is still at dest was put there after the copy. Stopping here would strand
            // the original, so move the newer item to the trash.
            if (try ctx.cwd.statNoFollow(file.dest_path)) |left_stat| {
                const trash_path = try ctx.cwd.trash(ctx.arena, file.dest_path, left_stat.kind);
                util.log("trashed: {s} > $trash/{s}", .{ file.dest_path, path.basename(trash_path) });
            }
            try util.clobber_undo.execute(ctx.cwd, file.dest_path, clobber_info);
        }
    }

    // Remove the entry from the log only after successful undo.
    try CopyUndoLog.write(ctx.io, log_path, entries[0 .. entries.len - 1]);

    if (!ctx.flag_silent) util.log("undo complete", .{});
}

pub fn logUsage() void {
    util.log("USAGE: copy src.. dest (--flags)", .{});
}

pub const Context = struct {
    arena: Allocator,
    io: std.Io,
    cwd: util.WorkDir,
    reporter: util.Reporter,

    args: ArgIterator = undefined,
    positionals: [][:0]const u8 = undefined,
    flag_help: bool = false,
    flag_version: bool = false,
    flag_undo: bool = false,
    flag_silent: bool = false,
    flag_dir_style: DirStyle = .NoCopy,
    flag_clobber_style: util.ClobberStyle = .NoClobber,
    flag_create: bool = false,
    flag_parser: FlagParser = .{
        .parseFn = implParseFn,
        .setArgIteratorFn = FlagParser.autoSetArgIterator(Context, "flag_parser", "args"),
        .setPositionalListFn = FlagParser.autoSetPositionalList(Context, "flag_parser", "positionals"),
        .setProgramPathFn = FlagParser.noopSetProgramPath,
    },

    pub fn init(arena: Allocator, process: std.process.Init) !Context {
        var result: Context = .{
            .arena = arena,
            .io = process.io,
            .cwd = util.WorkDir.cwd(process.io, process.environ_map),
            .reporter = util.Reporter.init(arena),
        };
        try FlagParser.parseProcessArgs(&result.flag_parser, result.arena, process.minimal.args);
        if (builtin.mode == .debug) {
            util.log("**************************************************************", .{});
            util.debugPrintArgIterator(&result.args, "args:", true);
            util.debugPrintPositionalList(result.positionals, "positionals:");
            util.debugPrintFlagFields(Context, result);
            util.log("**************************************************************", .{});
        }
        return result;
    }

    pub const DirStyle = enum(u8) {
        NoCopy = 0,
        Merge = 1,
        Dir = 2,

        /// greater priority wins
        pub fn setPriority(self: *DirStyle, value: DirStyle) void {
            if (@backingInt(value) > @backingInt(self.*)) {
                self.* = value;
            }
        }
    };

    const Flags = enum {
        @"--help",
        h,
        @"--version",
        v,
        @"--undo",
        u,
        @"--silent",
        s,
        @"--trash",
        t,
        @"--backup",
        b,
        @"--dir",
        d,
        @"--merge",
        m,
        @"--create",
        c,
    };

    pub fn implParseFn(flag_parser: *FlagParser, arg: []const u8, _: *ArgIterator) FlagParser.Error!FlagParser.ArgType {
        const self: *Context = @fieldParentPtr("flag_parser", flag_parser);
        var flag_iter = FlagIterator(Flags).init(arg);
        while (flag_iter.next()) |result| {
            switch (result) {
                .Flag => |flag| switch (flag) {
                    .h, .@"--help" => self.flag_help = true,
                    .v, .@"--version" => self.flag_version = true,
                    .u, .@"--undo" => self.flag_undo = true,
                    .s, .@"--silent" => self.flag_silent = true,
                    .c, .@"--create" => self.flag_create = true,
                    .t, .@"--trash" => self.flag_clobber_style.prioritySet(.Trash),
                    .b, .@"--backup" => self.flag_clobber_style.prioritySet(.Backup),
                    .d, .@"--dir" => self.flag_dir_style.setPriority(.Dir),
                    .m, .@"--merge" => self.flag_dir_style.setPriority(.Merge),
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
