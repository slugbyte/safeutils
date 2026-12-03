const std = @import("std");
const util = @import("../root.zig");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const EnvMap = util.env.Map;

/// Returns $XDG_CACHE_HOME if set, otherwise falls back to $HOME/.cache.
pub fn xdgCacheHome(allocator: Allocator, environ: *const EnvMap) ![]const u8 {
    if (util.env.getOptional(environ, "XDG_CACHE_HOME")) |xdg_path| {
        return allocator.dupe(u8, xdg_path);
    }
    const home_dirpath = home(environ);
    return std.fs.path.join(allocator, &.{
        home_dirpath,
        ".cache",
    });
}

/// Returns $XDG_DATA_HOME if set, otherwise falls back to $HOME/.local/share.
pub fn xdgDataHome(allocator: Allocator, environ: *const EnvMap) ![]const u8 {
    if (util.env.getOptional(environ, "XDG_DATA_HOME")) |xdg_path| {
        return allocator.dupe(u8, xdg_path);
    }
    const home_dirpath = home(environ);
    return std.fs.path.join(allocator, &.{
        home_dirpath,
        ".local/share",
    });
}

pub fn home(environ: *const EnvMap) []const u8 {
    return util.env.getOptional(environ, "HOME") orelse @panic("env $HOME needs to exist");
}

pub fn trash(allocator: Allocator, environ: *const EnvMap) ![]const u8 {
    switch (builtin.os.tag) {
        .linux => {
            var data_home_sa = util.StackFilepathAllocator.empty;
            const data_home = try xdgDataHome(data_home_sa.allocatorInvalidatePrevious(), environ);
            return std.fs.path.join(allocator, &.{
                data_home,
                "Trash/files",
            });
        },
        .macos => {
            const home_dirpath = home(environ);
            return std.fs.path.join(allocator, &.{
                home_dirpath,
                ".Trash",
            });
        },
        else => @compileError("os not supported"),
    }
}

/// default .trashinfo dir
/// linux: $XDG_DATA_HOME/Trash/info (freedesktop trash spec)
/// macOS: $XDG_CACHE_HOME/safeutils/trash (Finder does not use .trashinfo files)
pub fn trashInfo(allocator: Allocator, environ: *const EnvMap) ![]const u8 {
    switch (builtin.os.tag) {
        .linux => {
            var data_home_sa = util.StackFilepathAllocator.empty;
            const data_home = try xdgDataHome(data_home_sa.allocatorInvalidatePrevious(), environ);
            return std.fs.path.join(allocator, &.{
                data_home,
                "Trash/info",
            });
        },
        .macos => {
            var cache_home_sa = util.StackFilepathAllocator.empty;
            const cache_home = try xdgCacheHome(cache_home_sa.allocatorInvalidatePrevious(), environ);
            return std.fs.path.join(allocator, &.{
                cache_home,
                "safeutils/trash",
            });
        },
        else => @compileError("os not supported"),
    }
}

/// if the original_path is not absolute it joins the original_path with CWD
/// WARN: dont try to free the slice returned by this function directly, instead you should
/// pass an (arena or stack) allocator!
pub fn cwdAbsoluteFilepath(arena: Allocator, io: Io, original_path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(original_path)) {
        return original_path;
    } else {
        var cwd_path_buffer: util.FilepathBuffer = undefined;
        const cwd_path_len = try Io.Dir.cwd().realPath(io, &cwd_path_buffer);
        return try std.fs.path.resolve(arena, &.{ cwd_path_buffer[0..cwd_path_len], original_path });
    }
}
