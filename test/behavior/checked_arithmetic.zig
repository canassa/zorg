//! Checked `+`, `-` and `*` right up to their limits, where a backend that tests
//! the wrong flag or loses the result across the check gives itself away.
//! Overflows that must panic are in `test/cases/safety/integer overflow of every width.zig`.

const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

noinline fn add(comptime T: type, a: T, b: T) T {
    return a + b;
}
noinline fn sub(comptime T: type, a: T, b: T) T {
    return a - b;
}
noinline fn mul(comptime T: type, a: T, b: T) T {
    return a * b;
}

fn testInt(comptime T: type) !void {
    const min = std.math.minInt(T);
    const max = std.math.maxInt(T);
    const half: T = @as(T, 1) << (@bitSizeOf(T) / 2 - 1);
    const values = [_]T{ min, min + 1, min / 2, min +| 3, 0, 1, 2, 3, half - 1, half, half + 1, max / 3, max / 2, max / 2 + 1, max - 1, max };
    var checked: usize = 0;
    for (values) |a| for (values) |b| {
        const sum, const sum_overflow = @addWithOverflow(a, b);
        if (sum_overflow == 0) {
            try expectEqual(sum, add(T, a, b));
            checked += 1;
        }
        const difference, const difference_overflow = @subWithOverflow(a, b);
        if (difference_overflow == 0) {
            try expectEqual(difference, sub(T, a, b));
            checked += 1;
        }
        const product, const product_overflow = @mulWithOverflow(a, b);
        if (product_overflow == 0) {
            try expectEqual(product, mul(T, a, b));
            checked += 1;
        }
    };
    try expect(checked > values.len * 3);
}

test "checked arithmetic up to the limits of small and register sized integers" {
    inline for (.{ u8, i8, u16, i16, u32, i32, u64, i64 }) |T| try testInt(T);
}

test "checked arithmetic up to the limits of odd width integers" {
    inline for (.{ u4, i4, u7, i7, u9, i9, u15, i15, u24, i24, u31, i31, u33, i33, u63, i63 }) |T| try testInt(T);
}

test "checked arithmetic up to the limits of wide integers" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    inline for (.{ u65, i65, u100, i100, u127, i127, u128, i128 }) |T| try testInt(T);
}

test "checked arithmetic up to the limits of big integers" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    inline for (.{ u129, i129, u192, i192, u255, i255, u256, i256 }) |T| try testInt(T);
}

test "checked arithmetic on vectors" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        fn run(comptime T: type) !void {
            const V = @Vector(4, T);
            const max = std.math.maxInt(T);
            const min = std.math.minInt(T);
            const a: V = .{ max - 1, min, 3, max / 2 };
            const b: V = .{ 1, 0, 2, 2 };
            try expectEqual(V{ max, min, 5, max / 2 + 2 }, add(V, a, b));
            try expectEqual(V{ max - 2, min, 1, max / 2 - 2 }, sub(V, a, b));
            try expectEqual(V{ max - 1, 0, 6, max / 2 * 2 }, mul(V, a, b));
        }
    };
    inline for (.{ u8, i8, i16, u32, i32, u33, u64, i64 }) |T| try S.run(T);
}

test "checked arithmetic with constant and memory operands" {
    const S = struct {
        bytes: [4]u8 = .{ 250, 5, 7, 9 },
        a: u64 = std.math.maxInt(u64) - 10,
        b: i32 = std.math.minInt(i32) + 10,
        c: u7 = 120,

        noinline fn run(s: *@This()) !void {
            try expectEqual(255, s.bytes[0] + 5);
            try expectEqual(255, 5 + s.bytes[0]);
            try expectEqual(255, s.bytes[0] + s.bytes[1]);
            try expectEqual(0, s.bytes[1] - 5);
            try expectEqual(0, 5 - s.bytes[1]);
            try expectEqual(63, s.bytes[2] * s.bytes[3]);
            try expectEqual(250, s.bytes[0] * 1);
            try expectEqual(std.math.maxInt(u64), s.a + 10);
            try expectEqual(0, s.a - (std.math.maxInt(u64) - 10));
            try expectEqual(std.math.minInt(i32), s.b - 10);
            try expectEqual(std.math.minInt(i32) + 9, s.b + -1);
            try expectEqual(127, s.c + 7);
            s.a += 10;
            s.b -= 10;
            s.c += 7;
            s.bytes[0] += 5;
            try expectEqual(std.math.maxInt(u64), s.a);
            try expectEqual(std.math.minInt(i32), s.b);
            try expectEqual(127, s.c);
            try expectEqual([4]u8{ 255, 5, 7, 9 }, s.bytes);
        }
    };
    var s: S = .{};
    try s.run();
}

test "values stay intact across overflow checks" {
    const S = struct {
        noinline fn mix(a: u64, b: u64, c: u32, d: i32, e: u8) [8]u64 {
            const ab = a + b;
            const less = a < b;
            const cc = c * c;
            const both = ab * 3 - a;
            const dd = d - @as(i32, e);
            const picked = if (less) both - ab else both + ab;
            const ee = e * 2 + 1;
            return .{ ab, cc, both, @intCast(-dd), picked, ee, @intFromBool(less), (a + b) * (a + b) - (a * a + b * b) };
        }

        noinline fn sum(items: []const u32) u32 {
            var total: u32 = 0;
            var i: usize = items.len;
            while (i > 0) {
                i -= 1;
                total += items[i] * @as(u32, @intCast(i + 1));
            }
            return total;
        }

        noinline fn discard(a: u32, b: u32) bool {
            _ = a - b;
            return a > b;
        }
    };
    try expectEqual([8]u64{ 30, 49, 80, 109, 50, 19, 1, 400 }, S.mix(10, 20, 7, -100, 9));
    try expectEqual([8]u64{ 30, 49, 70, 109, 100, 19, 0, 400 }, S.mix(20, 10, 7, -100, 9));
    try expectEqual(1 * 5 + 2 * 6 + 3 * 7 + 4 * 8, S.sum(&.{ 5, 6, 7, 8 }));
    try expect(S.discard(2, 1));
    try expect(!S.discard(2, 2));
}
