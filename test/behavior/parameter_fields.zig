//! Fields inside of large fields of parameters, read through the address of the parameter or of a copy of it.
//! A backend may read them where the caller has them, but only if nothing else can see or write the copy.

const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Leaf = struct { pad: [30]u64, x: u64, y: u32, link: ?*const u64 };
const Pair = extern struct { a: [40]u32, b: [3]u64 };
const Middle = struct { pad: [20]u64, leaf: Leaf, list: [40]u32, pairs: [4]Pair };
const Outer = struct { id: u64, middle: Middle, choice: union(enum) { one: Leaf, two: u8 }, maybe: ?Leaf };

fn leaf(n: u32) Leaf {
    return .{ .pad = @splat(n), .x = n + 1, .y = n + 2, .link = null };
}
fn outer(n: u32) Outer {
    var o: Outer = .{
        .id = n,
        .middle = .{ .pad = @splat(n + 3), .leaf = leaf(n + 10), .list = undefined, .pairs = undefined },
        .choice = .{ .one = leaf(n + 20) },
        .maybe = leaf(n + 30),
    };
    for (&o.middle.list, 0..) |*e, i| e.* = @intCast(n + 40 + i);
    for (&o.middle.pairs, 0..) |*e, i| e.* = .{ .a = @splat(@intCast(n + 100 + i)), .b = .{ n + 200 + i, n + 300 + i, n + 400 + i } };
    return o;
}

fn readX(l: *const Leaf) u64 {
    return l.x;
}
noinline fn opaqueUse(l: *const Leaf) u64 {
    return l.x + l.y;
}
noinline fn overwrite(l: *Leaf) void {
    l.* = leaf(5000);
}
noinline fn identity(p: usize) usize {
    return p;
}

noinline fn onlyRead(o: Outer, i: usize) u64 {
    const p = &o;
    var sum: u64 = readX(&p.middle.leaf) *% 3 +% p.middle.leaf.y;
    for (0..5) |k| sum = sum *% 7 +% p.middle.list[i + k] +% p.middle.pairs[k & 3].b[i % 3] +% p.middle.pairs[1].a[k];
    if (i & 1 != 0) sum +%= p.choice.one.x +% p.maybe.?.y;
    return sum +% @intFromBool(p.middle.leaf.link == null);
}

test "fields inside of fields of a parameter" {
    for (0..6) |i| {
        const n: u64 = 7;
        var sum: u64 = (n + 11) * 3 + n + 12;
        for (0..5) |k| sum = sum *% 7 +% (n + 40 + i + k) +% (n + 200 + 100 * (i % 3) + (k & 3)) +% (n + 101);
        if (i & 1 != 0) sum +%= n + 21 + n + 32;
        try expectEqual(sum + 1, onlyRead(outer(7), i));
    }
}

var shared: Outer = undefined;

noinline fn writeSource(o: Outer) u64 {
    const p = &o;
    const before = p.middle.leaf.x;
    shared = outer(900);
    overwrite(&shared.middle.leaf);
    return before *% 100_000 +% p.middle.leaf.x *% 100 +% p.middle.pairs[2].b[0];
}

test "the argument is written during the call" {
    shared = outer(1);
    try expectEqual(12 * 100_000 + 12 * 100 + 203, writeSource(shared));
    try expectEqual(5001, shared.middle.leaf.x);
}

noinline fn writtenTwice(o: Outer, n: u32) u64 {
    var copy = o;
    const p = &copy;
    const first = p.middle.leaf.x;
    if (n & 1 != 0) copy = outer(n);
    return first *% 1000 +% p.middle.leaf.x;
}
noinline fn writtenThroughField(o: Outer) u64 {
    var copy = o;
    const l = &copy.middle.leaf;
    const first = copy.middle.leaf.x;
    l.x = 77;
    copy.middle.list[3] = 5;
    copy.middle.pairs[2].b[1] = 6;
    return first *% 1_000_000 +% copy.middle.leaf.x *% 1000 +% copy.middle.list[3] *% 10 +% copy.middle.pairs[2].b[1] +% o.middle.leaf.x +% o.middle.list[3];
}
noinline fn writtenByCall(o: Outer) u64 {
    var copy = o;
    const first = copy.middle.leaf.x;
    overwrite(&copy.middle.leaf);
    return first *% 10_000 +% copy.middle.leaf.x +% o.middle.leaf.x;
}
noinline fn writtenOnOnePath(o: Outer, other: *const Outer, n: u32) u64 {
    var copy: Outer = undefined;
    if (n & 1 == 0) copy = o else copy = other.*;
    return copy.middle.leaf.x *% 1000 +% copy.middle.pairs[n & 3].b[2];
}
noinline fn writtenInLoop(o: Outer, n: u32) u64 {
    var copy = o;
    var sum: u64 = 0;
    for (0..n) |i| {
        sum = sum *% 31 +% copy.middle.leaf.x +% copy.middle.list[i];
        copy.middle.leaf.x += i;
    }
    return sum +% o.middle.leaf.x;
}

test "copies of a parameter that are written" {
    const o = outer(1);
    const other = outer(60);
    try expectEqual(12 * 1000 + 12, writtenTwice(o, 2));
    try expectEqual(12 * 1000 + 14, writtenTwice(o, 3));
    try expectEqual(12 * 1_000_000 + 77 * 1000 + 50 + 6 + 12 + 44, writtenThroughField(o));
    try expectEqual(12 * 10_000 + 5001 + 12, writtenByCall(o));
    try expectEqual(12 * 1000 + 403, writtenOnOnePath(o, &other, 2));
    try expectEqual(71 * 1000 + 461, writtenOnOnePath(o, &other, 1));
    var x: u64 = 12;
    var sum: u64 = 0;
    for (0..9) |i| {
        sum = sum *% 31 +% x +% (41 + i);
        x += i;
    }
    try expectEqual(sum + 12, writtenInLoop(o, 9));
}

var kept: *const Leaf = undefined;

noinline fn keepAddress(o: Outer, n: u64) u64 {
    var copy = o;
    kept = &copy.middle.leaf;
    copy.middle.leaf.x = n;
    return kept.x *% 1000 +% opaqueUse(kept) +% o.middle.leaf.x;
}
noinline fn passAddress(o: Outer) u64 {
    const copy = o;
    return opaqueUse(&copy.middle.leaf) *% 100 +% copy.middle.leaf.x;
}
noinline fn compareAddresses(o: Outer) [3]bool {
    // Two variables at the same time have two addresses, even if both are only read.
    var copy = o;
    _ = &copy;
    const a = identity(@intFromPtr(&copy.middle.leaf));
    const b = identity(@intFromPtr(&copy.middle.leaf.x));
    return .{ &copy.middle.leaf != &o.middle.leaf, b - a == @offsetOf(Leaf, "x"), copy.middle.leaf.x == o.middle.leaf.x };
}
noinline fn sliceOfField(o: Outer, from: usize) u64 {
    const copy = o;
    var sum: u64 = copy.middle.leaf.x;
    for (copy.middle.list[from..]) |e| sum = sum *% 3 +% e;
    return sum;
}
noinline fn otherAccess(o: Outer) u64 {
    var copy = o;
    const v: *volatile u64 = &copy.middle.leaf.x;
    v.* = v.* + 1;
    const a = @atomicRmw(u64, &copy.middle.leaf.pad[2], .Add, 5, .seq_cst);
    return copy.middle.leaf.x *% 10_000 +% a *% 100 +% copy.middle.leaf.pad[2] +% o.middle.leaf.pad[2];
}

test "the address of a copy of a parameter is used" {
    const o = outer(1);
    try expectEqual(99 * 1000 + 99 + 13 + 12, keepAddress(o, 99));
    try expectEqual((12 + 13) * 100 + 12, passAddress(o));
    try expectEqual([3]bool{ true, true, true }, compareAddresses(o));
    var sum: u64 = 12;
    for (30..40) |i| sum = sum *% 3 +% (41 + i);
    try expectEqual(sum, sliceOfField(o, 30));
    try expectEqual(13 * 10_000 + 11 * 100 + 16 + 11, otherAccess(o));
}

noinline fn pass(m: Middle, l: Leaf, m2: Middle, n: usize) u64 {
    return m.leaf.x +% l.x *% 10 +% m2.pairs[n].b[1] *% 100 +% m.list[n];
}
noinline fn passFields(o: Outer, n: usize) u64 {
    return pass(o.middle, o.middle.leaf, o.middle, n) +% pass(o.middle, o.maybe.?, o.middle, n + 1);
}
noinline fn returnField(o: Outer, target: *Outer) Middle {
    target.middle = o.middle;
    target.middle.leaf = o.choice.one;
    return o.middle;
}
noinline fn onStack(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, o: Outer, o2: Outer, n: usize) u64 {
    const p = &o2;
    var sum = a + b + c + d + e + f;
    if (n & 1 == 0) sum +%= p.middle.pairs[n].b[n] *% 100;
    return sum +% o.middle.leaf.x *% 1_000_000 +% p.middle.leaf.x *% 1000;
}
fn cConvention(p: Pair, n: usize) callconv(.c) u64 {
    const q = &p;
    return q.a[n] + q.b[n % 3];
}

test "fields of parameters as arguments and results" {
    const o = outer(1);
    try expectEqual((12 + 120 + 30_100 + 41) + (100 * 0) + (12 + 320 + 30_200 + 42), passFields(o, 0));
    var target = outer(50);
    target.middle = returnField(target, &target);
    try expectEqual(61, target.middle.leaf.x);
    try expectEqual(50, target.id);
    try expectEqual(12 * 1_000_000 + 62_000 + 45_300 + 21, onStack(1, 2, 3, 4, 5, 6, o, outer(51), 2));
    var call: *const @TypeOf(cConvention) = &cConvention;
    _ = &call;
    try expectEqual(102 + 402, call(o.middle.pairs[1], 2));
}

test "fields inside of fields of a parameter need no copy" {
    if (builtin.zig_backend != .stage2_x86_64 or (builtin.mode == .debug and !builtin.strip_debug_info)) return error.SkipZigTest;
    const Huge = struct { id: u64, inner: struct { pad: [600]u64, last: struct { pad: [10]u64, x: u64, list: [8]u32 } } };
    const S = struct {
        noinline fn depth() usize {
            return @frameAddress();
        }
        noinline fn reads(h: Huge, i: usize) struct { u64, usize } {
            const p = &h;
            var sum: u64 = p.inner.last.x;
            for (0..3) |k| sum += p.inner.last.list[i + k] + p.inner.pad[k];
            return .{ sum, @frameAddress() - depth() };
        }
    };
    const sum, const size = S.reads(.{ .id = 1, .inner = .{ .pad = @splat(2), .last = .{ .pad = @splat(3), .x = 4, .list = @splat(5) } } }, 1);
    try expectEqual(4 + 3 * 7, sum);
    try expect(size < 1024);
}
