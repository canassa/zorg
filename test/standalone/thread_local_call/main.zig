//! `__tls_get_addr` may overwrite all vector registers. The one of glibc rarely does, so this wraps it.

const std = @import("std");

export threadlocal var program_step: f64 = 2;

extern fn setStep(x: f64) void;
extern fn floats(n: usize) f64;
extern fn small(n: usize) f32;
extern fn vectors(n: usize) f32;
extern fn integers(n: usize) u64;
extern fn external(n: usize) f64;
extern fn cold(n: usize) f64;

const TlsIndex = extern struct { module: u64, offset: u64 };
var real: *const fn (*const TlsIndex) callconv(.c) *anyopaque = undefined;
var calls: usize = 0;

export fn __tls_get_addr(index: *const TlsIndex) callconv(.c) *anyopaque {
    calls += 1;
    const address = real(index);
    asm volatile (
        \\ pcmpeqd %%xmm12, %%xmm12
        \\ pcmpeqd %%xmm13, %%xmm13
        \\ pcmpeqd %%xmm14, %%xmm14
        \\ pcmpeqd %%xmm15, %%xmm15
        ::: .{ .xmm12 = true, .xmm13 = true, .xmm14 = true, .xmm15 = true });
    return address;
}

pub fn main() !void {
    // `RTLD_NEXT`
    const next: ?*anyopaque = @ptrFromInt(std.math.maxInt(usize));
    real = @ptrCast(@alignCast(std.c.dlsym(next, "__tls_get_addr") orelse return error.NoTlsGetAddr));

    try check(1);
    const thread = try std.Thread.spawn(.{}, checkThread, .{});
    thread.join();
    // Otherwise this tests nothing.
    if (calls == 0) return error.NoCall;
}

fn checkThread() void {
    check(3) catch |err| std.debug.panic("{t}", .{err});
}

fn check(x: f64) !void {
    setStep(x);
    // 1, 1.5 + x, ... after 4 rounds
    var sum: f64 = 1;
    for (0..4) |_| sum = sum * 1.5 + x;
    try expect(f64, sum + 101, floats(4));
    try expect(f32, @floatCast(1 + 4 * x + 11 + 102), small(4));
    try expect(f32, @floatCast(10 + 16 * x + 200), vectors(4));
    try expect(u64, 13 + 20 + 300, integers(4));
    try expect(f64, 1 + 8 + 101, external(4));
    try expect(f64, 1 + 4 + 100 + x, cold(4));
}

fn expect(comptime T: type, expected: T, actual: T) !void {
    if (expected == actual) return;
    std.debug.print("expected {d}, found {d}\n", .{ expected, actual });
    return error.WrongValue;
}
