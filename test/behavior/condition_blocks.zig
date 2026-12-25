//! Conditions that are a block with a `br` for each way to know them, such as `and`, `or`, labeled
//! blocks and inlined functions: which side runs, what else runs, and the values that are live
//! when the ways meet.

const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

var calls: u32 = 0;

/// Notes that operand number `n` was evaluated.
noinline fn note(n: u5, value: bool) bool {
    calls = calls * 32 + n;
    return value;
}

const Shapes = struct {
    fn andOr(a: bool, b: bool, c: bool) u32 {
        if (note(1, a) and note(2, b) or note(3, c)) return 1;
        return 2;
    }
    fn orAnd(a: bool, b: bool, c: bool) u32 {
        if ((note(1, a) or note(2, b)) and note(3, c)) return 1 else return 2;
    }
    fn rightNested(a: bool, b: bool, c: bool) u32 {
        return if (note(1, a) and (note(2, b) or note(3, c))) 1 else 2;
    }
    fn negated(a: bool, b: bool, c: bool) u32 {
        if (!(note(1, a) and !(note(2, b) or !note(3, c)))) return 1;
        return 2;
    }
    fn whileLoop(a: bool, b: bool, c: bool) u32 {
        var i: u32 = 0;
        while (i < 3 and (note(1, a) or note(2, b))) : (i += 1) if (i == 1 and note(3, c)) break;
        return i;
    }
    fn labeled(a: bool, b: bool, c: bool) u32 {
        if (blk: {
            if (note(1, a)) break :blk false;
            if (note(2, b)) break :blk true;
            break :blk note(3, c);
        }) return 1;
        return 2;
    }
    fn usedTwice(a: bool, b: bool, c: bool) u32 {
        const both = note(1, a) and note(2, b);
        const n: u32 = if (both) 1 else 2;
        return n * 2 + @intFromBool(both) + @intFromBool(note(3, c));
    }
    fn constantSide(a: bool, b: bool, c: bool) u32 {
        if (note(1, a) and false) return 3;
        if (note(2, b) or true) return if (note(3, c)) 1 else 2;
        return 4;
    }
};

const expected = struct {
    fn andOr(a: bool, b: bool, c: bool) [2]u32 {
        if (a) return if (b) .{ 1, 1 * 32 + 2 } else .{ if (c) 1 else 2, (1 * 32 + 2) * 32 + 3 };
        return .{ if (c) 1 else 2, 1 * 32 + 3 };
    }
    fn orAnd(a: bool, b: bool, c: bool) [2]u32 {
        if (a) return .{ if (c) 1 else 2, 1 * 32 + 3 };
        return if (b) .{ if (c) 1 else 2, (1 * 32 + 2) * 32 + 3 } else .{ 2, 1 * 32 + 2 };
    }
    fn rightNested(a: bool, b: bool, c: bool) [2]u32 {
        if (!a) return .{ 2, 1 };
        return if (b) .{ 1, 1 * 32 + 2 } else .{ if (c) 1 else 2, (1 * 32 + 2) * 32 + 3 };
    }
    fn negated(a: bool, b: bool, c: bool) [2]u32 {
        if (!a) return .{ 1, 1 };
        return if (b) .{ 1, 1 * 32 + 2 } else .{ if (c) 2 else 1, (1 * 32 + 2) * 32 + 3 };
    }
    fn whileLoop(a: bool, b: bool, c: bool) [2]u32 {
        var i: u32 = 0;
        var n: u32 = 0;
        while (i < 3) : (i += 1) {
            n = n *% 32 + 1;
            if (!a) {
                n = n *% 32 + 2;
                if (!b) break;
            }
            if (i == 1) {
                n = n *% 32 + 3;
                if (c) break;
            }
        }
        return .{ i, n };
    }
    fn labeled(a: bool, b: bool, c: bool) [2]u32 {
        if (a) return .{ 2, 1 };
        return if (b) .{ 1, 1 * 32 + 2 } else .{ if (c) 1 else 2, (1 * 32 + 2) * 32 + 3 };
    }
    fn usedTwice(a: bool, b: bool, c: bool) [2]u32 {
        const both = a and b;
        const n: u32 = (if (both) 3 else 4) + @as(u32, @intFromBool(c));
        return .{ n, if (a) (1 * 32 + 2) * 32 + 3 else 1 * 32 + 3 };
    }
    fn constantSide(_: bool, _: bool, c: bool) [2]u32 {
        return .{ if (c) 1 else 2, (1 * 32 + 2) * 32 + 3 };
    }
};

test "the side that runs and the operands that are evaluated" {
    inline for (@typeInfo(Shapes).@"struct".decl_names) |name| for (0..8) |bits| {
        const a, const b, const c = .{ bits & 1 != 0, bits & 2 != 0, bits & 4 != 0 };
        calls = 0;
        const result = @field(Shapes, name)(a, b, c);
        const want = @field(expected, name)(a, b, c);
        try expectEqual(want[0], result);
        // The loop can evaluate more operands than fit, `*` in `note` would overflow then.
        try expectEqual(want[1], calls);
    };
}

/// More values than registers are live at the condition, and each way to it uses others of them.
noinline fn pressure(comptime T: type, x: [18]T, k: u32) T {
    const a, const b, const c, const d, const e, const f, const g, const h, const i = x[0..9].*;
    const j, const l, const m, const n, const o, const p, const q, const r, const s = x[9..18].*;
    var t = a + b;
    if ((k & 1 != 0 and other(T, c + d) > e) or (k & 2 != 0 and f + g < other(T, h)) or i + j == l + m) {
        t += c + d + e;
    } else {
        t += f + g + h;
    }
    if (blk: {
        if (k & 4 != 0) break :blk other(T, n) == n;
        if (k & 8 != 0) break :blk o + p > q;
        break :blk false;
    }) t += r else t += s;
    return t + a + b + c + d + e + f + g + h + i + j + l + m + n + o + p + q + r + s;
}

noinline fn other(comptime T: type, x: T) T {
    return x;
}

test "values that are live where the ways to a condition meet" {
    inline for (.{ u32, u64, f32, f64, u128 }) |T| {
        var x: [18]T = undefined;
        for (&x, 1..) |*v, i| v.* = if (@typeInfo(T) == .float) @floatFromInt(i * i) else @intCast(i * i);
        for (0..16) |k| {
            const cond1 = (k & 1 != 0 and x[2] + x[3] > x[4]) or (k & 2 != 0 and x[5] + x[6] < x[7]) or
                x[8] + x[9] == x[10] + x[11];
            const cond2 = if (k & 4 != 0) true else if (k & 8 != 0) x[13] + x[14] > x[15] else false;
            var sum: T = 0;
            for (x) |v| sum += v;
            var t: T = x[0] + x[1];
            for (if (cond1) x[2..5] else x[5..8]) |v| t += v;
            t += if (cond2) x[16] else x[17];
            try expectEqual(sum + t, pressure(T, x, @intCast(k)));
        }
    }
}

/// The first way to the condition calls nothing, so the values are still in registers when it gets
/// there. The other ways call a function, which moves them, before they jump to either side.
noinline fn afterCall(comptime T: type, a: T, b: T, k: u32) [3]T {
    const x = a + b;
    const y = a * b;
    if (k == 0 or other(T, b) == a) return .{ x, y, 1 };
    if (k != 1 and (other(T, a) < b or other(T, b) == 9)) return .{ y, x, 2 };
    if (blk: {
        if (k == 1) break :blk false;
        if (k == 2) break :blk other(T, x) == 14;
        break :blk other(u32, k) == 3;
    }) return .{ x, x, y };
    return .{ y, y, x };
}

test "values in registers that only some of the ways move" {
    inline for (.{ u8, i32, u64, f32, f64 }) |T| {
        const eql = struct {
            fn eql(want: [3]T, got: [3]T) !void {
                for (want, got) |w, g| try expectEqual(w, g);
            }
        }.eql;
        try eql(.{ 7, 10, 1 }, afterCall(T, 5, 2, 0));
        try eql(.{ 6, 9, 1 }, afterCall(T, 3, 3, 4));
        try eql(.{ 10, 7, 2 }, afterCall(T, 2, 5, 2));
        try eql(.{ 90, 19, 2 }, afterCall(T, 10, 9, 2));
        try eql(.{ 10, 10, 7 }, afterCall(T, 5, 2, 1));
        try eql(.{ 10, 10, 7 }, afterCall(T, 5, 2, 2));
        try eql(.{ 14, 14, 40 }, afterCall(T, 10, 4, 2));
        try eql(.{ 7, 7, 10 }, afterCall(T, 5, 2, 3));
        try eql(.{ 10, 10, 7 }, afterCall(T, 5, 2, 4));
    }
}

inline fn isNan(x: anytype) bool {
    return x != x;
}

noinline fn floats(comptime T: type, a: T, b: T) u32 {
    if (isNan(a)) return 1;
    if (isNan(b) or a == b) return 2;
    if (!(a < b) and !isNan(a - b)) return 3;
    return 4;
}

test "comparisons of floats behind an inlined function" {
    inline for (.{ f16, f32, f64, f80, f128 }) |T| {
        const nan = std.math.nan(T);
        const inf = std.math.inf(T);
        try expectEqual(1, floats(T, nan, 1));
        try expectEqual(1, floats(T, nan, nan));
        try expectEqual(2, floats(T, 1, nan));
        try expectEqual(2, floats(T, 0.0, -0.0));
        try expectEqual(2, floats(T, inf, inf));
        try expectEqual(3, floats(T, inf, -inf));
        try expectEqual(3, floats(T, 2, 1));
        try expectEqual(4, floats(T, 1, 2));
    }
}

noinline fn optionals(a: ?u32, b: ?*const u32, c: anyerror!u32) u32 {
    if (a != null and b != null and a.? == b.?.*) return 1;
    if (a) |x| if (x > 5 or (if (c) |y| y == x else |_| false)) return 2;
    if ((if (c) |_| true else |_| false) and (a orelse 9) == 9) return 3;
    return 4;
}

test "conditions of optionals and errors" {
    const three: u32 = 3;
    try expectEqual(1, optionals(3, &three, 1));
    try expectEqual(2, optionals(6, &three, error.X));
    try expectEqual(2, optionals(4, null, 4));
    try expectEqual(3, optionals(null, &three, 4));
    try expectEqual(4, optionals(null, null, error.X));
    try expectEqual(4, optionals(4, &three, error.X));
}

noinline fn cold(x: []const u32, k: usize) u32 {
    var sum: u32 = 0;
    for (x, 0..) |v, i| {
        if (v == 7 or (i == k and v & 1 != 0)) {
            @branchHint(.cold);
            sum += other(u32, 1000);
        } else if (i > k and v > 3) sum += v;
        if (v > 100 and k > 100) unreachable;
    }
    return sum;
}

test "a side that is not expected" {
    try expectEqual(1000 + 4 + 5 + 1000 + 8, cold(&.{ 1, 3, 4, 5, 7, 2, 8 }, 1));
    try expectEqual(1000, cold(&.{ 1, 3, 4, 5, 7, 2, 8 }, 9));
}

test "a condition that is always known" {
    var x: u32 = 1;
    _ = &x;
    if (blk: {
        if (x == 2) break :blk true;
        break :blk true;
    }) x += 1 else x += 10;
    if (blk: {
        if (x == 2) break :blk false;
        break :blk false;
    }) x += 100;
    try expect(x == 2);
}

/// Conditions of six operands, for which the branch is not right behind the block of the first ones.
const Chains = struct {
    const Step = struct { op: enum { @"and", @"or" }, negate: bool = false };

    /// What `chain` does: evaluates operand after operand and inverts what is known so far where a
    /// step says so.
    fn expect6(steps: [5]Step, negate: bool, x: [6]bool) [2]u32 {
        var value = x[0];
        var n: u32 = 1;
        for (steps, x[1..], 2..) |step, operand, i| {
            if (step.negate) value = !value;
            if (value != (step.op == .@"and")) continue;
            n = n * 32 + @as(u32, @intCast(i));
            value = operand;
        }
        return .{ if (value != negate) 1 else 2, n };
    }

    const all = struct {
        const steps: [5]Step = @splat(.{ .op = .@"and" });
        const negate = false;
        fn chain(x: [6]bool) u32 {
            if (note(1, x[0]) and note(2, x[1]) and note(3, x[2]) and note(4, x[3]) and note(5, x[4]) and note(6, x[5])) return 1;
            return 2;
        }
    };
    const any = struct {
        const steps: [5]Step = @splat(.{ .op = .@"or" });
        const negate = false;
        fn chain(x: [6]bool) u32 {
            if (note(1, x[0]) or note(2, x[1]) or note(3, x[2]) or note(4, x[3]) or note(5, x[4]) or note(6, x[5])) return 1;
            return 2;
        }
    };
    const none = struct {
        const steps = any.steps;
        const negate = true;
        fn chain(x: [6]bool) u32 {
            if (!(note(1, x[0]) or note(2, x[1]) or note(3, x[2]) or note(4, x[3]) or note(5, x[4]) or note(6, x[5]))) return 1;
            return 2;
        }
    };
    const mixed = struct {
        const steps: [5]Step = .{ .{ .op = .@"and" }, .{ .op = .@"or" }, .{ .op = .@"and" }, .{ .op = .@"or" }, .{ .op = .@"and" } };
        const negate = true;
        fn chain(x: [6]bool) u32 {
            if (!((((note(1, x[0]) and note(2, x[1])) or note(3, x[2])) and note(4, x[3]) or note(5, x[4])) and note(6, x[5]))) return 1;
            return 2;
        }
    };
    const inverted = struct {
        const steps: [5]Step = .{
            .{ .op = .@"and", .negate = true },
            .{ .op = .@"or", .negate = true },
            .{ .op = .@"and" },
            .{ .op = .@"and", .negate = true },
            .{ .op = .@"or", .negate = true },
        };
        const negate = false;
        fn chain(x: [6]bool) u32 {
            if (!(!((!(!note(1, x[0]) and note(2, x[1])) or note(3, x[2])) and note(4, x[3])) and note(5, x[4])) or note(6, x[5])) return 1;
            return 2;
        }
    };
    const labeled = struct {
        const steps: [5]Step = .{ .{ .op = .@"or" }, .{ .op = .@"and", .negate = true }, .{ .op = .@"and" }, .{ .op = .@"and" }, .{ .op = .@"and" } };
        const negate = true;
        fn chain(x: [6]bool) u32 {
            const inner = !blk: {
                if (note(1, x[0])) break :blk true;
                break :blk note(2, x[1]);
            } and note(3, x[2]);
            return if (!(inner and note(4, x[3]) and note(5, x[4]) and note(6, x[5]))) 1 else 2;
        }
    };
};

test "conditions of many operands" {
    inline for (@typeInfo(Chains).@"struct".decl_names) |name| {
        if (comptime std.mem.eql(u8, name, "Step") or std.mem.eql(u8, name, "expect6")) continue;
        const case = @field(Chains, name);
        for (0..64) |bits| {
            var x: [6]bool = undefined;
            for (&x, 0..) |*v, i| v.* = bits >> @intCast(i) & 1 != 0;
            calls = 0;
            const result = case.chain(x);
            const want = Chains.expect6(case.steps, case.negate, x);
            try expectEqual(want[0], result);
            try expectEqual(want[1], calls);
        }
    }
}

const Corners = struct { min: [3]i16, max: [3]i16 };

inline fn inBox(b: *const Corners, p: *const [3]i32) bool {
    return b.min[0] <= p[0] and p[0] <= b.max[0] and
        b.min[1] <= p[1] and p[1] <= b.max[1] and
        b.min[2] <= p[2] and p[2] <= b.max[2];
}

noinline fn countInside(boxes: []const Corners, p: *const [3]i32, skip: bool) u32 {
    var n: u32 = 0;
    for (boxes, 0..) |*b, i| {
        if (skip and i == 1) continue;
        if (!inBox(b, p)) continue;
        n += 1;
    }
    return n;
}

test "an inlined function with a long condition decides on a branch" {
    const boxes: [3]Corners = .{
        .{ .min = .{ -5, -5, -5 }, .max = .{ 5, 5, 5 } },
        .{ .min = .{ -9, -9, -9 }, .max = .{ 9, 9, 9 } },
        .{ .min = .{ 1, 2, 3 }, .max = .{ 1, 2, 3 } },
    };
    try expectEqual(3, countInside(&boxes, &.{ 1, 2, 3 }, false));
    try expectEqual(2, countInside(&boxes, &.{ 1, 2, 3 }, true));
    for (0..3) |axis| for ([_]i32{ -6, 6 }) |v| {
        var p: [3]i32 = .{ 1, 2, 3 };
        p[axis] = v;
        try expectEqual(1, countInside(&boxes, &p, false));
        p[axis] = v * 40000;
        try expectEqual(0, countInside(&boxes, &p, false));
    };
}

/// The first condition leaves more values than fit in the registers, and the ones behind it need
/// registers for calls, divisions and shifts. Half of the values is only used on one side and the
/// other half on the other side, so each of them dies in one of the two.
noinline fn oneSided(comptime T: type, x: *const [16]T, k: u32, d: u32, shift: u5) T {
    const a = x[0] + x[1];
    const b = x[2] + x[3];
    const c = x[4] + x[5];
    const e = x[6] + x[7];
    const f = x[8] + x[9];
    const g = x[10] + x[11];
    const h = x[12] + x[13];
    const i = x[14] + x[15];
    const j = x[0] + x[15];
    const l = x[1] + x[14];
    const m = x[2] + x[13];
    const n = x[3] + x[12];
    if (!(k & 1 != 0 and k / d != 7 and other(T, a) != b and k % d < 5 and
        @as(u32, 1) << shift != k and other(T, l) != other(T, m)))
    {
        return a + c + f + h + j + m;
    }
    return b + e + g + i + l + n;
}

test "values that are only used on one side of a long condition" {
    inline for (.{ u32, u64, f32, f64, u128 }) |T| {
        var x: [16]T = undefined;
        for (&x, 1..) |*v, i| v.* = if (@typeInfo(T) == .float) @floatFromInt(i * i) else @intCast(i * i);
        const yes = x[0] + x[1] + x[4] + x[5] + x[8] + x[9] + x[12] + x[13] + x[0] + x[15] + x[2] + x[13];
        const no = x[2] + x[3] + x[6] + x[7] + x[10] + x[11] + x[14] + x[15] + x[1] + x[14] + x[3] + x[12];
        try expectEqual(no, oneSided(T, &x, 11, 7, 1));
        try expectEqual(yes, oneSided(T, &x, 10, 7, 1));
        try expectEqual(yes, oneSided(T, &x, 21, 3, 1));
        try expectEqual(yes, oneSided(T, &x, 13, 7, 1));
        try expectEqual(yes, oneSided(T, &x, 1, 7, 0));
        x[13] = x[1] + x[14] - x[2];
        try expectEqual(x[0] + x[1] + x[4] + x[5] + x[8] + x[9] + x[12] + x[13] + x[0] + x[15] + x[2] + x[13], oneSided(T, &x, 11, 7, 1));
    }
}

/// Each comparison and its opposite, alone and with another condition in front of it and behind it.
noinline fn negatedComparisons(comptime T: type, a: T, b: T, yes: bool) u32 {
    var bits: u32 = 0;
    inline for (.{ a < b, a <= b, a > b, a >= b, a == b, a != b }, 0..) |_, i| {
        const Compare = struct {
            inline fn compare(x: T, y: T) bool {
                return switch (i) {
                    0 => x < y,
                    1 => x <= y,
                    2 => x > y,
                    3 => x >= y,
                    4 => x == y,
                    5 => x != y,
                    else => comptime unreachable,
                };
            }
        };
        bits <<= 5;
        if (!Compare.compare(a, b)) bits |= 1;
        if (!(yes and Compare.compare(a, b))) bits |= 2;
        if (!(!yes or !Compare.compare(a, b))) bits |= 4;
        if (!(Compare.compare(a, b) and yes and yes)) bits |= 8;
        if (!(!Compare.compare(a, b) and yes) and yes) bits |= 16;
    }
    return bits;
}

test "opposites of comparisons of floats" {
    inline for (.{ f16, f32, f64, f80, f128 }) |T| {
        const nan = std.math.nan(T);
        const inf = std.math.inf(T);
        for ([_]struct { T, T, [6]bool }{
            .{ 1, 2, .{ true, true, false, false, false, true } },
            .{ 2, 1, .{ false, false, true, true, false, true } },
            .{ 1, 1, .{ false, true, false, true, true, false } },
            .{ 0.0, -0.0, .{ false, true, false, true, true, false } },
            .{ -inf, inf, .{ true, true, false, false, false, true } },
            .{ nan, 1, .{ false, false, false, false, false, true } },
            .{ 1, nan, .{ false, false, false, false, false, true } },
            .{ nan, nan, .{ false, false, false, false, false, true } },
        }) |case| {
            var want: u32 = 0;
            // `other` is false: only the first, second and fourth `if` run.
            var want_no: u32 = 0;
            for (case[2]) |holds| {
                want = want << 5 | @as(u32, if (holds) 4 + 16 else 1 + 2 + 8);
                want_no = want_no << 5 | @as(u32, if (holds) 2 + 8 else 1 + 2 + 8);
            }
            try expectEqual(want, negatedComparisons(T, case[0], case[1], true));
            try expectEqual(want_no, negatedComparisons(T, case[0], case[1], false));
        }
    }
}

/// The first `break` leaves while all values are in registers. The condition behind it is a block of
/// its own, whose calls move them, so its jumps can not go straight to where the outer ones go.
noinline fn movedInside(comptime T: type, a: T, b: T, k: u32) [3]T {
    const x = a + b;
    const y = a * b;
    if (blk: {
        if (k == 1) break :blk false;
        break :blk other(T, x) == 7 and other(T, y) == 10;
    }) return .{ x, y, 1 };
    if (!blk: {
        if (k == 2) break :blk true;
        break :blk !(other(T, a) == b or other(T, y) == x);
    }) return .{ y, x, 2 };
    return .{ y, y, x };
}

test "a condition inside of a condition moves the values" {
    inline for (.{ u8, i32, u64, f32, f64 }) |T| {
        for ([_]struct { T, T, u32, [3]T }{
            .{ 5, 2, 0, .{ 7, 10, 1 } },
            .{ 5, 2, 1, .{ 10, 10, 7 } },
            .{ 5, 2, 2, .{ 7, 10, 1 } },
            .{ 3, 4, 0, .{ 12, 12, 7 } },
            .{ 3, 3, 0, .{ 9, 6, 2 } },
            .{ 3, 3, 2, .{ 9, 9, 6 } },
            .{ 2, 2, 1, .{ 4, 4, 2 } },
            .{ 9, 9, 1, .{ 81, 18, 2 } },
        }) |case| {
            const got = movedInside(T, case[0], case[1], case[2]);
            for (case[3], got) |w, g| try expectEqual(w, g);
        }
    }
}

/// The result of the condition is still needed after the branch, as it is and inverted.
noinline fn usedLater(a: bool, b: bool, c: bool) u32 {
    const x = note(1, a) and note(2, b);
    if (x) _ = note(3, x);
    const y = note(4, b) or note(5, c);
    if (!y) _ = note(6, y);
    return @as(u32, @intFromBool(x)) * 2 + @intFromBool(y);
}

/// Something else happens between the condition and the branch.
noinline fn branchLater(a: bool, b: bool, p: *u32) u32 {
    const x = note(1, a) and note(2, b);
    p.* +%= 1;
    if (x) return note2(p.*);
    const y = !(note(1, a) or note(2, b));
    const z = p.* +% 5;
    if (y) return note2(z);
    p.* = z;
    return 0;
}

noinline fn note2(x: u32) u32 {
    return x + 100;
}

test "a condition that a branch does not use up" {
    for (0..8) |bits| {
        const a, const b, const c = .{ bits & 1 != 0, bits & 2 != 0, bits & 4 != 0 };
        calls = 0;
        const x = a and b;
        const y = b or c;
        try expectEqual(@as(u32, @intFromBool(x)) * 2 + @intFromBool(y), usedLater(a, b, c));
        var want: u32 = 1;
        if (a) want = want * 32 + 2;
        if (x) want = want * 32 + 3;
        want = want * 32 + 4;
        if (!b) want = want * 32 + 5;
        if (!y) want = want * 32 + 6;
        try expectEqual(want, calls);

        calls = 0;
        var p: u32 = 10;
        const got = branchLater(a, b, &p);
        try expectEqual(@as(u32, if (x) 111 else if (!a and !b) 116 else 0), got);
        try expectEqual(@as(u32, if (x or (!a and !b)) 11 else 16), p);
    }
}
