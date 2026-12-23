//! Exits with 0 if the whole stack can be unwound with the unwind information of its functions.

const std = @import("std");

extern fn object(x: u32) u32;

noinline fn trace() bool {
    var addresses: [32]usize = undefined;
    const stack = std.debug.captureCurrentStackTrace(.{}, &addresses);
    return stack.return_addresses.len > 2 and stack.skipped == .none;
}

pub fn main() void {
    std.mem.doNotOptimizeAway(object(1));
    std.process.exit(if (trace()) 0 else 1);
}
