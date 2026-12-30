//! `@select` with a condition known only at run time. A backend can do it with a mask of whole elements in a vector
//! register, made from a comparison or from the bits of a `@Vector(len, bool)`.

const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;

fn Bits(comptime T: type) type {
    return @Int(.unsigned, @bitSizeOf(T));
}

fn toBits(x: anytype) Bits(@TypeOf(x)) {
    return switch (@typeInfo(@TypeOf(x))) {
        .pointer, .optional => @intFromPtr(x),
        .bool => @intFromBool(x),
        else => @bitCast(x),
    };
}

/// Every element has other bits, and floats can be NaN: they have to stay as they are.
fn value(comptime T: type, i: usize) T {
    const n: u256 = @as(u256, i + 1) *% 0x9e3779b97f4a7c15f39cc0605cedc8349e3779b97f4a7c15f39cc0605cedc835;
    return switch (@typeInfo(T)) {
        // An arbitrary integer bit would make a value of no meaning.
        .float => if (T == f80) @floatFromInt(@as(u64, @truncate(n >> 64))) else @bitCast(@as(Bits(T), @truncate(n >> 64))),
        .int => @bitCast(@as(Bits(T), @truncate(n >> 64))),
        .bool => (n >> 128) & 1 != 0,
        .pointer => @ptrFromInt(8 * (i + 1)),
        .optional => if (i % 3 == 0) null else @ptrFromInt(8 * (i + 1)),
        else => comptime unreachable,
    };
}

fn array(comptime T: type, comptime len: usize, start: usize) [len]T {
    var result: [len]T = undefined;
    for (&result, start..) |*elem, i| elem.* = value(T, i);
    return result;
}

fn condition(comptime len: usize, pattern: usize) [len]bool {
    var result: [len]bool = undefined;
    for (&result, 0..) |*elem, i| elem.* = switch (pattern) {
        0 => false,
        1 => true,
        2 => i % 2 == 0,
        3 => i == len - 1,
        4 => i != 0,
        else => value(bool, i + pattern),
    };
    return result;
}

fn expectSelected(comptime T: type, comptime len: usize, cond: [len]bool, lhs: [len]T, rhs: [len]T, result: [len]T) !void {
    for (cond, lhs, rhs, result) |c, l, r, x| try expect(toBits(x) == toBits(if (c) l else r));
}

fn testSelect(comptime T: type, comptime len: usize) !void {
    const S = struct {
        noinline fn values(cond: @Vector(len, bool), lhs: @Vector(len, T), rhs: @Vector(len, T)) @Vector(len, T) {
            return @select(T, cond, lhs, rhs);
        }
        noinline fn memory(cond: *const [len]bool, lhs: *const @Vector(len, T), rhs: *const [len]T, result: *@Vector(len, T)) void {
            result.* = @select(T, cond.*, lhs.*, rhs.*);
        }
        /// The operands are in use after it, and one is used twice.
        noinline fn twice(cond: @Vector(len, bool), lhs: @Vector(len, T), rhs: @Vector(len, T)) [4]@Vector(len, T) {
            const once = @select(T, cond, lhs, rhs);
            return .{ once, @select(T, cond, rhs, lhs), @select(T, cond, once, once), lhs };
        }
    };
    const lhs = array(T, len, 0);
    const rhs = array(T, len, len);
    for (0..8) |pattern| {
        const cond = condition(len, pattern);
        try expectSelected(T, len, cond, lhs, rhs, S.values(cond, lhs, rhs));
        var result: @Vector(len, T) = rhs;
        S.memory(&cond, &@as(@Vector(len, T), lhs), &rhs, &result);
        try expectSelected(T, len, cond, lhs, rhs, result);
        const twice = S.twice(cond, lhs, rhs);
        try expectSelected(T, len, cond, lhs, rhs, twice[0]);
        try expectSelected(T, len, cond, rhs, lhs, twice[1]);
        try expectSelected(T, len, cond, lhs, rhs, twice[2]);
        try expectSelected(T, len, @splat(true), lhs, rhs, twice[3]);
    }
}

/// LLVM gives elements the bit of another one, or stops the compiler, on x86_64 without AVX-512.
fn isWrongWithLlvm(comptime len: usize) bool {
    return builtin.zig_backend == .stage2_llvm and builtin.cpu.arch.isX86() and !builtin.cpu.has(.x86, .avx512f) and
        len > 8 and len != 16 and len != 32 and len != 64;
}

fn testLengths(comptime T: type) !void {
    inline for (.{ 1, 2, 3, 4, 5, 7, 8, 9, 15, 16, 17, 31, 32, 33 }) |len| {
        if (comptime isWrongWithLlvm(len)) continue; // TODO
        try testSelect(T, len);
    }
}

test "@select of integers with a runtime condition" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest; // TODO: "unsupported dynamic vector element"
    inline for (.{ u8, i8, u16, i16, u32, i32, u64, i64, u128 }) |T| try testLengths(T);
}

test "@select of integers with padding bits" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest; // TODO: "unsupported dynamic vector element"
    inline for (.{ u7, i24, u65, u200 }) |T| try testLengths(T);
}

test "@select of floats with a runtime condition" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest; // TODO: "unsupported dynamic vector element"
    inline for (.{ f16, f32, f64, f128 }) |T| try testLengths(T);
}

test "@select of f80 with a runtime condition" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest; // TODO: "unsupported dynamic vector element"
    if (builtin.zig_backend == .stage2_llvm and builtin.cpu.arch != .x86_64) return error.SkipZigTest; // TODO: "Invalid operands for select instruction!"
    try testLengths(f80);
}

test "@select of pointers and bools with a runtime condition" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest; // TODO: "unsupported dynamic vector element"
    inline for (.{ *const u64, ?*u64, bool }) |T| try testLengths(T);
}

fn testLong(comptime T: type, comptime len: usize) !void {
    const Bytes = @Vector(len, u8);
    const S = struct {
        noinline fn values(cond: *const [len]u8, lhs: *const [len]T, rhs: *const [len]T) [len]T {
            return @select(T, @as(Bytes, cond.*) != @as(Bytes, @splat(0)), lhs.*, rhs.*);
        }
        noinline fn bools(cond: *const [len]u8, lhs: *const [len]u8, rhs: *const [len]u8) [len]u8 {
            const zeros: Bytes = @splat(0);
            const selected = @select(bool, @as(Bytes, cond.*) != zeros, @as(Bytes, lhs.*) != zeros, @as(Bytes, rhs.*) != zeros);
            return @select(u8, selected, @as(Bytes, @splat(1)), zeros);
        }
    };
    const lhs = array(T, len, 0);
    const rhs = array(T, len, len);
    for (0..8) |pattern| {
        const cond = condition(len, pattern);
        var bytes: [len]u8 = undefined;
        for (&bytes, cond) |*byte, c| byte.* = @intFromBool(c);
        try expectSelected(T, len, cond, lhs, rhs, S.values(&bytes, &lhs, &rhs));

        var lhs_bits: [len]u8 = undefined;
        var rhs_bits: [len]u8 = undefined;
        for (&lhs_bits, &rhs_bits, 0..) |*l, *r, i| {
            l.* = @intFromBool(value(bool, i));
            r.* = @intFromBool(value(bool, i + len));
        }
        try expectSelected(u8, len, cond, lhs_bits, rhs_bits, S.bools(&bytes, &lhs_bits, &rhs_bits));
    }
}

test "@select with a condition of more than one register" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest; // TODO: "unsupported dynamic vector element"
    inline for (.{ u8, u16, f32, u64 }) |T| {
        inline for (.{ 63, 64, 65, 100, 128, 130 }) |len| {
            if (comptime isWrongWithLlvm(len)) continue; // TODO
            try testLong(T, len);
        }
    }
}

test "@select with a constant condition" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest; // TODO: "unsupported dynamic vector element"
    const S = struct {
        noinline fn constant(comptime T: type, comptime cond: anytype, lhs: @Vector(cond.len, T), rhs: @Vector(cond.len, T)) @Vector(cond.len, T) {
            return @select(T, cond, lhs, rhs);
        }
    };
    @setEvalBranchQuota(10_000);
    inline for (.{ u8, i16, f16, u32, f32, u64, f64, u128, f80, *const u64 }) |T| {
        if (T == f80 and builtin.zig_backend == .stage2_llvm and builtin.cpu.arch != .x86_64) continue; // TODO: as above
        inline for (.{ 1, 2, 3, 4, 8, 16, 33 }) |len| {
            const lhs = array(T, len, 0);
            const rhs = array(T, len, len);
            inline for (.{ 0, 1, 2, 3, 6 }) |pattern| {
                const cond = comptime condition(len, pattern);
                try expectSelected(T, len, cond, lhs, rhs, S.constant(T, cond, lhs, rhs));
            }
        }
    }
}

fn testCompare(comptime C: type, comptime T: type, comptime len: usize) !void {
    const S = struct {
        noinline fn compare(comptime op: std.math.CompareOperator, a: @Vector(len, C), b: @Vector(len, C), lhs: @Vector(len, T), rhs: @Vector(len, T)) @Vector(len, T) {
            return @select(T, compareVectors(op, a, b), lhs, rhs);
        }
        /// Other operations are between the comparison and its use.
        noinline fn between(a: @Vector(len, C), b: @Vector(len, C), lhs: *const @Vector(len, T), rhs: *const @Vector(len, T)) @Vector(len, T) {
            const cond = a < b;
            const l = lhs.*;
            const r = rhs.* ^ l;
            return @select(T, cond, l, r ^ l);
        }
        /// The result of the comparison is used by more than the first `@select`.
        noinline fn again(a: @Vector(len, C), b: @Vector(len, C), lhs: @Vector(len, T), rhs: @Vector(len, T), cond: *[len]bool) [2]@Vector(len, T) {
            const c = a <= b;
            const first = @select(T, c, lhs, rhs);
            cond.* = c;
            return .{ first, @select(T, c, rhs, lhs) };
        }
        /// A call that changes all vector registers is between the comparison and its use.
        noinline fn call(a: @Vector(len, C), b: @Vector(len, C), lhs: *const @Vector(len, T), rhs: *const @Vector(len, T)) @Vector(len, T) {
            const cond = a > b;
            const l = clobber(lhs);
            return @select(T, cond, l, clobber(rhs));
        }
        noinline fn clobber(v: *const @Vector(len, T)) @Vector(len, T) {
            var sum: @Vector(len, T) = @splat(0);
            for (0..3) |_| sum = v.* ^ sum;
            return sum;
        }
    };
    const a = array(C, len, 3);
    var b = array(C, len, 50);
    for (&b, a, 0..) |*y, x, i| {
        if (i % 3 == 0) y.* = x;
        if (@typeInfo(C) == .float and i % 4 == 1) y.* = std.math.nan(C);
    }
    const lhs: @Vector(len, T) = array(T, len, 0);
    const rhs: @Vector(len, T) = array(T, len, len);
    var cond: [len]bool = undefined;
    inline for (@typeInfo(std.math.CompareOperator).@"enum".field_names) |name| {
        const op = @field(std.math.CompareOperator, name);
        for (&cond, a, b) |*c, x, y| c.* = std.math.compare(x, op, y);
        try expectSelected(T, len, cond, lhs, rhs, S.compare(op, a, b, lhs, rhs));
        if (op == .lt) try expectSelected(T, len, cond, lhs, rhs, S.between(a, b, &lhs, &rhs));
        if (op == .gt) try expectSelected(T, len, cond, lhs, rhs, S.call(a, b, &lhs, &rhs));
        if (op == .lte) {
            var seen: [len]bool = undefined;
            const again = S.again(a, b, lhs, rhs, &seen);
            try expectSelected(T, len, cond, lhs, rhs, again[0]);
            try expectSelected(T, len, cond, rhs, lhs, again[1]);
            try expect(std.mem.eql(bool, &cond, &seen));
        }
    }
}

fn compareVectors(comptime op: std.math.CompareOperator, a: anytype, b: @TypeOf(a)) @Vector(@typeInfo(@TypeOf(a)).vector.len, bool) {
    return switch (op) {
        .lt => a < b,
        .lte => a <= b,
        .eq => a == b,
        .gte => a >= b,
        .gt => a > b,
        .neq => a != b,
    };
}

test "@select by a comparison" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest; // TODO: "unsupported dynamic vector element"
    inline for (.{ u8, i8, u16, i16, u32, i32, f32, u64, i64, f64 }) |C| {
        // Elements of the same size, and of others.
        inline for (.{ Bits(C), u8, u32, u64 }) |T| {
            inline for (.{ 2, 4, 8, 16, 32 }) |len| try testCompare(C, T, len);
        }
    }
}

test "@select by a comparison with many values in registers" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest; // TODO: "unsupported dynamic vector element"
    const V = @Vector(4, f32);
    const S = struct {
        noinline fn many(x: *const [14]V) V {
            const v = x.*;
            const cond = v[0] < v[1];
            const chosen = @select(f32, cond, v[2], v[3]);
            var sum = chosen;
            inline for (0..14) |i| sum += v[i] * v[13 - i];
            const other = @select(f32, sum < chosen, sum, v[5]);
            inline for (0..14) |i| sum += @select(f32, v[i] < other, v[i], other);
            return sum;
        }
        noinline fn scalar(x: *const [14]V, lane: usize) f32 {
            var v: [14]f32 = undefined;
            for (&v, x) |*to, from| to.* = @as([4]f32, from)[lane];
            const chosen = if (v[0] < v[1]) v[2] else v[3];
            var sum = chosen;
            for (0..14) |i| sum += v[i] * v[13 - i];
            const other = if (sum < chosen) sum else v[5];
            for (0..14) |i| sum += if (v[i] < other) v[i] else other;
            return sum;
        }
    };
    var x: [14]V = undefined;
    for (&x, 0..) |*v, i| {
        var elems: [4]f32 = undefined;
        for (&elems, 0..) |*elem, lane| elem.* = @floatFromInt((i * 7 + lane * 5) % 11);
        v.* = elems;
    }
    const result: [4]f32 = S.many(&x);
    for (result, 0..) |r, lane| try expect(r == S.scalar(&x, lane));
}
