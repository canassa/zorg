const std = @import("std");
const io = std.Io.Threaded.global_single_threaded.io();

pub fn main() !void {
    direct();
    other();
    try std.Io.File.stdout().writeStreamingAll(io, "success\n");
}

fn direct() void {
    middle();
}
fn middle() void {
    broken();
}
fn other() void {
    second();
}
fn first() void {
    _ = First;
}
fn second() void {
    _ = Second;
}
fn broken() void {
    @compileError("reached");
}
const First = struct {
    const x: u32 = 1;
    comptime {
        @export(&x, .{ .name = "value" });
    }
};
const Second = struct {
    const y: u32 = 2;
    comptime {
        @export(&y, .{ .name = "value" });
    }
};
