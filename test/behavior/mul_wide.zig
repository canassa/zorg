//! Multiplication of integers of 65 to 128 bits, with and without a check for overflow.
//! The compiler calculates the expected results with big integers.

const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const maxInt = std.math.maxInt;
const minInt = std.math.minInt;

fn Case(comptime T: type) type {
    return struct { a: T, b: T, wrapped: T, overflow: u1, saturated: T };
}

fn cases(comptime T: type) []const Case(T) {
    @setEvalBranchQuota(100_000);
    const max = maxInt(T);
    const signed = minInt(T) != 0;
    comptime var operands: []const comptime_int = &.{
        0,
        1,
        2,
        3,
        max,
        max - 1,
        max / 2 + 1,
        max / 3 + 1,
        max / 7 + 1,
        maxInt(u32) + 2,
        maxInt(u64) >> 1,
        maxInt(u64),
        @min(max, maxInt(u64) + 1),
        // The high limb is 1, or both are in the middle.
        @min(max, maxInt(u64) + 1 + 0xfedcba9876543210),
        max / 0xfedcba987654321,
    };
    if (signed) operands = operands ++ .{ minInt(T), minInt(T) + 1, minInt(T) / 2, minInt(T) / 3 - 1, -1, -2, -3, -maxInt(u64), @max(minInt(T), -maxInt(u64) - 2) };
    comptime var list: []const Case(T) = &.{};
    for (operands) |a| for (operands) |b| {
        const product = a * b;
        const modulus = 1 << @bitSizeOf(T);
        const low = @mod(product, modulus);
        list = list ++ .{Case(T){
            .a = a,
            .b = b,
            .wrapped = if (low > max) low - modulus else low,
            .overflow = @intFromBool(product > max or product < minInt(T)),
            .saturated = @max(minInt(T), @min(max, product)),
        }};
    };
    return list;
}

noinline fn withOverflow(comptime T: type, a: T, b: T) struct { T, u1 } {
    return @mulWithOverflow(a, b);
}
noinline fn wrapping(comptime T: type, a: T, b: T) T {
    return a *% b;
}
noinline fn saturating(comptime T: type, a: T, b: T) T {
    return a *| b;
}
noinline fn checked(comptime T: type, a: T, b: T) T {
    return a * b;
}

fn testType(comptime T: type) !void {
    for (comptime cases(T)) |case| {
        const result, const overflow = withOverflow(T, case.a, case.b);
        try expectEqual(case.wrapped, result);
        try expectEqual(case.overflow, overflow);
        try expectEqual(case.wrapped, wrapping(T, case.a, case.b));
        try expectEqual(case.saturated, saturating(T, case.a, case.b));
        if (case.overflow == 0) try expectEqual(case.wrapped, checked(T, case.a, case.b));
    }
}

fn skip() bool {
    return switch (builtin.zig_backend) {
        .stage2_x86_64, .stage2_llvm => builtin.cpu.arch.isWasm(),
        else => true,
    };
}

test "multiply unsigned integers of 65 to 128 bits" {
    if (skip()) return error.SkipZigTest;
    inline for (.{ u65, u66, u72, u96, u100, u126, u127, u128 }) |T| try testType(T);
}

test "multiply signed integers of 65 to 128 bits" {
    if (skip()) return error.SkipZigTest;
    inline for (.{ i65, i66, i72, i96, i100, i126, i127, i128 }) |T| try testType(T);
}

test "u128 multiplication with a carry only from the last limb" {
    if (skip()) return error.SkipZigTest;
    const a = 113427455640312821154458202477256070486;
    try expectEqual(.{ a * 3 - (1 << 128), 1 }, withOverflow(u128, a, 3));
    try expect(saturating(u128, a, 3) == maxInt(u128));
}
