const std = @import("std");
const io = std.Io.Threaded.global_single_threaded.io();

pub fn main() !void {
    var stdout = std.Io.File.stdout().writerStreaming(io, &.{});
    try stdout.interface.print("{d} {s}\n", .{ pointer.*, text });
}

var number: u32 = 4;
threadlocal var pointer: *u32 = &number;
threadlocal var text: []const u8 = "four";
