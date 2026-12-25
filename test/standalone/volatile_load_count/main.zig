//! Loads through pointers to volatile memory happen as often as in the source, and read only the bytes that they name,
//! also if their result is extended at once.

const std = @import("std");
const linux = std.os.linux;

const page = 4096;

/// The first page can only be read while one instruction runs, the second one never.
var pages: [*]align(page) u8 = undefined;
var accesses: u32 = 0;
var lowest: usize = 0;

/// Makes the CPU stop after the next instruction, or not any more.
fn stepOnce(context: ?*anyopaque, is_on: bool) void {
    // The flags are the 18th register behind `flags`, `link` and `stack`.
    const flags: *u64 = @ptrFromInt(@intFromPtr(context.?) + 40 + 17 * 8);
    flags.* = if (is_on) flags.* | 0x100 else flags.* & ~@as(u64, 0x100);
}

fn onFault(_: linux.SIG, info: *const linux.siginfo_t, context: ?*anyopaque) callconv(.c) void {
    const address = @intFromPtr(info.fields.sigfault.addr);
    if (address < @intFromPtr(pages) or address >= @intFromPtr(pages) + page) linux.exit_group(2);
    accesses += 1;
    lowest = address;
    if (linux.errno(linux.mprotect(pages, page, .{ .READ = true, .WRITE = true })) != .SUCCESS) linux.exit_group(3);
    stepOnce(context, true);
}

fn onStep(_: linux.SIG, _: *const linux.siginfo_t, context: ?*anyopaque) callconv(.c) void {
    if (linux.errno(linux.mprotect(pages, page, .{})) != .SUCCESS) linux.exit_group(4);
    stepOnce(context, false);
}

noinline fn once(comptime T: type, comptime Wide: type, p: *const volatile T) Wide {
    return p.*;
}

noinline fn twice(comptime T: type, comptime Wide: type, p: *const volatile T) Wide {
    const first: Wide = p.*;
    const second: Wide = p.*;
    return first +% second;
}

noinline fn unused(comptime T: type, p: *const volatile T) void {
    _ = p.*;
}

/// In the condition of a loop, and behind a pointer that is computed.
noinline fn untilZero(comptime T: type, p: [*]const volatile T, index: usize, limit: u32) u32 {
    var count: u32 = 0;
    while (p[index + 1] != 0) {
        count += 1;
        if (count == limit) break;
    }
    return count;
}

fn expectLoads(count: u32, address: usize) void {
    // Only the signal handler changes these.
    const actual: *volatile u32 = &accesses;
    if (actual.* != count or @as(*volatile usize, &lowest).* != address) linux.exit_group(5);
    actual.* = 0;
}

fn check(comptime T: type, comptime Wide: type) void {
    // The last bytes in front of the page that nothing can read.
    const p: *volatile T = @ptrCast(@alignCast(pages + page - @sizeOf(T)));
    if (linux.errno(linux.mprotect(pages, page, .{ .READ = true, .WRITE = true })) != .SUCCESS) linux.exit_group(6);
    const value: T = if (@typeInfo(T).int.signedness == .signed) -3 else std.math.maxInt(T) - 2;
    p.* = value;
    if (linux.errno(linux.mprotect(pages, page, .{})) != .SUCCESS) linux.exit_group(7);

    if (once(T, Wide, p) != value) linux.exit_group(8);
    expectLoads(1, @intFromPtr(p));
    if (twice(T, Wide, p) != @as(Wide, value) +% value) linux.exit_group(9);
    expectLoads(2, @intFromPtr(p));
    unused(T, p);
    expectLoads(1, @intFromPtr(p));
    var index: usize = 6;
    _ = &index;
    if (untilZero(T, @ptrFromInt(@intFromPtr(p) - 7 * @sizeOf(T)), index, 5) != 5) linux.exit_group(10);
    expectLoads(5, @intFromPtr(p));
}

pub fn main() void {
    const memory = std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(page), 2 * page) catch unreachable;
    pages = memory.ptr;
    if (linux.errno(linux.mprotect(pages + page, page, .{})) != .SUCCESS) linux.exit_group(11);
    for ([_]linux.SIG{ .SEGV, .TRAP }, [_]linux.Sigaction.sigaction_fn{ onFault, onStep }) |signal, handler| {
        const action: linux.Sigaction = .{ .handler = .{ .sigaction = handler }, .mask = linux.sigemptyset(), .flags = linux.SA.SIGINFO };
        _ = linux.sigaction(signal, &action, null);
    }
    inline for (.{ u8, i8, u16, i16, u32, i32 }) |T| inline for (.{ 32, 64 }) |bits| {
        check(T, @Int(@typeInfo(T).int.signedness, bits));
    };
}
