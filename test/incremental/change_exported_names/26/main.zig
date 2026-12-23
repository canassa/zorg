const std = @import("std");
const io = std.Io.Threaded.global_single_threaded.io();

const c = struct {
    extern fn foo() u32;
    extern fn bar() u32;
};

pub fn main() !void {
    var stdout = std.Io.File.stdout().writerStreaming(io, &.{});
    try stdout.interface.print("{d} {d}\n", .{ weak(), callOther() });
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

const Foo = *const fn () callconv(.c) u32;
var weak_foo: ?Foo = @extern(?Foo, .{ .name = "foo", .linkage = .weak });
fn weak() u32 {
    const ptr: *volatile ?Foo = &weak_foo;
    return if (ptr.*) |f| f() else 9;
}
comptime {
    @export(&one, .{ .name = "foo" });
}
comptime {
    @export(&two, .{ .name = "bar" });
}
