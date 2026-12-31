//! Structs that are arguments, and that a backend may pass as the address of the value that the caller has.
//! Whatever is written during a call, a parameter keeps its value, and so does the argument of the caller.

const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Small = struct { a: u64, b: u64, c: u8 };
const Large = struct {
    a: [20]u64,
    b: Small,
    c: u32,

    fn init(x: u64) Large {
        var result: Large = undefined;
        for (&result.a, 0..) |*e, i| e.* = x + i;
        result.b = small(x + 100);
        result.c = @truncate(x + 200);
        return result;
    }
    fn sum(l: Large) u64 {
        var result: u64 = l.c;
        for (l.a) |e| result += e;
        return result + l.b.a + l.b.b + l.b.c;
    }
};
fn small(x: u64) Small {
    return .{ .a = x, .b = x + 1, .c = @truncate(x + 2) };
}
fn eql(a: Small, b: Small) bool {
    return a.a == b.a and a.b == b.b and a.c == b.c;
}

fn skip() !void {
    if (builtin.zig_backend == .stage2_wasm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest; // TODO
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest; // TODO
}

var global: Small = undefined;
var global_large: Large = undefined;
var array: [4]Small = undefined;
var outer: struct { x: u64, inner: Small, y: u64 } = undefined;
var choice: union(enum) { one: Small, two: [3]u64 } = undefined;

noinline fn swapped(s: Small, target: *Small) Small {
    target.a = s.b;
    target.b = s.a;
    target.c = s.c +% 1;
    return .{ .a = s.b, .b = s.a, .c = s.c };
}

test "the result goes to the place of an argument" {
    try skip();
    var x = small(5);
    x = swapped(x, &x);
    try expectEqual(Small{ .a = 6, .b = 5, .c = 7 }, x);
    global = small(5);
    global = swapped(global, &global);
    try expectEqual(Small{ .a = 6, .b = 5, .c = 7 }, global);
    outer = .{ .x = 1, .inner = small(5), .y = 2 };
    outer.inner = swapped(outer.inner, &outer.inner);
    try expectEqual(Small{ .a = 6, .b = 5, .c = 7 }, outer.inner);
    try expect(outer.x == 1 and outer.y == 2);
    choice = .{ .one = small(5) };
    choice = .{ .one = swapped(choice.one, &choice.one) };
    try expectEqual(Small{ .a = 6, .b = 5, .c = 7 }, choice.one);
}

noinline fn overwrites(s: Small, l: Large, index: usize) u64 {
    const before = Large.sum(l) + s.a;
    global = small(1000);
    global_large = .init(1000);
    for (&array) |*e| e.* = small(1000);
    outer.inner = small(1000);
    choice = .{ .two = @splat(1000) };
    std.debug.assert(before == Large.sum(l) + s.a);
    return s.a + s.b + s.c + l.a[index] + l.b.b;
}

test "the callee writes to the memory that the argument was loaded from" {
    try skip();
    const expected = 5 + 6 + 7 + (7 + 3) + 108;
    global_large = .init(7);
    global = small(5);
    try expectEqual(expected, overwrites(global, global_large, 3));
    global_large = .init(7);
    array[2] = small(5);
    var index: usize = 2;
    _ = &index;
    try expectEqual(expected, overwrites(array[index], global_large, 3));
    global_large = .init(7);
    outer.inner = small(5);
    try expectEqual(expected, overwrites(outer.inner, global_large, 3));
    global_large = .init(7);
    choice = .{ .one = small(5) };
    try expectEqual(expected, overwrites(choice.one, global_large, 3));
}

noinline fn modifiesCopy(s: Small, l: Large) u64 {
    var copy = s;
    copy.a += 10;
    var a = s.a;
    a += 20;
    var copy_large = l;
    copy_large.a[2] += 30;
    std.mem.doNotOptimizeAway(&copy);
    std.mem.doNotOptimizeAway(&copy_large);
    return copy.a + a + s.a + copy_large.a[2] + l.a[2];
}
noinline fn passesOn(s: Small, l: Large) u64 {
    return modifiesCopy(s, l) + modifiesCopy(s, l) + s.a + l.a[2];
}

test "the argument keeps its value" {
    try skip();
    var x: u64 = 5;
    _ = &x;
    const s = small(x);
    const l: Large = .init(x);
    const sum = Large.sum(l);
    const once = 15 + 25 + 5 + 37 + 7;
    try expectEqual(once, modifiesCopy(s, l));
    try expectEqual(2 * once + 5 + 7, passesOn(s, l));
    try expect(eql(s, small(5)));
    try expectEqual(sum, Large.sum(l));
    try expectEqual(15 + 25 + 5 + 37 + 7, modifiesCopy(.{ .a = 5, .b = 6, .c = 7 }, comptime Large.init(5)));
}

noinline fn many(a: Small, b: u64, c: Small, d: u64, e: Small, f: u64, g: Small, h: u64, i: Small, j: u64, k: Small, l: u8) u64 {
    return a.a + b + c.a + d + e.a + f + g.a + h + i.a + j + k.a + l + k.c;
}

test "more arguments than registers" {
    try skip();
    const s = small(1);
    try expectEqual(1 + 2 + 3 + 4 + 5 + 6 + 7 + 8 + 9 + 10 + 11 + 12 + 13, many(s, 2, small(3), 4, small(5), 6, small(7), 8, small(9), 10, small(11), 12));
}

noinline fn recursive(s: Small, t: Small, depth: u32) Small {
    if (depth == 0) return s;
    const r = recursive(t, .{ .a = s.a + 1, .b = s.b, .c = s.c }, depth - 1);
    return .{ .a = r.a + s.a, .b = r.b + t.a, .c = r.c };
}

test "recursion with exchanged arguments" {
    try skip();
    try expectEqual(Small{ .a = 14, .b = 19, .c = 7 }, recursive(small(1), small(5), 3));
}

noinline fn failable(s: Small, fail: bool) error{Failed}!Small {
    if (fail) return error.Failed;
    return .{ .a = s.b, .b = s.a, .c = s.c };
}

test "error unions, optionals, unions and function pointers" {
    try skip();
    var x = small(5);
    x = failable(x, true) catch x;
    try expectEqual(small(5), x);
    x = try failable(x, false);
    try expectEqual(Small{ .a = 6, .b = 5, .c = 7 }, x);

    const S = struct {
        noinline fn optional(o: ?Small) u64 {
            return if (o) |s| s.a + s.b else 1;
        }
        noinline fn errorUnion(e: error{Failed}!Small) u64 {
            const s = e catch return 1;
            return s.a + s.c;
        }
        noinline fn tried(e: error{Failed}!Small) !u64 {
            return (try e).b;
        }
        noinline fn tagged(u: union(enum) { one: Small, two: [5]u32 }) u64 {
            return switch (u) {
                .one => |s| s.b,
                .two => |t| t[4],
            };
        }
        noinline fn wide(a: u256, b: u256) u256 {
            return a + b;
        }
        noinline fn less(a: u256, b: u256) bool {
            return a < b;
        }
        noinline fn element(a: [40]u8, i: usize) u8 {
            return a[i];
        }
        noinline fn vector(v: @Vector(16, u32)) u32 {
            return @reduce(.Add, v);
        }
        noinline fn overAligned(a: struct { x: u32 align(64), y: [5]u32 }) !u32 {
            return a.x + a.y[1];
        }
    };
    var f: *const fn (Small, bool) error{Failed}!Small = &failable;
    _ = &f;
    try expectEqual(small(5), blk: {
        var y = try f(x, false);
        y = .{ .a = y.a, .b = y.b, .c = 7 };
        break :blk y;
    });
    try expectEqual(11, S.optional(small(5)));
    try expectEqual(1, S.optional(null));
    try expectEqual(12, S.errorUnion(small(5)));
    try expectEqual(1, S.errorUnion(error.Failed));
    try expectEqual(6, try S.tried(small(5)));
    try std.testing.expectError(error.Failed, S.tried(error.Failed));
    try expectEqual(6, S.tagged(.{ .one = small(5) }));
    try expectEqual(9, S.tagged(.{ .two = .{ 5, 6, 7, 8, 9 } }));
    var big: u256 = 1 << 200;
    _ = &big;
    try expectEqual((1 << 200) + 5, S.wide(big, 5));
    try expect(S.less(5, big) and !S.less(big, 5) and !S.less(big, big));
    var bytes: [40]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @intCast(i * 2);
    try expectEqual(62, S.element(bytes, 31));
    try expectEqual(16 * 3, S.vector(@splat(3)));
    try expectEqual(9, try S.overAligned(.{ .x = 3, .y = .{ 5, 6, 7, 8, 9 } }));
}

noinline fn keepsAddress(s: Small) u64 {
    const previous = kept;
    defer kept = previous;
    kept = &s;
    return changesAll() + s.a;
}
var kept: *const Small = &global;
noinline fn changesAll() u64 {
    global = small(1000);
    for (&array) |*e| e.* = small(1000);
    return kept.a + kept.b;
}

test "the address of a parameter" {
    try skip();
    global = small(5);
    try expectEqual(5 + 6 + 5, keepsAddress(global));
    array[1] = small(7);
    try expectEqual(7 + 8 + 7, keepsAddress(array[1]));
}

test "values of a loop as arguments" {
    try skip();
    var s = small(1);
    var sum: u64 = 0;
    for (0..5) |i| {
        const previous = s;
        s = swapped(s, &global);
        s.a += i;
        sum += swapped(previous, &s).a + previous.b;
    }
    try expectEqual(sum, reference: {
        var r = small(1);
        var expected: u64 = 0;
        for (0..5) |i| {
            const p = r;
            r = .{ .a = p.b + i, .b = p.a, .c = p.c };
            r = .{ .a = p.b, .b = p.a, .c = p.c +% 1 };
            expected += p.b + p.b;
        }
        break :reference expected;
    });
}

test "a field with less alignment than its type" {
    try skip();
    const Inner = struct { v: @Vector(4, u32), w: @Vector(4, u32) };
    const S = struct {
        const Outer = struct { a: u8 align(1), inner: Inner align(1), b: u8 align(1) };
        noinline fn make(x: u32) Outer {
            return .{ .a = 1, .inner = .{ .v = @splat(x), .w = @splat(x + 1) }, .b = 2 };
        }
        noinline fn failing(x: u32) error{Failed}!Outer {
            return make(x);
        }
        noinline fn add(p: Inner, v: @Vector(4, u32)) u32 {
            return @reduce(.Add, (v +% p.v) ^ p.w);
        }
    };
    const v: @Vector(4, u32) = .{ 1, 2, 3, 4 };
    const expected = (6 ^ 6) + (7 ^ 6) + (8 ^ 6) + (9 ^ 6);
    try expectEqual(expected, S.add(S.make(5).inner, v));
    try expectEqual(expected, S.add((try S.failing(5)).inner, v));
    const outer_value = S.make(5);
    try expectEqual(1 + 2, outer_value.a + outer_value.b);
    try expectEqual(expected, S.add(outer_value.inner, v));
}

test "parts that are too large for registers" {
    try skip();
    const Part = struct { values: [300]u64 };
    const S = struct {
        const Whole = struct { a: u64, first: Part, b: u64, second: Part, c: ?Part };
        noinline fn make(x: u64) Whole {
            return .{ .a = x, .first = part(x), .b = x + 1, .second = part(x + 100), .c = part(x + 200) };
        }
        noinline fn part(x: u64) Part {
            var result: Part = undefined;
            for (&result.values, 0..) |*v, i| v.* = x + i;
            return result;
        }
        noinline fn second(w: Whole) Part {
            return w.second;
        }
        noinline fn both(w: Whole, n: u64, target: *Whole) struct { Part, u64, Part, ?Part } {
            const x = n * w.a + w.b;
            target.b = 5;
            return .{ w.second, x, w.first, w.c };
        }
        noinline fn into(target: *[3]Part, w: Whole, i: usize, j: usize, n: u64) u64 {
            target[i] = w.second;
            target[j] = w.c orelse w.first;
            target[3 - i - j] = w.first;
            return i + j + n + w.a + target[i].values[j] + w.first.values[i];
        }
        noinline fn busy(a: u64, b: u64, c: u64, w: Whole, d: u64, e: u64, f: u64) struct { Part, Part, Part, u64 } {
            const x = a + b;
            const y = b + c;
            const first = w.first;
            const z = d + e;
            const last = w.c orelse w.second;
            return .{ w.second, first, last, (x ^ y) + (z ^ x) + (y ^ f) + a * d + w.b };
        }
    };
    var w = S.make(7);
    try expectEqual(S.part(107), S.second(w));
    const p, const x, const q, const r = S.both(w, 3, &w);
    try expectEqual(S.part(107), p);
    try expectEqual(3 * 7 + 8, x);
    try expectEqual(S.part(7), q);
    try expectEqual(S.part(207), r.?);
    try expectEqual(5, w.b);
    var target: [3]Part = undefined;
    try expectEqual(2 + 0 + 9 + 7 + 107 + 9, S.into(&target, w, 2, 0, 9));
    try expectEqual([3]Part{ S.part(207), S.part(7), S.part(107) }, target);
    w = S.make(7);
    const s, const f, const l, const y = S.busy(1, 2, 3, w, 4, 5, 6);
    try expectEqual([3]Part{ S.part(107), S.part(7), S.part(207) }, .{ s, f, l });
    try expectEqual((3 ^ 5) + (9 ^ 3) + (5 ^ 6) + 4 + 8, y);
}

const Nested = struct {
    a: u64,
    part: struct { values: [6]u64, small: Small, large: [40]u64 },
    b: u32,

    fn init(x: u64) Nested {
        var result: Nested = undefined;
        result.a = x;
        for (&result.part.values, 0..) |*v, i| v.* = x + i;
        result.part.small = small(x + 20);
        for (&result.part.large, 0..) |*v, i| v.* = x + 30 + i;
        result.b = @truncate(x + 100);
        return result;
    }
};
const branches = struct {
    noinline fn next(x: u64) u64 {
        return x *% 7 +% 3;
    }
    /// More values at the same time than there are registers.
    inline fn pressure(x: u64) u64 {
        const a = next(x);
        const b = a ^ x;
        const c = next(b);
        const d = c +% a;
        const e = d ^ b;
        const f = e +% c;
        const g = f ^ d;
        const h = g +% e;
        const i = h ^ f;
        const j = i +% g;
        const k = j ^ h;
        const l = k +% i;
        const m = l ^ j;
        const n = next(m);
        return a +% (b ^ c) +% (d ^ e) +% (f ^ g) +% (h ^ i) +% (j ^ k) +% (l ^ m) +% n;
    }
    fn sum(p: anytype) u64 {
        var result = p.small.a +% p.small.b +% p.small.c;
        for (p.values) |v| result = result *% 3 +% v;
        for (p.large) |v| result = result *% 3 +% v;
        return result;
    }
    noinline fn plain(p: Nested, x: u64, n: usize) u64 {
        var h = p.part.values[1] +% p.a;
        const before = p.part;
        if (x & 1 != 0) {
            h +%= pressure(h);
            h ^= sum(p.part);
        } else h +%= p.part.small.b;
        h = h *% 3 +% p.part.small.a +% before.values[2];
        switch (x & 3) {
            0 => h +%= p.part.large[n],
            1 => {
                const inside = p.part;
                h +%= pressure(h ^ inside.values[3]) +% inside.large[n];
            },
            else => h ^= next(p.part.small.c),
        }
        h = h *% 3 +% sum(p.part);
        for (0..n) |i| {
            const inside = p.part;
            if (i & 1 != 0) h +%= pressure(h) +% inside.small.a;
            h = h *% 3 +% p.part.values[i % 6] +% inside.large[i];
        }
        return h *% 3 +% sum(p.part) +% before.large[39] +% p.b;
    }
    noinline fn optional(p: ?Nested, x: u64, n: usize) u64 {
        var h: u64 = x;
        if (p) |q| h +%= sum(q.part) else h +%= 1;
        if (x & 1 != 0) {
            h +%= pressure(h);
            if (p) |q| h ^= sum(q.part);
        }
        for (0..n) |i| {
            const q = p orelse break;
            if (i & 1 != 0) h +%= pressure(h) +% q.part.small.a;
            h = h *% 3 +% q.part.values[i % 6];
        }
        const q = p orelse return h;
        return h *% 3 +% sum(q.part) +% q.b;
    }
    noinline fn errorUnion(p: error{ Failed, Odd }!Nested, x: u64, n: usize) error{ Failed, Odd }!u64 {
        var h: u64 = x;
        if (p) |q| h +%= sum(q.part) else |err| if (err == error.Odd) return 5;
        const first = (try p).part;
        switch (x & 3) {
            0 => h +%= first.small.a,
            1 => h +%= pressure(h) ^ sum((try p).part),
            else => h ^= next(first.small.c),
        }
        for (0..n) |i| {
            const inside = try p;
            if (i & 1 != 0) h +%= pressure(h) +% inside.part.small.a;
            h = h *% 3 +% inside.part.values[i % 6];
        }
        return h *% 3 +% sum((try p).part) +% first.values[4] +% sum(first);
    }
};

test "parts of an argument on several paths" {
    try skip();
    var total: u64 = 0;
    var one: u64 = 1;
    _ = &one;
    for (0..8) |x| for (0..5) |n| {
        const p: Nested = .init(x + 5);
        const optional: ?Nested = if (x == 6) null else p;
        const failed: error{ Failed, Odd }!Nested = if (x == 6) error.Failed else if (x == 7) error.Odd else p;
        total = total *% 31 +% branches.plain(p, x * one, n);
        total = total *% 31 +% branches.optional(optional, x * one, n);
        total = total *% 31 +% (branches.errorUnion(failed, x * one, n) catch |err| @as(u64, if (err == error.Failed) 77 else 78));
        try expectEqual(x + 5, p.a);
        try expectEqual(x + 105, p.b);
    };
    try expectEqual(comptime total: {
        @setEvalBranchQuota(1_000_000);
        var expected: u64 = 0;
        for (0..8) |x| for (0..5) |n| {
            const p: Nested = .init(x + 5);
            const optional: ?Nested = if (x == 6) null else p;
            const failed: error{ Failed, Odd }!Nested = if (x == 6) error.Failed else if (x == 7) error.Odd else p;
            expected = expected *% 31 +% branches.plain(p, x, n);
            expected = expected *% 31 +% branches.optional(optional, x, n);
            expected = expected *% 31 +% (branches.errorUnion(failed, x, n) catch |err| @as(u64, if (err == error.Failed) 77 else 78));
        };
        break :total expected;
    }, total);
}

const Order = struct { index: usize, limit: u64, part: Small, values: [4]u64 };
const rare = struct {
    var seen: u64 = 0;

    noinline fn note(o: Order, s: Small, x: u64) void {
        seen = seen *% 31 +% o.part.b +% o.values[o.index & 3] +% s.a +% x;
    }
    /// Its cold code is in the one of the caller.
    inline fn check(o: Order, x: u64) u64 {
        if (x > o.limit) {
            @branchHint(.cold);
            note(o, o.part, x);
            return o.values[3];
        }
        return x;
    }
    noinline fn run(o: Order, s: Small, data: []const u64, n: u64) error{ Limit, Part }!u64 {
        var h: u64 = s.c;
        for (0..n) |i| {
            // Each of these has a call to a panic function with parts of the parameters.
            h = h *% 3 +% data[o.index + i] +% (o.limit - i) +% o.values[i];
            if (h & 7 == s.a & 7) {
                @branchHint(.unlikely);
                note(o, s, h);
                h +%= o.part.a;
                if (i == 2) {
                    @branchHint(.cold);
                    note(.{ .index = i, .limit = o.limit, .part = s, .values = o.values }, o.part, s.b);
                    if (o.part.c & 1 != 0) return error.Part;
                }
            }
            h ^= check(o, h & 15);
        }
        if (h & 3 == 0) {
            @branchHint(.cold);
            note(o, s, o.limit);
            return if (s.c & 1 == 0) error.Limit else o.part.b ^ s.b;
        }
        return h +% o.part.c +% s.b;
    }
    fn all() [2]u64 {
        seen = 0;
        var total: u64 = 0;
        const data = [_]u64{ 5, 8, 13, 21, 34, 55, 89, 144 };
        for (0..40) |x| {
            const o: Order = .{ .index = x & 3, .limit = 4 + x % 9, .part = small(x), .values = .{ x, x + 3, x * 5, 7 } };
            const s = small(x * 3);
            total = total *% 31 +% (run(o, s, &data, x % 5) catch |err| @as(u64, if (err == error.Limit) 71 else 72));
            total = total *% 31 +% o.part.a +% s.b;
        }
        return .{ total, seen };
    }
};

test "a parameter in code that rarely runs" {
    try skip();
    try expectEqual([2]u64{ 12121382441630947796, 16243035632007303237 }, rare.all());
}
