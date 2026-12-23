//! Loops that start with a call, whose return address says where they start.

const std = @import("std");

var heads: [2]usize = undefined;

noinline fn head(comptime index: usize) void {
    // The `call` in front of the return address takes five bytes.
    heads[index] = @returnAddress() - 5;
}

var count: u32 = 3;

/// `n` moves the loops to different places.
noinline fn loops(comptime n: usize) void {
    inline for (0..n) |_| count +%= 7;
    count = 3;
    while (true) {
        head(0);
        count -= 1;
        if (count == 0) break;
    }
    inline for (0..n) |_| count +%= 7;
    count = 3;
    while (true) {
        while (true) {
            head(1);
            if (count % 2 == 0) break;
            count -= 1;
        }
        count >>= 1;
        if (count == 0) break;
    }
}

pub fn main() !void {
    inline for (0..16) |n| {
        loops(n);
        for (heads) |address| if (address % 64 != 0) {
            std.debug.print("n={d}: loop at 0x{x}\n", .{ n, address });
            return error.Unaligned;
        };
    }
}
