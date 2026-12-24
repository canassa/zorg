const File = @import("File.zig");

pub fn main() !void {
    const io = @import("std").Io.Threaded.global_single_threaded.io();
    var stdout_writer = @import("std").Io.File.stdout().writerStreaming(io, &.{});
    try stdout_writer.interface.print("{d}\n", .{File.sizeOfPair()});
}
