const builtin = @import("builtin");
const std = @import("std");

var target: u32 = 7;
threadlocal var data: *u32 = &target;
threadlocal var text: []const u8 = "text";
threadlocal var function: *const fn () u32 = &get;

fn get() u32 {
    return target;
}

const c = struct {
    extern "c" fn getpid() c_int;
    extern "c" var environ: ?*anyopaque;

    threadlocal var function: *const fn () callconv(.c) c_int = &getpid;
    threadlocal var data: *?*anyopaque = &environ;
};

pub fn main() !void {
    check();
    const thread = try std.Thread.spawn(.{}, check, .{});
    thread.join();
}

fn check() void {
    if (data != &target) @panic("wrong pointer to data");
    if (!std.mem.eql(u8, text, "text")) @panic("wrong pointer to a constant");
    if (function() != 7) @panic("wrong pointer to a function");
    if (builtin.link_libc) {
        if (c.function() <= 0) @panic("wrong pointer to an extern function");
        if (c.data != &c.environ) @panic("wrong pointer to extern data");
    }
}
