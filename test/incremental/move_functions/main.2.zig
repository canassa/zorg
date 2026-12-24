const std = @import("std");

pub fn main() !void {
    var x: u32 = 1;
    _ = &x;
    x +%= f0(x);
    x +%= f1(x);
    x +%= f2(x);
    x +%= f3(x);
    x +%= f4(x);
    x +%= f5(x);
    const io = std.Io.Threaded.global_single_threaded.io();
    var stdout_writer = std.Io.File.stdout().writerStreaming(io, &.{});
    try stdout_writer.interface.print("{d}\n", .{x});
}
noinline fn f0(x: u32) u32 {
    var v0: u32 = x;
    v0 +%= 1;
    var v1: u32 = x;
    v1 +%= 2;
    var v2: u32 = x;
    v2 +%= 3;
    return x +% v0 +% v1 +% v2;
}
noinline fn f1(x: u32) u32 {
    var v0: u32 = x;
    v0 +%= 1;
    var v1: u32 = x;
    v1 +%= 2;
    var v2: u32 = x;
    v2 +%= 3;
    return x +% v0 +% v1 +% v2;
}
noinline fn f2(x: u32) u32 {
    var v0: u32 = x;
    v0 +%= 1;
    var v1: u32 = x;
    v1 +%= 2;
    var v2: u32 = x;
    v2 +%= 3;
    return x +% v0 +% v1 +% v2;
}
noinline fn f3(x: u32) u32 {
    var v0: u32 = x;
    v0 +%= 1;
    var v1: u32 = x;
    v1 +%= 2;
    var v2: u32 = x;
    v2 +%= 3;
    return x +% v0 +% v1 +% v2;
}
noinline fn f4(x: u32) u32 {
    var v0: u32 = x;
    v0 +%= 1;
    var v1: u32 = x;
    v1 +%= 2;
    var v2: u32 = x;
    v2 +%= 3;
    return x +% v0 +% v1 +% v2;
}
noinline fn f5(x: u32) u32 {
    var v0: u32 = x;
    v0 +%= 1;
    var v1: u32 = x;
    v1 +%= 2;
    var v2: u32 = x;
    v2 +%= 3;
    return x +% v0 +% v1 +% v2;
}
