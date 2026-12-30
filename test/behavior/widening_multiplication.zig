//! Products of integers that were extended first, and so may fit without a check. The compiler
//! calculates the expected results.

const std = @import("std");
const builtin = @import("builtin");
const expectEqual = std.testing.expectEqual;
const maxInt = std.math.maxInt;
const minInt = std.math.minInt;

/// Values around the limits and in the middle.
fn values(comptime T: type) []const T {
    comptime var list: []const T = &.{ 0, 1, maxInt(T), maxInt(T) / 2 + 1, maxInt(T) / 3, minInt(T), minInt(T) / 3 * 2 };
    if (@bitSizeOf(T) > 2) list = list ++ .{ 3, maxInt(T) - 1 };
    if (minInt(T) != 0) list = list ++ .{ -1, minInt(T) + 1 };
    return list;
}

fn wrap(comptime R: type, comptime x: comptime_int) R {
    const low = @mod(x, 1 << @bitSizeOf(R));
    return if (low > maxInt(R)) low - (1 << @bitSizeOf(R)) else low;
}

fn Forms(comptime R: type, comptime A: type, comptime B: type) type {
    return struct {
        noinline fn wrapping(a: A, b: B) R {
            return @as(R, a) *% @as(R, b);
        }
        noinline fn saturating(a: A, b: B) R {
            return @as(R, a) *| @as(R, b);
        }
        noinline fn withOverflow(a: A, b: B) struct { R, u1 } {
            return @mulWithOverflow(@as(R, a), @as(R, b));
        }
        noinline fn checked(a: A, b: B) R {
            return @as(R, a) * @as(R, b);
        }
        noinline fn unchecked(a: A, b: B) R {
            @setRuntimeSafety(false);
            return @as(R, a) * @as(R, b);
        }
        // The operands are still used behind it.
        noinline fn kept(a: A, b: B) struct { R, R, R } {
            const x: R = a;
            const y: R = b;
            return .{ x *% y, x, y };
        }
        noinline fn upper(a: A, b: B) R {
            return (@as(R, a) *% @as(R, b)) >> (@bitSizeOf(R) / 2);
        }
        noinline fn fromMemory(a: *const A, b: *const B) R {
            return @as(R, a.*) *% @as(R, b.*);
        }
        // Upper bits of the registers that do not belong to the operands.
        noinline fn truncated(a: u64, b: u64) R {
            const x: A = @bitCast(@as(@Int(.unsigned, @bitSizeOf(A)), @truncate(a)));
            const y: B = @bitCast(@as(@Int(.unsigned, @bitSizeOf(B)), @truncate(b)));
            return @as(R, x) *% @as(R, y);
        }
    };
}

fn dirty(x: anytype) u64 {
    const bits = @bitSizeOf(@TypeOf(x));
    const low: @Int(.unsigned, bits) = @bitCast(x);
    return if (bits == 64) low else low | @as(u64, 0xa5a5_a5a5_a5a5_a5a5) << bits;
}

fn testTypes(comptime R: type, comptime A: type, comptime B: type) !void {
    @setEvalBranchQuota(100_000);
    const F = Forms(R, A, B);
    inline for (comptime values(A)) |a| inline for (comptime values(B)) |b| {
        const product = @as(comptime_int, a) * @as(comptime_int, b);
        const wrapped = comptime wrap(R, product);
        const fits = product >= minInt(R) and product <= maxInt(R);
        try expectEqual(wrapped, F.wrapping(a, b));
        try expectEqual(@max(minInt(R), @min(maxInt(R), product)), F.saturating(a, b));
        try expectEqual(.{ wrapped, @intFromBool(!fits) }, F.withOverflow(a, b));
        if (fits) try expectEqual(wrapped, F.checked(a, b));
        if (fits) try expectEqual(wrapped, F.unchecked(a, b));
        try expectEqual(.{ wrapped, a, b }, F.kept(a, b));
        try expectEqual(wrapped >> (@bitSizeOf(R) / 2), F.upper(a, b));
        try expectEqual(wrapped, F.fromMemory(&a, &b));
        try expectEqual(wrapped, F.truncated(dirty(a), dirty(b)));
    };
}

fn skip() bool {
    return switch (builtin.zig_backend) {
        .stage2_x86_64, .stage2_aarch64, .stage2_llvm => false,
        else => true, // TODO
    };
}

test "products of 64 bit integers in 128 bits" {
    if (skip()) return error.SkipZigTest;
    try testTypes(u128, u64, u64);
    try testTypes(i128, i64, i64);
    // Too large for the result, or with operands that are extended in different ways.
    try testTypes(i128, u64, u64);
    try testTypes(i128, u64, i64);
    try testTypes(i128, i64, u64);
}

test "products of integers of other sizes in 65 to 128 bits" {
    if (skip()) return error.SkipZigTest;
    inline for (.{ .{ u128, u63, u64 }, .{ u128, u33, u7 }, .{ u127, u63, u64 }, .{ u126, u63, u64 }, .{ u96, u32, u64 }, .{ u65, u33, u32 }, .{ u65, u64, u64 }, .{ u100, u1, u64 } }) |t| try testTypes(t[0], t[1], t[2]);
    inline for (.{ .{ i128, i33, i64 }, .{ i128, u63, i64 }, .{ i128, u7, i63 }, .{ i127, i64, i63 }, .{ i96, i64, i32 }, .{ i65, i33, i32 }, .{ i100, u32, u64 }, .{ i127, u63, u64 }, .{ i66, i64, i64 } }) |t| try testTypes(t[0], t[1], t[2]);
}

test "products of extended integers in at most 64 bits" {
    if (skip()) return error.SkipZigTest;
    inline for (.{ .{ u16, u8, u8 }, .{ u32, u16, u16 }, .{ u64, u32, u32 }, .{ u64, u33, u31 }, .{ u64, u33, u32 }, .{ u15, u7, u8 }, .{ u14, u7, u8 }, .{ u9, u8, u1 } }) |t| try testTypes(t[0], t[1], t[2]);
    inline for (.{ .{ i16, i8, i8 }, .{ i32, i16, i16 }, .{ i64, i32, i32 }, .{ i64, u32, i32 }, .{ i64, u32, u32 }, .{ i64, u31, u32 }, .{ i15, i8, i8 }, .{ i64, i33, i32 } }) |t| try testTypes(t[0], t[1], t[2]);
}

fn factors(comptime R: type, comptime A: type, comptime list: []const comptime_int) !void {
    @setEvalBranchQuota(100_000);
    const S = struct {
        noinline fn wrapping(a: A, comptime factor: R) R {
            return @as(R, a) *% factor;
        }
        noinline fn left(a: A, comptime factor: R) R {
            return factor *% @as(R, a);
        }
        noinline fn checked(a: A, comptime factor: R) R {
            return @as(R, a) * factor;
        }
    };
    inline for (list) |factor| inline for (comptime values(A)) |a| {
        const product = @as(comptime_int, a) * factor;
        const wrapped = comptime wrap(R, product);
        try expectEqual(wrapped, S.wrapping(a, factor));
        try expectEqual(wrapped, S.left(a, factor));
        if (product >= minInt(R) and product <= maxInt(R)) try expectEqual(wrapped, S.checked(a, factor));
    };
}

test "products of an extended integer and a constant" {
    if (skip()) return error.SkipZigTest;
    const unsigned: []const comptime_int = &.{ 0, 1, 2, 3, 8, 10, 1 << 31, 1 << 32, 1 << 63, (1 << 63) - 1, maxInt(u64) };
    try factors(u128, u64, unsigned ++ .{ 1 << 64, maxInt(u64) + 2, 1 << 127, maxInt(u128) });
    try factors(u128, u32, unsigned);
    try factors(u64, u32, &.{ 0, 1, 2, 3, 8, 10, 1 << 31, 1 << 32, (1 << 32) + 1, maxInt(u32), maxInt(u64) });
    const signed: []const comptime_int = unsigned ++ .{ -1, -2, -10, minInt(i64), minInt(i64) + 1, minInt(i64) - 1 };
    try factors(i128, i64, signed ++ .{ 1 << 64, minInt(i128), maxInt(i128) });
    try factors(i128, u64, signed);
    try factors(i128, i7, signed);
    try factors(i64, i32, &.{ 0, 1, -1, 2, 10, minInt(i32), maxInt(i32), maxInt(i32) + 1, minInt(i64), maxInt(i64) });
}

test "square of an extended integer" {
    if (skip()) return error.SkipZigTest;
    const S = struct {
        noinline fn unsigned(a: u64) struct { u128, u128 } {
            const x: u128 = a;
            return .{ x * x, x };
        }
        noinline fn signed(a: i64) i128 {
            const x: i128 = a;
            return x * x;
        }
        noinline fn sum(a: u64, b: u64, c: u64, d: u64) u128 {
            return @as(u128, a) * b +% @as(u128, c) * d +% @as(u128, a) * d;
        }
    };
    try expectEqual(.{ maxInt(u64) * maxInt(u64), maxInt(u64) }, S.unsigned(maxInt(u64)));
    try expectEqual(1 << 126, S.signed(minInt(i64)));
    const max = maxInt(u64);
    try expectEqual(comptime wrap(u128, max * (max - 1) + (max - 2) * (max - 3) + max * (max - 3)), S.sum(max, max - 1, max - 2, max - 3));
}

/// The checks of a product that does not fit must stay, and those of a cast in front of it.
noinline fn halves(a: u64, b: u64) u64 {
    const x: u32 = @intCast(a);
    const y: u32 = @intCast(b);
    return @as(u64, x) * @as(u64, y);
}

test "product of integers that were cast to a smaller type" {
    if (skip()) return error.SkipZigTest;
    try expectEqual(maxInt(u32) * maxInt(u32), halves(maxInt(u32), maxInt(u32)));
}

test "multiplication by powers of two" {
    if (skip()) return error.SkipZigTest;
    const S = struct {
        noinline fn runtime(comptime T: type, x: T, factor: T) T {
            return x *% factor;
        }
        noinline fn wrapping(comptime T: type, comptime factor: T, x: T) T {
            return x *% factor;
        }
        noinline fn constantFirst(comptime T: type, comptime factor: T, x: T) T {
            return factor *% x;
        }
        noinline fn checked(comptime T: type, comptime factor: T, x: T) T {
            return x * factor;
        }
        noinline fn extended(comptime T: type, comptime factor: T, x: @Int(@typeInfo(T).int.signedness, @divCeil(@bitSizeOf(T), 2))) T {
            return @as(T, x) * factor;
        }
        noinline fn inMemory(comptime T: type, comptime factor: T, x: *T) void {
            x.* *%= factor;
        }
        fn check(comptime T: type, comptime factor: T) !void {
            for ([_]T{ 0, 1, 2, 3, std.math.maxInt(T), std.math.maxInt(T) / 3, std.math.minInt(T), std.math.minInt(T) + 1, std.math.minInt(T) / 3 }) |x| {
                const expected = runtime(T, x, factor);
                try expectEqual(expected, wrapping(T, factor, x));
                try expectEqual(expected, constantFirst(T, factor, x));
                var y = x;
                inMemory(T, factor, &y);
                try expectEqual(expected, y);
                if (factor != 0 and factor != std.math.minInt(T)) {
                    const fits = @divTrunc(x, factor);
                    try expectEqual(runtime(T, fits, factor), checked(T, factor, fits));
                }
            }
            const Half = @Int(@typeInfo(T).int.signedness, @divCeil(@bitSizeOf(T), 2));
            if (factor >= 0 and factor <= std.math.maxInt(Half) / 2) for ([_]Half{ 0, 1, std.math.maxInt(Half), std.math.minInt(Half) }) |x| {
                if (@bitSizeOf(T) % 2 == 0) try expectEqual(runtime(T, x, factor), extended(T, factor, x));
            };
        }
    };
    inline for (.{ u7, i7, u8, i8, u16, i16, u31, i32, u32, i33, u64, i64 }) |T| {
        inline for (0..@bitSizeOf(T)) |k| {
            const bits: @Int(.unsigned, @bitSizeOf(T)) = 1 << k;
            try S.check(T, @bitCast(bits));
        }
        try S.check(T, 0);
        try S.check(T, 3);
        if (std.math.minInt(T) != 0) try S.check(T, -4);
    }
}
