const std = @import("std");

pub fn isTTY(io: std.Io) !bool {
    return std.Io.File.stdout().isTty(io);
}

pub fn winsize() !std.posix.winsize {
    const stdout = std.Io.File.stdout();
    var result: std.posix.winsize = undefined;
    const status = std.posix.system.ioctl(stdout.handle, std.posix.T.IOCGWINSZ, @intFromPtr(&result));
    if (status != 0) {
        return error.WinsizeNotFound;
    }
    return result;
}
