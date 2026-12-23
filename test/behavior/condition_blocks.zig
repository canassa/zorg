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
