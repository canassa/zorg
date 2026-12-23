//! A volatile load of a struct reads all of it, also if one field is used.

const std = @import("std");
const linux = std.os.linux;

const page = 4096;
const S = extern struct { used: u64, other: [6]u64 };

fn onFault(_: linux.SIG) callconv(.c) void {
    linux.exit_group(0);
}

noinline fn load(p: *const volatile S) u64 {
    const v = p.*;
    return v.used;
}

pub fn main() void {
    const memory = std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(std.heap.page_size_min), 2 * page) catch unreachable;
    // `used` is in the first page, a part of `other` in the second one, which cannot be read.
    const p: *S = @ptrCast(@alignCast(memory[page - 16 ..]));
    p.used = 5;
    if (linux.errno(linux.mprotect(memory.ptr + page, page, .{})) != .SUCCESS) linux.exit_group(2);
    const action: linux.Sigaction = .{ .handler = .{ .handler = onFault }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.SEGV, &action, null);
    std.mem.doNotOptimizeAway(load(p));
    linux.exit_group(1);
}
