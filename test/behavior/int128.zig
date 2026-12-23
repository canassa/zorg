const std = @import("std");
const expect = std.testing.expect;
const maxInt = std.math.maxInt;
const minInt = std.math.minInt;
const builtin = @import("builtin");

test "uint128" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    var buff: u128 = maxInt(u128);
    try expect(buff == maxInt(u128));

    const magic_const = 0x12341234123412341234123412341234;
    buff = magic_const;

    try expect(buff == magic_const);
    try expect(magic_const == 0x12341234123412341234123412341234);

    buff = 0;
    try expect(buff == @as(u128, 0));
}

test "undefined 128 bit int" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    @setRuntimeSafety(true);

    // TODO implement @setRuntimeSafety
    if (builtin.mode != .debug and builtin.mode != .safe) {
        return error.SkipZigTest;
    }

    var undef: u128 = undefined;
    var undef_signed: i128 = undefined;
    _ = .{ &undef, &undef_signed };
    try expect(undef == 0xaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa and @as(u128, @bitCast(undef_signed)) == undef);
}

test "int128" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    var buff: i128 = -1;
    try expect(buff < 0 and (buff + 1) == 0);
    try expect(@as(i8, @intCast(buff)) == @as(i8, -1));

    buff = minInt(i128);
    try expect(buff < 0);

    buff = -0x12341234123412341234123412341234;
    try expect(-buff == 0x12341234123412341234123412341234);

    const a: i128 = -170141183460469231731687303715884105728;
    const b: i128 = -0x8000_0000_0000_0000_0000_0000_0000_0000;
    try expect(@divFloor(b, 1_000_000) == -170141183460469231731687303715885);
    try expect(@divCeil(b, 1_000_000) == -170141183460469231731687303715884);
    try expect(a == b);
}

test "truncate int128" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    {
        var buff: u128 = maxInt(u128);
        _ = &buff;
        try expect(@as(u64, @truncate(buff)) == maxInt(u64));
        try expect(@as(u90, @truncate(buff)) == maxInt(u90));
        try expect(@as(u128, @truncate(buff)) == maxInt(u128));
    }

    {
        var buff: i128 = maxInt(i128);
        _ = &buff;
        try expect(@as(i64, @truncate(buff)) == -1);
        try expect(@as(i90, @truncate(buff)) == -1);
        try expect(@as(i128, @truncate(buff)) == maxInt(i128));
    }
}

test "shift int128" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const types = .{ u128, i128 };
    inline for (types) |t| {
        try testShlTrunc(t, 0x8, 123);
        try comptime testShlTrunc(t, 0x8, 123);

        try testShlTrunc(t, 0x40000000_00000000, 64);
        try comptime testShlTrunc(t, 0x40000000_00000000, 64);

        try testShlTrunc(t, 0x01000000_00000000_00000000, 38);
        try comptime testShlTrunc(t, 0x01000000_00000000_00000000, 38);

        try testShlTrunc(t, 0x00000008_00000000_00000000_00000000, 27);
        try comptime testShlTrunc(t, 0x00000008_00000000_00000000_00000000, 27);
    }
}

fn testShlTrunc(comptime Type: type, x: Type, rhs: u7) !void {
    const shifted = x << rhs;
    try expect(shifted == @as(Type, 0x40000000_00000000_00000000_00000000));
}

/// Computes with arrays of bits, as a reference for the operations on two registers.
fn Reference(comptime T: type) type {
    return struct {
        const bits = @typeInfo(T).int.bits;
        const signed = @typeInfo(T).int.signedness == .signed;
        const U = @Int(.unsigned, bits);
        const Bits = [bits]u1;

        fn split(x: T) Bits {
            const words: [2]u64 = @bitCast(@as(if (signed) i128 else u128, x));
            var result: Bits = undefined;
            for (&result, 0..) |*bit, i| bit.* = @truncate(words[i / 64] >> @intCast(i % 64));
            return result;
        }
        fn expectSame(expected: Bits, x: T) !void {
            // Also the bits above those of the type.
            const words: [2]u64 = @bitCast(@as(if (signed) i128 else u128, x));
            for (0..128) |i| {
                const bit: u1 = @truncate(words[i / 64] >> @intCast(i % 64));
                try expect(bit == if (i < bits) expected[i] else if (signed) expected[bits - 1] else 0);
            }
        }
        /// Returns the sum and whether it does not fit.
        fn sum(a: Bits, b: Bits, negate: bool) struct { Bits, bool } {
            var result: Bits = undefined;
            var carry: u2 = @intFromBool(negate);
            var last: u2 = 0;
            for (&result, a, b) |*bit, x, y| {
                last = carry;
                const s = @as(u2, x) + (y ^ @intFromBool(negate)) + carry;
                bit.* = @truncate(s);
                carry = s >> 1;
            }
            return .{ result, if (signed) carry != last else (carry != 0) != negate };
        }
        fn less(a: Bits, b: Bits) bool {
            const difference, const overflow = sum(a, b, true);
            return if (signed) (difference[bits - 1] != 0) != overflow else overflow;
        }

        noinline fn check(a: T, b: T) !void {
            const x = split(a);
            const y = split(b);
            const added, const add_overflow = sum(x, y, false);
            const subtracted, const sub_overflow = sum(x, y, true);
            try expectSame(added, a +% b);
            try expectSame(subtracted, a -% b);
            const add_result = @addWithOverflow(a, b);
            try expectSame(added, add_result[0]);
            try expect(add_result[1] == @intFromBool(add_overflow));
            const sub_result = @subWithOverflow(a, b);
            try expectSame(subtracted, sub_result[0]);
            try expect(sub_result[1] == @intFromBool(sub_overflow));
            if (!add_overflow) try expectSame(added, a + b);
            if (!sub_overflow) try expectSame(subtracted, a - b);
            const limit_add: Bits = split(if (signed and x[bits - 1] != 0) minInt(T) else maxInt(T));
            const limit_sub: Bits = split(if (signed and x[bits - 1] == 0) maxInt(T) else minInt(T));
            try expectSame(if (add_overflow) limit_add else added, a +| b);
            try expectSame(if (sub_overflow) limit_sub else subtracted, a -| b);

            const equal = std.mem.eql(u1, &x, &y);
            try expect((a == b) == equal);
            try expect((a != b) == !equal);
            try expect((a < b) == less(x, y));
            try expect((a >= b) == !less(x, y));
            try expect((a > b) == less(y, x));
            try expect((a <= b) == !less(y, x));
            if (a < b) try expect(less(x, y)) else try expect(!less(x, y));

            var bit_and: Bits = undefined;
            var bit_or: Bits = undefined;
            var bit_xor: Bits = undefined;
            var bit_not: Bits = undefined;
            for (&bit_and, &bit_or, &bit_xor, &bit_not, x, y) |*n, *o, *e, *t, p, q| {
                n.* = p & q;
                o.* = p | q;
                e.* = p ^ q;
                t.* = ~p;
            }
            try expectSame(bit_and, a & b);
            try expectSame(bit_or, a | b);
            try expectSame(bit_xor, a ^ b);
            try expectSame(bit_not, ~a);
        }

        fn shifted(x: Bits, left: bool, amount: usize) Bits {
            var result: Bits = undefined;
            for (&result, 0..) |*bit, i| bit.* = if (left)
                (if (i >= amount) x[i - amount] else 0)
            else if (i + amount < bits) x[i + amount] else if (signed) x[bits - 1] else 0;
            return result;
        }
        noinline fn shiftLeft(a: T, amount: std.math.Log2Int(T)) T {
            return a << amount;
        }
        noinline fn shiftRight(a: T, amount: std.math.Log2Int(T)) T {
            return a >> amount;
        }
        noinline fn checkShifts(a: T) !void {
            const x = split(a);
            for (0..bits) |amount| {
                try expectSame(shifted(x, true, amount), shiftLeft(a, @intCast(amount)));
                try expectSame(shifted(x, false, amount), shiftRight(a, @intCast(amount)));
            }
            inline for (.{ 0, 1, 31, 32, 63, 64, 65, 100, 127 }) |amount| if (amount < bits) {
                try expectSame(shifted(x, true, amount), a << amount);
                try expectSame(shifted(x, false, amount), a >> amount);
            };
        }
    };
}

fn testTwoRegisterOperations(comptime T: type) !void {
    const bits = @typeInfo(T).int.bits;
    const edge: T = @bitCast(@as(@Int(.unsigned, bits), 1) << (bits - 1));
    var values = [_]T{
        0,                1,                           2,                    maxInt(T),
        maxInt(T) - 1,    minInt(T),                   minInt(T) + 1,        edge,
        1 << 63,          (1 << 63) - 1,               (1 << 64) - 1,        1 << 64 - 1,
        0x7fff_ffff,      0x8000_0000,                 0xffff_ffff,          0x1234_5678_9abc_def0,
        maxInt(T) ^ 0xff, maxInt(T) ^ ((1 << 64) - 1), @truncate(edge >> 1), @truncate(~@as(T, 0)),
    };
    const ptr: *volatile [values.len]T = &values;
    const loaded = ptr.*;
    for (loaded) |a| {
        try Reference(T).checkShifts(a);
        for (loaded) |b| try Reference(T).check(a, b);
    }
}

test "operations on integers in two registers" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest; // TODO

    try testTwoRegisterOperations(u128);
    try testTwoRegisterOperations(i128);
    try testTwoRegisterOperations(u127);
    try testTwoRegisterOperations(i127);
    try testTwoRegisterOperations(u113);
    try testTwoRegisterOperations(i96);
    try testTwoRegisterOperations(u66);
    try testTwoRegisterOperations(i66);
}

test "integers in two registers across calls and loops" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        noinline fn multiply(a: u128, b: u128) u128 {
            var result: u128 = 0;
            var x = a;
            var y = b;
            while (y != 0) : (y >>= 1) {
                if (y & 1 != 0) result +%= x;
                x <<= 1;
            }
            return result;
        }
        /// More values than registers.
        noinline fn many(p: *const [8]u128, n: u7) u128 {
            const a = p[0] +% p[1];
            const b = p[1] ^ p[2];
            const c = p[2] -% p[3];
            const d = p[3] | p[4];
            const e = p[4] << n;
            const f = p[5] >> n;
            const g = p[6] & p[7];
            const h = multiply(p[7], n);
            const less = a < b;
            const same = c == d;
            return (a ^ b) +% (c ^ d) +% (e ^ f) +% (g ^ h) +% @intFromBool(less) +% @intFromBool(same);
        }
    };
    var a: u128 = 0x0123_4567_89ab_cdef_0f1e_2d3c_4b5a_6978;
    var b: u128 = 0xfedc_ba98_7654_3210_8796_a5b4_c3d2_e1f0;
    _ = .{ &a, &b };
    try expect(S.multiply(a, b) == a *% b);
    const p = [_]u128{ a, b, a *% 3, b *% 5, a *% 7, b *% 9, a *% 11, b *% 13 };
    inline for (.{ 0, 5, 64, 77, 127 }) |amount| {
        var n: u7 = amount;
        _ = &n;
        const expected = comptime expected: {
            const x: u128 = 0x0123_4567_89ab_cdef_0f1e_2d3c_4b5a_6978;
            const y: u128 = 0xfedc_ba98_7654_3210_8796_a5b4_c3d2_e1f0;
            const q = [_]u128{ x, y, x *% 3, y *% 5, x *% 7, y *% 9, x *% 11, y *% 13 };
            break :expected ((q[0] +% q[1]) ^ (q[1] ^ q[2])) +% ((q[2] -% q[3]) ^ (q[3] | q[4])) +%
                ((q[4] << amount) ^ (q[5] >> amount)) +% ((q[6] & q[7]) ^ (q[7] *% amount)) +%
                @intFromBool(q[0] +% q[1] < q[1] ^ q[2]) +% @intFromBool(q[2] -% q[3] == q[3] | q[4]);
        };
        try expect(S.many(&p, n) == expected);
    }
}

test "extend integers to two registers" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    inline for (.{ i8, u8, i15, u15, i16, u16, i32, u32, i33, u33, i64, u64 }) |Src| {
        const S = struct {
            noinline fn extend(comptime Dst: type, x: Src) Dst {
                return x;
            }
        };
        for ([_]Src{ minInt(Src), minInt(Src) + 1, 0, 1, maxInt(Src) - 1, maxInt(Src) }) |x| {
            const limbs: [2]u64 = @bitCast(S.extend(i128, x));
            try expect(limbs[0] == @as(u64, @bitCast(@as(i64, @truncate(@as(i65, x))))));
            try expect(limbs[1] == @as(u64, if (x < 0) maxInt(u64) else 0));
            try expect(S.extend(i70, x) == S.extend(i128, x));
        }
    }
}

test "compare integers in two registers with constants" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const constants = [_]i128{ 0, 1, -1, 1 << 64, -(1 << 64), (1 << 64) + 1, maxInt(u64), 5 << 100, minInt(i128), maxInt(i128) };
    inline for (constants, 0..) |constant, constant_index| {
        const S = struct {
            noinline fn equal(x: i128) bool {
                return x == constant;
            }
            noinline fn different(x: i128) bool {
                return constant != x;
            }
            noinline fn less(x: i128) bool {
                return x < constant;
            }
            noinline fn greater(x: i128) bool {
                return x > constant;
            }
        };
        for (constants, 0..) |x, index| {
            const limbs: [2]u64 = @bitCast(x);
            const constant_limbs: [2]u64 = @bitCast(@as(i128, constant));
            const high: i64 = @bitCast(limbs[1]);
            const constant_high: i64 = @bitCast(constant_limbs[1]);
            const less = if (high == constant_high) limbs[0] < constant_limbs[0] else high < constant_high;
            try expect(S.equal(x) == (index == constant_index));
            try expect(S.different(x) == (index != constant_index));
            try expect(S.less(x) == less);
            try expect(S.greater(x) == (!less and index != constant_index));
        }
    }
}
