//! Checks whether the call of `check` in `main` was inlined: the panic in it returns to an address
//! in the code of `check` if it was called, and in the code of `main` if not.

const std = @import("std");

pub const panic = std.debug.FullPanic(panicImpl);

var expect_inlined = false;

fn panicImpl(_: []const u8, first_trace_addr: ?usize) noreturn {
    const start = @intFromPtr(&check);
    const offset = first_trace_addr.? -% start;
    const inlined = offset > 128;
    std.process.exit(if (inlined == expect_inlined) 0 else 1);
}

fn check(ok: bool) void {
    if (!ok) unreachable;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    expect_inlined = std.mem.eql(u8, args[1], "inlined");
    check(args.len == 3);
}
