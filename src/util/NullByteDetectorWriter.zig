const std = @import("std");

/// Used to detect if a file is a binary file, inspired by [Vjekoslav Krajačić's talk on File Pilot](https://www.youtube.com/watch?v=bUOOaXf9qIM)
/// if a file contains a null byte `0` its a binary file otherwise its a text file
/// NOTE: you should ignore all `count` and `err` values returned from `.interface` fns
const NullByteDetectorWriter = @This();

/// true if the writer ever receives a null byte `0`
contains_null: bool = false,
/// you should ignore all `count` and `err` values returned from `.interface` fns
interface: std.Io.Writer,

/// buffer.len must be greater than 0
pub fn init(buffer: []u8) !NullByteDetectorWriter {
    std.debug.assert(buffer.len > 0);
    return .{
        .interface = .{
            .buffer = buffer,
            .vtable = &.{
                .drain = implDrain,
            },
        },
    };
}

fn implDrain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    std.debug.assert(data.len > 0);
    var self = @as(*NullByteDetectorWriter, @fieldParentPtr("interface", w));
    const buffered = w.buffered();
    w.end = 0;
    for (buffered) |char| {
        if (char == 0) {
            self.contains_null = true;
            return std.Io.Writer.Error.WriteFailed; // null found so stop and terminate future writes
        }
    }

    // The drain contract requires returning exactly how many bytes of `data` were consumed,
    // otherwise Reader.stream and writeSplatAll miscount and can panic or re-read bytes.
    var consumed: usize = 0;
    for (data, 0..) |item, index| {
        for (item) |char| {
            if (char == 0) {
                self.contains_null = true;
                return std.Io.Writer.Error.WriteFailed; // null found so stop and terminate future writes
            }
        }
        const repeat = if (index == data.len - 1) splat else 1;
        consumed += item.len * repeat;
    }
    return consumed;
}

const t = std.testing;

test "TEST: NullByteDetectorWriter sees bytes still in the buffer after flush" {
    var buffer: [1024]u8 = undefined;
    var detector = try NullByteDetectorWriter.init(&buffer);
    detector.interface.writeAll("tiny\x00png") catch {};
    try t.expect(!detector.contains_null);
    detector.interface.flush() catch {};
    try t.expect(detector.contains_null);
}

test "TEST: NullByteDetectorWriter reports text as text" {
    var buffer: [4]u8 = undefined;
    var detector = try NullByteDetectorWriter.init(&buffer);
    try detector.interface.writeAll("hello world, longer than the buffer");
    try detector.interface.flush();
    try t.expect(!detector.contains_null);
}
