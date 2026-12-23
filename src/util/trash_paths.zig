const std = @import("std");
const builtin = @import("builtin");
const util = @import("../root.zig");

const Allocator = std.mem.Allocator;

pub const ENV_TRASH_DIR = "SAFEUTILS_TRASH_DIR";
pub const ENV_TRASH_INFO_DIR = "SAFEUTILS_TRASH_INFO_DIR";

pub const ResolveOptions = struct {
    cli_trash_dir: ?[]const u8 = null,
    cli_trash_info_dir: ?[]const u8 = null,
};

pub const TrashPaths = struct {
    files_dir: []const u8,
    info_dir: []const u8,
    /// macOS only: trash with the system trash command (Finder compatible)
    /// when it is installed. false when the trash dir was overridden, since
    /// the system command always uses the user's real trash.
    use_system_trash: bool = false,
};

pub fn resolve(allocator: Allocator, environ: *const util.env.Map, options: ResolveOptions) !TrashPaths {
    const env_trash_dir = nonEmptyVar(environ, ENV_TRASH_DIR);
    const env_trash_info_dir = nonEmptyVar(environ, ENV_TRASH_INFO_DIR);

    const files_dir = if (options.cli_trash_dir) |path|
        path
    else if (env_trash_dir) |path|
        path
    else
        try util.dirpath.trash(allocator, environ);

    const info_dir = switch (builtin.os.tag) {
        .linux => blk: {
            if (options.cli_trash_info_dir) |path| {
                break :blk path;
            }
            if (env_trash_info_dir) |path| {
                break :blk path;
            }
            if (options.cli_trash_dir != null or env_trash_dir != null) {
                break :blk try deriveInfoDirFromFilesDir(allocator, files_dir);
            }
            break :blk try util.dirpath.trashInfo(allocator, environ);
        },
        // macOS keeps .trashinfo files for ~/.Trash in safeutils' own dir (see
        // dirpath.trashInfo). An overridden trash dir gets its own info dir, like on
        // linux: sharing the default one would let --prune against the custom dir
        // delete every real trashinfo, and same-named items would overwrite them.
        .macos => blk: {
            if (options.cli_trash_info_dir) |path| {
                break :blk path;
            }
            if (env_trash_info_dir) |path| {
                break :blk path;
            }
            if (options.cli_trash_dir != null or env_trash_dir != null) {
                const default_files_dir = try util.dirpath.trash(allocator, environ);
                if (!std.mem.eql(u8, std.mem.trimEnd(u8, files_dir, "/"), std.mem.trimEnd(u8, default_files_dir, "/"))) {
                    break :blk try deriveInfoDirFromFilesDir(allocator, files_dir);
                }
            }
            break :blk try util.dirpath.trashInfo(allocator, environ);
        },
        else => @compileError("os not supported"),
    };

    return .{
        .files_dir = files_dir,
        .info_dir = info_dir,
        .use_system_trash = builtin.os.tag == .macos and
            options.cli_trash_dir == null and env_trash_dir == null,
    };
}

/// `VAR= cmd` is a common way to unset a var for one command. An empty dir would mean the
/// cwd, where --prune finds no trash files and deletes every .trashinfo as dead.
fn nonEmptyVar(environ: *const util.env.Map, key: []const u8) ?[]const u8 {
    const value = util.env.getOptional(environ, key) orelse return null;
    if (value.len == 0) return null;
    return value;
}

fn deriveInfoDirFromFilesDir(allocator: Allocator, files_dir: []const u8) ![]const u8 {
    const parent = std.fs.path.dirname(files_dir) orelse return error.InvalidTrashFilesDir;
    return std.fs.path.join(allocator, &.{ parent, "info" });
}
