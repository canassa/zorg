const std = @import("std");
const io = std.Io.Threaded.global_single_threaded.io();

const c = struct {
    extern fn foo() u32;
    extern fn bar() u32;
};

pub fn main() !void {
    var stdout = std.Io.File.stdout().writerStreaming(io, &.{});
    try stdout.interface.print("{d} {d} {d}\n", .{ call(), callOther(), new0() });
}

/// Nothing in here changes, only what the names refer to.
fn call() u32 {
    return c.foo();
}
fn callOther() u32 {
    return c.bar();
}
fn unrelated() u32 {
    return 0;
}

fn one() callconv(.c) u32 {
    return 1;
}
fn two() callconv(.c) u32 {
    return 2;
}

fn new0() u32 {
    return 0;
}
comptime {
    @export(&one, .{ .name = "foo", .visibility = .hidden });
}
comptime {
    @export(&two, .{ .name = "bar", .visibility = .hidden });
}
