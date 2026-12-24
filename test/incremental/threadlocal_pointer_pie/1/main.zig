const std = @import("std");
const io = std.Io.Threaded.global_single_threaded.io();

pub fn main() !void {
    var stdout = std.Io.File.stdout().writerStreaming(io, &.{});
    try stdout.interface.print("{d} {s} {d}\n", .{ pointer.*, text, many[count - 1].* });
}

var number: u32 = 4;
threadlocal var pointer: *u32 = &number;
threadlocal var text: []const u8 = "four";

/// Large enough to move the other thread locals.
const count = 20_000;
var numbers: [count]u32 = @splat(5);
threadlocal var many: [count]*u32 = pointers: {
    @setEvalBranchQuota(count + 1);
    var result: [count]*u32 = undefined;
    for (&result, 0..) |*ptr, i| ptr.* = &numbers[i];
    break :pointers result;
};
