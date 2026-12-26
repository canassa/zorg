const std = @import("std");

/// What the panic handler has to see.
var steps: u64 = 0;
var local: *const [2]u64 = undefined;

pub const panic = std.debug.FullPanic(struct {
    fn panic(message: []const u8, _: ?usize) noreturn {
        if (!std.mem.eql(u8, message, "integer overflow")) std.process.exit(1);
        if (steps != 7) std.process.exit(2);
        if (local[0] != 7 or local[1] != 21) std.process.exit(3);
        std.process.exit(0);
    }
}.panic);

noinline fn add(sums: []u8, values: []const u8, result: *[2]u64) u64 {
    var own: [2]u64 = .{ 0, 0 };
    local = &own;
    var a: u64 = 1;
    var b: u64 = 2;
    var c: u64 = 3;
    for (sums, values) |*sum, value| {
        // All of this is only there for the panic in the last round.
        steps += 1;
        own[0] += 1;
        own[1] += 3;
        sum.* += value;
        a = a *% 3 +% b;
        b ^= a +% c;
        c +%= b ^ sum.*;
    }
    result.* = own;
    return a ^ b ^ c;
}

pub fn main() !void {
    var sums: [8]u8 = .{ 1, 2, 3, 4, 5, 6, 250, 7 };
    const values: [8]u8 = .{ 9, 9, 9, 9, 9, 9, 9, 9 };
    var result: [2]u64 = undefined;
    const x = add(&sums, &values, &result);
    if (x == 1) return error.Unexpected;
    return error.TestFailed;
}

// run
// backend=selfhosted,llvm
// target=x86_64-linux,aarch64-linux
