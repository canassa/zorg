//! Divisions by a constant, which can become multiplications and shifts, against divisions by the
//! same number at runtime.

const std = @import("std");
const builtin = @import("builtin");
const expectEqual = std.testing.expectEqual;
const maxInt = std.math.maxInt;
const minInt = std.math.minInt;

fn Constant(comptime T: type, comptime d: T) type {
    return struct {
        noinline fn trunc(x: T) T {
            return @divTrunc(x, d);
        }
        noinline fn floor(x: T) T {
            return @divFloor(x, d);
        }
        noinline fn ceil(x: T) T {
            return @divCeil(x, d);
        }
        noinline fn rem(x: T) T {
            return @rem(x, d);
        }
        noinline fn mod(x: T) T {
            return @mod(x, d);
        }
        noinline fn exact(x: T) T {
            return @divExact(x, d);
        }
        noinline fn both(x: T) struct { T, T, T } {
            return .{ @divTrunc(x, d), @rem(x, d), x };
        }
        /// Upper bits of the register that do not belong to `x`.
        noinline fn truncated(x: u64) T {
            const bits: @Int(.unsigned, @bitSizeOf(T)) = @truncate(x);
            return @divTrunc(@as(T, @bitCast(bits)), d);
        }
    };
}

fn Runtime(comptime T: type) type {
    return struct {
        noinline fn trunc(x: T, d: T) T {
            return @divTrunc(x, d);
        }
        noinline fn rem(x: T, d: T) T {
            return @rem(x, d);
        }
    };
}

fn check(comptime T: type, comptime d: T, x: T) !void {
    const C = Constant(T, d);
    if (d == -1 and x == minInt(T)) return;
    const quotient = Runtime(T).trunc(x, d);
    const remainder = Runtime(T).rem(x, d);
    try expectEqual(quotient, C.trunc(x));
    try expectEqual(remainder, C.rem(x));
    try expectEqual(.{ quotient, remainder, x }, C.both(x));
    const is_below = remainder != 0 and (remainder < 0) != (d < 0);
    const is_above = remainder != 0 and (remainder < 0) == (d < 0);
    try expectEqual(quotient - @intFromBool(is_below), C.floor(x));
    try expectEqual(quotient + @intFromBool(is_above), C.ceil(x));
    if (d > 0) try expectEqual(if (is_below) remainder + d else remainder, C.mod(x));
    // Goes to a multiple of `d` that is nearer to zero, so it fits.
    try expectEqual(quotient, C.exact(x - remainder));
    const bits = @bitSizeOf(T);
    const low: @Int(.unsigned, bits) = @bitCast(x);
    try expectEqual(quotient, C.truncated(if (bits == 64) low else low | @as(u64, 0xa5a5_a5a5_a5a5_a5a5) << bits));
}

fn testDivisor(comptime T: type, comptime d: T) !void {
    // Every value, or those around the limits and the multiples of `d`.
    if (@bitSizeOf(T) <= 8) {
        var x: T = minInt(T);
        while (true) : (x += 1) {
            try check(T, d, x);
            if (x == maxInt(T)) return;
        }
    }
    for ([_]T{ 0, 1, 2, maxInt(T) / 3, maxInt(T) / 2, maxInt(T) / 2 + 1, maxInt(T) - 1, maxInt(T), minInt(T), minInt(T) + 1, minInt(T) / 2, minInt(T) / 3 }) |x| try check(T, d, x);
    if (minInt(T) != 0) for ([_]T{ -1, -2, -3 }) |x| try check(T, d, x);
    var multiple: T = d;
    while (true) {
        for ([_]T{ multiple -% 1, multiple, multiple +% 1, 0 -% multiple }) |x| try check(T, d, x);
        const next, const overflow = @mulWithOverflow(multiple, 7);
        if (overflow != 0) break;
        multiple = next;
    }
    // The last multiple that fits, where a factor that is too small or too large gives the wrong result first.
    const last = maxInt(T) - if (d == -1) 0 else Runtime(T).rem(maxInt(T), d);
    for ([_]T{ last -% 1, last, last -% 1 +% d, last -% d +% 1, last -% d }) |x| try check(T, d, x);
    var prng: std.Random.DefaultPrng = .init(1);
    for (0..20) |_| {
        const bits: u16 = prng.random().uintLessThan(u16, @bitSizeOf(T));
        try check(T, d, prng.random().int(T) >> @intCast(bits));
    }
}

fn testType(comptime T: type) !void {
    @setEvalBranchQuota(100_000);
    const candidates: []const comptime_int = &.{ 1, 2, 3, 5, 6, 7, 10, 14, 25, 28, 64, 100, 127, 641, 1000, 1 << 15, 60000, 1 << 31, (1 << 31) + 1, 6700417 * 641, maxInt(u32), 1 << 32, 1_000_000_007_000, (1 << 62) + 1, maxInt(i64), 1 << 63, (1 << 63) + 1, 3 << 62, maxInt(u64) - 1, maxInt(u64) };
    comptime var previous = 0;
    inline for (candidates ++ .{ maxInt(T), maxInt(T) / 2 + 1 }) |d| {
        if (d <= maxInt(T) and d != previous) {
            try testDivisor(T, d);
            if (minInt(T) != 0) try testDivisor(T, -d);
        }
        previous = d;
    }
    if (minInt(T) != 0) {
        try testDivisor(T, minInt(T));
        try testDivisor(T, minInt(T) + 1);
    }
}

fn skip() bool {
    return switch (builtin.zig_backend) {
        .stage2_x86_64, .stage2_aarch64, .stage2_llvm => false,
        else => true, // TODO
    };
}

test "divide unsigned integers by constants" {
    if (skip()) return error.SkipZigTest;
    inline for (.{ u2, u7, u8, u13, u16, u31, u32 }) |T| try testType(T);
}

test "divide unsigned integers of more than 32 bits by constants" {
    if (skip()) return error.SkipZigTest;
    inline for (.{ u33, u63, u64, usize }) |T| try testType(T);
}

test "divide signed integers by constants" {
    if (skip()) return error.SkipZigTest;
    inline for (.{ i2, i7, i8, i13, i16, i31, i32 }) |T| try testType(T);
}

test "divide signed integers of more than 32 bits by constants" {
    if (skip()) return error.SkipZigTest;
    inline for (.{ i33, i63, i64 }) |T| try testType(T);
}

test "divide larger integers and vectors by constants" {
    if (skip()) return error.SkipZigTest;
    const S = struct {
        noinline fn wide(x: u128) struct { u128, u128 } {
            return .{ x / 10, x % 10 };
        }
        noinline fn wideSigned(x: i65) i65 {
            return @divFloor(x, 10);
        }
        noinline fn vector(x: @Vector(4, u32)) @Vector(4, u32) {
            return x / @as(@Vector(4, u32), .{ 1, 7, 10, 64 });
        }
        noinline fn vectorSigned(x: @Vector(2, i64)) @Vector(2, i64) {
            return @rem(x, @as(@Vector(2, i64), .{ 7, -10 }));
        }
    };
    try expectEqual(.{ maxInt(u128) / 10, 5 }, S.wide(maxInt(u128)));
    try expectEqual(@divFloor(minInt(i65), 10), S.wideSigned(minInt(i65)));
    try expectEqual(.{ 9, maxInt(u32) / 7, maxInt(u32) / 10, 1 }, S.vector(.{ 9, maxInt(u32), maxInt(u32), 127 }));
    try expectEqual(.{ @rem(minInt(i64), 7), @rem(minInt(i64), -10) }, S.vectorSigned(@splat(minInt(i64))));
}

fn divideChecked(comptime T: type, numerator: T, denominator: T) error{DivisionByZero}!T {
    @setRuntimeSafety(false);
    if (denominator == 0) return error.DivisionByZero;
    return @divTrunc(numerator, denominator) + @rem(numerator, denominator);
}

test "division by a constant zero that does not run" {
    if (skip()) return error.SkipZigTest;
    var x: i32 = 5;
    _ = &x;
    // Inlined, this has the division by zero behind the condition.
    try std.testing.expectError(error.DivisionByZero, @call(.always_inline, divideChecked, .{ i32, x, 0 }));
    try expectEqual(1 + 2, @call(.always_inline, divideChecked, .{ i32, x, 3 }));
}
