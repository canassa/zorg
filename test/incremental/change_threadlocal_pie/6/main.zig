const std = @import("std");
const io = std.Io.Threaded.global_single_threaded.io();

pub fn main() !void {
    var stdout = std.Io.File.stdout().writerStreaming(io, &.{});
    try stdout.interface.print("{d}\n", .{direct()});
}

/// Not used in every update, so that its relocation to `number` can be out of date.
const pointer: *const u32 = &number;
fn indirect() u32 {
    const ptr: *const volatile *const u32 = &pointer;
    return ptr.*.*;
}
fn direct() u32 {
    number += 1;
    return number;
}

export threadlocal var number: u32 = 4;
