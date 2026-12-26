//! Operations on vectors for which a backend can use a few instructions instead of one element at a
//! time: shifts, comparisons, `@select` with a constant condition, reading an element at a constant
//! index, and vectors made from elements.

const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;

fn value(comptime T: type, i: usize) T {
    const n: u128 = @as(u128, i + 1) *% 0x9e3779b97f4a7c15f39cc0605cedc835;
    return switch (@typeInfo(T)) {
        .int => |int| @bitCast(@as(@Int(.unsigned, int.bits), @truncate(n >> (128 - int.bits)))),
        // Not NaN: the top bits of the exponent are never all set.
        .float => |float| @bitCast(@as(@Int(.unsigned, float.bits), @truncate(n >> (128 - float.bits))) & ~(@as(@Int(.unsigned, float.bits), 1) << (float.bits - 3))),
        else => comptime unreachable,
    };
}

fn vector(comptime T: type, comptime len: usize, start: usize) @Vector(len, T) {
    var array: [len]T = undefined;
    for (&array, start..) |*elem, i| elem.* = value(T, i);
    return array;
}

fn testShifts(comptime T: type, comptime len: usize) !void {
    const Amount = std.math.Log2Int(T);
    const S = struct {
        noinline fn shr(comptime n: Amount, v: @Vector(len, T)) @Vector(len, T) {
            return v >> @as(@Vector(len, Amount), @splat(n));
        }
        noinline fn shl(comptime n: Amount, v: @Vector(len, T)) @Vector(len, T) {
            return v << @as(@Vector(len, Amount), @splat(n));
        }
        /// The operand is in use after the shift, and is itself the result of an operation.
        noinline fn twice(comptime n: Amount, v: @Vector(len, T)) @Vector(len, T) {
            const amount: @Vector(len, Amount) = @splat(n);
            const x = v ^ @as(@Vector(len, T), @splat(1));
            return ((x >> amount) ^ (x << amount)) ^ x;
        }
        noinline fn exact(comptime n: Amount, v: @Vector(len, T)) @Vector(len, T) {
            const amount: @Vector(len, Amount) = @splat(n);
            return @shlExact(@shrExact(v, amount), amount);
        }
    };
    const v = vector(T, len, 0);
    inline for (.{ 0, 1, @bitSizeOf(T) / 2, @bitSizeOf(T) - 1 }) |n| {
        const right: [len]T = S.shr(n, v);
        const left: [len]T = S.shl(n, v);
        const both: [len]T = S.twice(n, v);
        const cleared: [len]T = S.exact(n, S.shl(n, S.shr(n, v)));
        for (0..len) |i| {
            const x = value(T, i);
            try expect(right[i] == x >> n);
            try expect(left[i] == x << n);
            try expect(both[i] == ((x ^ 1) >> n) ^ ((x ^ 1) << n) ^ (x ^ 1));
            try expect(cleared[i] == (x >> n) << n);
        }
    }
}

test "shift all elements by a constant" {
    inline for (.{ u8, i8, u16, i16, u32, i32, u64, i64, u24, i5 }) |T| {
        // LLVM gives wrong results, and reports overflows that there are not.
        if (builtin.zig_backend == .stage2_llvm and T == u24) continue; // TODO
        inline for (.{ 1, 2, 3, 4, 5, 8, 16, 32 }) |len| {
            // LLVM shifts the bits above a narrow integer into the only element.
            if (builtin.zig_backend == .stage2_llvm and len == 1 and
                (T == i5 or builtin.cpu.arch.isWasm() and (T == i8 or T == i16))) continue; // TODO
            try testShifts(T, len);
        }
    }
}

test "shift elements by different constants" {
    const S = struct {
        noinline fn shr(v: @Vector(4, u32)) @Vector(4, u32) {
            return v >> .{ 1, 2, 3, 31 };
        }
        noinline fn shrRuntime(v: @Vector(4, u32), n: u5) @Vector(4, u32) {
            return v >> @splat(n);
        }
    };
    const v = vector(u32, 4, 0);
    const a: [4]u32 = S.shr(v);
    const b: [4]u32 = S.shrRuntime(v, 7);
    for (a, b, [4]u5{ 1, 2, 3, 31 }, 0..) |x, y, n, i| {
        try expect(x == value(u32, i) >> n);
        try expect(y == value(u32, i) >> 7);
    }
}

fn testVariableShifts(comptime T: type, comptime len: usize) !void {
    const Amount = std.math.Log2Int(T);
    const S = struct {
        noinline fn shr(v: @Vector(len, T), n: @Vector(len, Amount)) @Vector(len, T) {
            return v >> n;
        }
        noinline fn shl(v: @Vector(len, T), n: *const @Vector(len, Amount)) @Vector(len, T) {
            return v << n.*;
        }
        noinline fn splat(v: @Vector(len, T), n: Amount) @Vector(len, T) {
            const amount: @Vector(len, Amount) = @splat(n);
            return (v << amount) ^ (v >> amount);
        }
    };
    const v = vector(T, len, 0);
    for (0..@bitSizeOf(T)) |start| {
        var amounts: [len]Amount = undefined;
        for (&amounts, 0..) |*amount, i| amount.* = @intCast((start + 7 * i) % @bitSizeOf(T));
        const amounts_vector: @Vector(len, Amount) = amounts;
        const right: [len]T = S.shr(v, amounts_vector);
        const left: [len]T = S.shl(v, &amounts_vector);
        const both: [len]T = S.splat(v, @intCast(start));
        for (0..len) |i| {
            const x = value(T, i);
            try expect(right[i] == x >> amounts[i]);
            try expect(left[i] == x << amounts[i]);
            try expect(both[i] == (x << @intCast(start)) ^ (x >> @intCast(start)));
        }
    }
}

test "shift each element by its own amount" {
    if (builtin.zig_backend == .stage2_llvm and builtin.cpu.arch == .aarch64) return error.SkipZigTest; // TODO: LLVM gives wrong results in Debug
    inline for (.{ u8, i8, u16, i16, u32, i32, u64, i64 }) |T| {
        inline for (.{ 1, 2, 3, 4, 8, 16 }) |len| try testVariableShifts(T, len);
    }
}

fn testCompare(comptime T: type, comptime len: usize) !void {
    const Vector = @Vector(len, T);
    const S = struct {
        noinline fn compare(comptime op: std.math.CompareOperator, a: Vector, b: Vector) @Vector(len, bool) {
            return switch (op) {
                .lt => a < b,
                .lte => a <= b,
                .eq => a == b,
                .gte => a >= b,
                .gt => a > b,
                .neq => a != b,
            };
        }
        /// The results of two comparisons at once, and the operands in use after them.
        noinline fn all(comptime op: std.math.CompareOperator, a: *const Vector, b: *const Vector) [4]bool {
            const x = a.*;
            const y = b.*;
            const first = compareInline(op, x, y);
            const second = compareInline(op, y, x);
            return .{ @reduce(.And, first), @reduce(.Or, first), @reduce(.And, second), @reduce(.Or, compareInline(op, x, x)) };
        }
        inline fn compareInline(comptime op: std.math.CompareOperator, a: Vector, b: Vector) @Vector(len, bool) {
            return switch (op) {
                .lt => a < b,
                .lte => a <= b,
                .eq => a == b,
                .gte => a >= b,
                .gt => a > b,
                .neq => a != b,
            };
        }
    };
    const specials: []const T = switch (@typeInfo(T)) {
        .int => &.{ 0, 1, 2, std.math.maxInt(T), std.math.maxInt(T) - 1, std.math.minInt(T), std.math.minInt(T) + 1, std.math.maxInt(T) / 2, std.math.maxInt(T) / 2 + 1 },
        .float => &.{ 0.0, -0.0, 1, -1, std.math.inf(T), -std.math.inf(T), std.math.nan(T), std.math.floatMin(T), -std.math.floatTrueMin(T) },
        else => comptime unreachable,
    };
    for (0..specials.len) |start| {
        for ([_]usize{ 1, 2, 4 }) |step| {
            var a: [len]T = undefined;
            var b: [len]T = undefined;
            for (&a, &b, 0..) |*x, *y, i| {
                x.* = specials[(start + i) % specials.len];
                y.* = specials[(start * 2 + i * step) % specials.len];
            }
            const v: Vector = a;
            const w: Vector = b;
            inline for (.{ .lt, .lte, .eq, .gte, .gt, .neq }) |op| {
                const got: [len]bool = S.compare(op, v, w);
                var want: [4]bool = .{ true, false, true, false };
                for (a, b, got) |x, y, z| {
                    const forward = std.math.compare(x, op, y);
                    try expect(z == forward);
                    want[0] = want[0] and forward;
                    want[1] = want[1] or forward;
                    want[2] = want[2] and std.math.compare(y, op, x);
                    want[3] = want[3] or std.math.compare(x, op, x);
                }
                try expect(std.mem.eql(bool, &S.all(op, &v, &w), &want));
            }
        }
    }
}

test "compare all elements" {
    if (builtin.zig_backend == .stage2_llvm and builtin.cpu.arch == .aarch64) return error.SkipZigTest; // TODO: LLVM gives wrong results in Debug
    inline for (.{ u8, i8, u16, i16, u32, i32, u64, i64, u7, i24, f32, f64 }) |T| {
        inline for (.{ 1, 2, 3, 4, 8, 16, 32 }) |len| try testCompare(T, len);
    }
}

test "operations whose result is not used, with undefined operands" {
    const S = struct {
        noinline fn check(v: @Vector(4, u64), w: @Vector(4, f64)) u64 {
            const other: @Vector(4, f64) = undefined;
            const some: @Vector(4, u64) = .{ v[0], undefined, v[2], undefined };
            _ = w < other;
            _ = @select(f64, @Vector(4, bool){ true, false, true, false }, w, other);
            return some[0] ^ some[2];
        }
    };
    try expect(S.check(.{ 1, 2, 4, 8 }, @splat(1)) == 5);
}

fn testSelect(comptime T: type, comptime len: usize, comptime bits: u32) !void {
    const mask: @Vector(len, bool) = comptime mask: {
        var array: [len]bool = undefined;
        for (&array, 0..) |*b, i| b.* = bits >> i & 1 != 0;
        break :mask array;
    };
    const S = struct {
        noinline fn select(a: @Vector(len, T), b: @Vector(len, T)) @Vector(len, T) {
            return @select(T, mask, a, b);
        }
        noinline fn fromMemory(a: *const @Vector(len, T), b: *const @Vector(len, T), again: *@Vector(len, T)) @Vector(len, T) {
            const x = a.*;
            const y = b.*;
            again.* = @select(T, mask, y, x);
            return @select(T, mask, x, y);
        }
    };
    const a = vector(T, len, 0);
    const b = vector(T, len, len);
    var again: @Vector(len, T) = undefined;
    const x: [len]T = S.select(a, b);
    const y: [len]T = S.fromMemory(&a, &b, &again);
    const z: [len]T = again;
    const same: [len]T = S.select(a, a);
    for (0..len) |i| {
        const first = bits >> @intCast(i) & 1 != 0;
        try expect(x[i] == value(T, if (first) i else len + i));
        try expect(y[i] == x[i]);
        try expect(z[i] == value(T, if (first) len + i else i));
        try expect(same[i] == value(T, i));
    }
}

test "select with a constant condition" {
    inline for (.{ u8, u16, u32, i64, f32, f64 }) |T| {
        inline for (.{ 1, 2, 3, 4, 8 }) |len| {
            inline for (.{ 0, 0b10110010, 0b01001101, 0xff }) |bits| try testSelect(T, len, bits);
        }
    }
}

fn testElements(comptime T: type, comptime len: usize) !void {
    const S = struct {
        noinline fn check(v: @Vector(len, T), w: @Vector(len, T)) !void {
            const x = if (@typeInfo(T) == .float) v * @as(@Vector(len, T), @splat(1)) else v ^ w;
            inline for (0..len) |i| {
                const want = if (@typeInfo(T) == .float) value(T, i) else value(T, i) ^ value(T, len + i);
                try expect(x[i] == want);
            }
            // Again, with the vector in use after it.
            const y = if (@typeInfo(T) == .float) x * w else x ^ w;
            inline for (0..len) |i| try expect(y[i] == if (@typeInfo(T) == .float) value(T, i) * value(T, len + i) else value(T, i));
        }
        noinline fn first(v: @Vector(len, T)) T {
            return v[0];
        }
        noinline fn last(v: @Vector(len, T)) T {
            return v[len - 1];
        }
    };
    const v = vector(T, len, 0);
    try S.check(v, vector(T, len, len));
    try expect(S.first(v) == value(T, 0));
    try expect(S.last(v) == value(T, len - 1));
}

test "elements at constant indices" {
    inline for (.{ u8, i8, u16, i16, u32, i32, u64, i64, u7, i24, f32, f64 }) |T| {
        inline for (.{ 1, 2, 3, 4, 8, 16, 32 }) |len| try testElements(T, len);
    }
}

fn testInit(comptime T: type) !void {
    const S = struct {
        noinline fn two(a: T, b: T) @Vector(2, T) {
            return .{ a, b };
        }
        noinline fn three(a: T, b: T, c: T) @Vector(3, T) {
            return .{ a, b, c };
        }
        noinline fn four(a: T, b: T, c: T, d: T) @Vector(4, T) {
            return .{ a, b, c, d };
        }
        noinline fn repeated(a: T, b: T) @Vector(4, T) {
            return .{ b, a, b, a };
        }
        noinline fn withConstants(p: *const [2]T) @Vector(4, T) {
            return .{ p[1], 0, p[0], 0 };
        }
        noinline fn inUse(a: T, b: T, c: T, d: T) [8]T {
            const v: @Vector(4, T) = .{ d, a, c, b };
            const w: @Vector(4, T) = .{ a, b, c, d };
            const x: [4]T = v;
            const y: [4]T = w;
            return x ++ y;
        }
    };
    const a, const b, const c, const d = .{ value(T, 0), value(T, 1), value(T, 2), value(T, 3) };
    try expect(std.mem.eql(T, &@as([2]T, S.two(a, b)), &.{ a, b }));
    try expect(std.mem.eql(T, &@as([3]T, S.three(a, b, c)), &.{ a, b, c }));
    try expect(std.mem.eql(T, &@as([4]T, S.four(a, b, c, d)), &.{ a, b, c, d }));
    try expect(std.mem.eql(T, &@as([4]T, S.repeated(a, b)), &.{ b, a, b, a }));
    try expect(std.mem.eql(T, &@as([4]T, S.withConstants(&.{ a, b })), &.{ b, 0, a, 0 }));
    try expect(std.mem.eql(T, &S.inUse(a, b, c, d), &.{ d, a, c, b, a, b, c, d }));
}

test "vectors made from elements" {
    inline for (.{ u8, u16, u32, u64, f16, f32, f64 }) |T| try testInit(T);
}
