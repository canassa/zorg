//! Checks whether one of many calls of a function was inlined. Exits with 0 if it was: the panic in the
//! function then returns to an address in the caller.

const std = @import("std");

pub const panic = std.debug.FullPanic(panicImpl);

var callee_start: usize = undefined;
var caller_start: usize = undefined;

fn panicImpl(_: []const u8, first_trace_addr: ?usize) noreturn {
    // The address is in the function which starts last before it.
    const address = first_trace_addr.?;
    std.process.exit(if (address -% caller_start < address -% callee_start) 0 else 1);
}

/// Costs more than `optimized_threshold` and less than `optimized_leaf_threshold`.
fn leaf(x: u32, ok: bool) u32 {
    var y = x;
    inline for (0..5) |i| y = (y *% 3) ^ @as(u32, i);
    if (!ok) unreachable;
    return y;
}

/// Costs more than `optimized_leaf_threshold`.
fn costly(x: u32, ok: bool) u32 {
    var y = x;
    inline for (0..9) |i| y = (y *% 3) ^ @as(u32, i);
    if (!ok) unreachable;
    return y;
}

/// As costly as `leaf`.
fn withCall(x: u32, ok: bool) u32 {
    var y = x;
    inline for (0..3) |i| y = (y *% 3) ^ @as(u32, i);
    other();
    if (!ok) unreachable;
    return y;
}

noinline fn other() void {}

fn withLoop(x: u32, ok: bool) u32 {
    var y = x;
    inline for (0..3) |i| y = (y *% 3) ^ @as(u32, i);
    while (y > 1000) y /= 2;
    if (!ok) unreachable;
    return y;
}

fn Caller(comptime callee: fn (u32, bool) u32, comptime index: usize) type {
    return struct {
        comptime {
            _ = index;
        }

        noinline fn call(x: u32, ok: bool) u32 {
            return callee(x, ok);
        }
    };
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const index = try std.fmt.parseInt(usize, args[2], 10);
    // More than `max_leaf_copies`.
    inline for (.{ "leaf", "costly", "withCall", "withLoop" }, .{ leaf, costly, withCall, withLoop }) |name, callee| {
        if (std.mem.eql(u8, args[1], name)) {
            callee_start = @intFromPtr(&callee);
            inline for (0..70) |i| {
                const caller = Caller(callee, i).call;
                caller_start = @intFromPtr(&caller);
                std.mem.doNotOptimizeAway(caller(i, index != i));
            }
        }
    }
    return error.NotReached;
}
