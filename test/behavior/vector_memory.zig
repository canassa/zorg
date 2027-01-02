//! Vectors in memory whose elements don't fill whole bytes: as a variable, in a struct, an array, an optional and an
//! error union, as an argument and a result, and as a constant that the compiler writes.

const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;

/// Every element has other bits, and the highest and the lowest bit are both values in many of them.
fn value(comptime T: type, i: usize) T {
    const bits = @bitSizeOf(T);
    const n: u128 = @as(u128, i + 1) *% 0x9e3779b97f4a7c15f39cc0605cedc835;
    return @bitCast(@as(@Int(.unsigned, bits), @truncate(n >> (128 - bits))));
}

fn array(comptime T: type, comptime len: usize, start: usize) [len]T {
    var result: [len]T = undefined;
    for (&result, start..) |*elem, i| elem.* = value(T, i);
    return result;
}

fn bitsOf(comptime T: type, comptime len: usize, a: [len]T) @Int(.unsigned, @bitSizeOf(T) * len) {
    const Bits = @Int(.unsigned, @bitSizeOf(T) * len);
    var result: Bits = 0;
    for (0..len) |i| {
        const elem: @Int(.unsigned, @bitSizeOf(T)) = @bitCast(a[i]);
        result |= @shlExact(@as(Bits, elem), @intCast(i * @bitSizeOf(T)));
    }
    return result;
}

pub fn testMemory(comptime T: type, comptime len: usize) !void {
    const V = @Vector(len, T);
    const Bits = @Int(.unsigned, @bitSizeOf(T) * len);
    const Struct = struct { before: u8, v: V, after: u8 };
    const S = struct {
        noinline fn store(p: *V, a: *const [len]T) void {
            p.* = a.*;
        }
        noinline fn load(p: *const V) [len]T {
            return p.*;
        }
        noinline fn copy(to: *V, from: *const V) void {
            to.* = from.*;
        }
        noinline fn invert(p: *V) void {
            p.* = ~p.*;
        }
        noinline fn result(a: *const [len]T) V {
            return a.*;
        }
        noinline fn param(before: u32, v: V, after: u32, w: V) [2][len]T {
            std.mem.doNotOptimizeAway(before + after);
            return .{ v, w };
        }
        noinline fn setField(s: *Struct, v: V) void {
            s.v = v;
        }
        noinline fn getField(s: *const Struct) V {
            return s.v;
        }
        noinline fn setElement(p: *[3]V, i: usize, v: V) void {
            p[i] = v;
        }
        noinline fn getElement(p: *const [3]V, i: usize) V {
            return p[i];
        }
        noinline fn optional(p: *const V, some: bool) ?V {
            return if (some) p.* else null;
        }
        noinline fn errorUnion(p: *const V, fail: bool) error{Fail}!V {
            return if (fail) error.Fail else p.*;
        }
        noinline fn toBits(p: *const V) Bits {
            return @bitCast(p.*);
        }
        noinline fn fromBits(p: *V, bits: Bits) void {
            p.* = @bitCast(bits);
        }
        noinline fn element(p: *const V, i: usize) T {
            const a: [len]T = p.*;
            return a[i];
        }
    };
    const a = array(T, len, 0);
    const b = array(T, len, len);
    const eql = std.mem.eql;

    // The bytes around the vector have to stay as they are.
    const size = @sizeOf(V);
    var bytes: [3 * size]u8 align(@alignOf(V)) = @splat(0xa5);
    const p: *V = @ptrCast(@alignCast(bytes[size..][0..size]));
    S.store(p, &a);
    for (bytes[0..size]) |byte| try expect(byte == 0xa5);
    for (bytes[2 * size ..]) |byte| try expect(byte == 0xa5);
    try expect(eql(T, &S.load(p), &a));
    for (0..len) |i| try expect(S.element(p, i) == a[i]);

    var v: V = undefined;
    S.copy(&v, p);
    try expect(eql(T, &S.load(&v), &a));
    S.invert(&v);
    for (S.load(&v), a) |x, y| try expect(x == ~y);

    const returned: [len]T = S.result(&b);
    try expect(eql(T, &returned, &b));
    const params = S.param(1, p.*, 2, b);
    try expect(eql(T, &params[0], &a) and eql(T, &params[1], &b));

    var s: Struct = .{ .before = 0x5a, .v = a, .after = 0xc3 };
    const field_before: [len]T = S.getField(&s);
    S.setField(&s, b);
    const field_after: [len]T = S.getField(&s);
    try expect(s.before == 0x5a and s.after == 0xc3);
    try expect(eql(T, &field_before, &a) and eql(T, &field_after, &b));

    var vectors: [3]V = .{ a, a, a };
    S.setElement(&vectors, 1, b);
    for (0..3) |i| {
        const elem: [len]T = S.getElement(&vectors, i);
        try expect(eql(T, &elem, if (i == 1) &b else &a));
    }

    const payload: [len]T = S.optional(p, true).?;
    try expect(eql(T, &payload, &a) and S.optional(p, false) == null);
    const success: [len]T = try S.errorUnion(p, false);
    try expect(eql(T, &success, &a));
    try std.testing.expectError(error.Fail, S.errorUnion(p, true));

    // Element 0 has the lowest bits.
    try expect(S.toBits(p) == bitsOf(T, len, a));
    S.fromBits(&v, bitsOf(T, len, b));
    try expect(eql(T, &S.load(&v), &b));

    // Here the compiler decides how the elements are in memory.
    const constants = struct {
        const vector: V = array(T, len, 0);
        const fields: Struct = .{ .before = 1, .v = array(T, len, len), .after = 2 };
        const elements: [3]V = .{ array(T, len, 0), array(T, len, len), array(T, len, 0) };
        const bits: Bits = @bitCast(vector);
        const from_bits: V = @bitCast(bitsOf(T, len, array(T, len, len)));
    };
    try expect(eql(T, &S.load(&constants.vector), &a));
    const constant_field: [len]T = S.getField(&constants.fields);
    try expect(eql(T, &constant_field, &b));
    const constant_element: [len]T = S.getElement(&constants.elements, 1);
    try expect(eql(T, &constant_element, &b));
    try expect(constants.bits == S.toBits(p));
    try expect(eql(T, &S.load(&constants.from_bits), &b));
}

test "vectors in memory whose elements don't fill whole bytes" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    @setEvalBranchQuota(10_000);
    inline for (.{ u1, i2, u3, u5, i6, u7, u12, i20, u33, u65 }) |T| {
        inline for (.{ 1, 2, 3, 6, 8, 11, 17 }) |len| try testMemory(T, len);
    }
}
