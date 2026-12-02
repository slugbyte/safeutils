const std = @import("std");
const Io = std.Io;

pub const StdIo = std.process.SpawnOptions.StdIo;

pub const SpawnOptions = struct {
    args: []const []const u8,
    stdin: StdIo = .ignore,
    stdout: StdIo = .ignore,
    stderr: StdIo = .ignore,
    expand_arg0: std.process.ArgExpansion = .no_expand,
    cwd: std.process.Child.Cwd = .inherit,
    environ_map: ?*const std.process.Environ.Map = null,
};

pub fn spawn(io: Io, opt: SpawnOptions) !std.process.Child {
    return std.process.spawn(io, .{
        .argv = opt.args,
        .stdin = opt.stdin,
        .stdout = opt.stdout,
        .stderr = opt.stderr,
        .expand_arg0 = opt.expand_arg0,
        .cwd = opt.cwd,
        .environ_map = opt.environ_map,
    });
}

pub fn exists(io: Io, exe_name: []const u8) !bool {
    var child = try spawn(io, .{ .args = &.{ "which", exe_name } });
    switch (try child.wait(io)) {
        .exited => |status| {
            return status == 0;
        },
        else => return error.UnexpectedTerm,
    }
}
