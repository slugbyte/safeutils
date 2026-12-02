const std = @import("std");

/// Environment variables for the process, see `std.process.Init.environ_map`.
pub const Map = std.process.Environ.Map;

/// get an env var or null
pub fn getOptional(environ: *const Map, key: []const u8) ?[]const u8 {
    return environ.get(key);
}

/// check if an env var is set
pub fn exists(environ: *const Map, key: []const u8) bool {
    return environ.contains(key);
}
