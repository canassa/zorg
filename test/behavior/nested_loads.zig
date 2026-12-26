//! Copies of structs of which only fields inside of fields are read, while the
//! memory that they come from changes.

const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Leaf = struct { pad: [30]u64, x: u64, y: u32 };
const Middle = struct { pad: [30]u64, leaf: Leaf, next: ?*const Outer, count: u16 };
const Outer = struct { id: u64, middle: Middle, link: *const Middle, last: u8 };

const far: Middle = .{
    .pad = @splat(9),
    .leaf = .{ .pad = @splat(8), .x = 1000, .y = 2000 },
    .next = null,
    .count = 3000,
};

fn outer(n: u32) Outer {
    return .{
        .id = n,
        .middle = .{
            .pad = @splat(n + 1),
            .leaf = .{ .pad = @splat(n + 2), .x = n + 3, .y = n + 4 },
            .next = null,
            .count = @intCast(n + 5),
        },
        .link = &far,
        .last = @truncate(n + 6),
    };
}

fn readX(o: Outer) u64 {
    return o.middle.leaf.x;
}

fn readCount(o: Outer) u16 {
    return o.middle.count;
}

fn readLink(o: Outer) u64 {
    return o.link.leaf.x;
}

noinline fn writeBetween(p: *Outer, alias: *Outer) u64 {
    const old = p.*;
    const q = &old;
    alias.middle.leaf.x = 70;
    alias.middle.count = 71;
    return q.middle.leaf.x * 1000 + q.middle.count;
}

test "memory written between the copy and the read of a nested field" {
    var a = outer(1);
    try expectEqual(4006, writeBetween(&a, &a));
    try expectEqual(70, a.middle.leaf.x);
    try expectEqual(70, readX(a));
    try expectEqual(71, readCount(a));
}

noinline fn overwrite(p: *Outer) void {
    p.* = outer(500);
}

noinline fn callBetween(p: *Outer) u64 {
    const old = p.*;
    const q = &old;
    overwrite(p);
    return q.middle.leaf.x * 10_000 + p.middle.leaf.x;
}

test "call that writes between the copy and the read of a nested field" {
    var a = outer(1);
    try expectEqual(40503, callBetween(&a));
}

noinline fn addLater(p: *const u64, n: *u64) void {
    n.* += p.*;
}

noinline fn addressTaken(p: *Outer) u64 {
    const old = p.*;
    const q = &old;
    p.middle.leaf.x = 0;
    var sum: u64 = q.middle.count;
    addLater(&q.middle.leaf.x, &sum);
    return sum;
}

noinline fn changedCopy(p: *Outer) u64 {
    var copy = p.*;
    const x = &copy.middle.leaf.x;
    x.* += 100;
    return copy.middle.leaf.x * 1000 + p.middle.leaf.x;
}

test "address of a nested field of a copy" {
    var a = outer(1);
    try expectEqual(4 + 6, addressTaken(&a));
    a = outer(1);
    try expectEqual(104_004, changedCopy(&a));
}

noinline fn pointerChanges(first: *Outer, second: *Outer) u64 {
    var p = first;
    const old = p.*;
    const q = &old;
    p = second;
    std.mem.doNotOptimizeAway(&p);
    return q.middle.leaf.x * 1000 + p.*.middle.leaf.x;
}

noinline fn pointerInside(p: *Outer) u64 {
    const old = p.*;
    const q = &old;
    p.link = &p.middle;
    return readLink(old) + q.link.count + readLink(p.*);
}

test "outer pointer that changes between the copy and the read" {
    var a = outer(1);
    var b = outer(10);
    try expectEqual(4013, pointerChanges(&a, &b));
    try expectEqual(1000 + 3000 + 4, pointerInside(&a));
}

noinline fn volatileCopy(p: *volatile Outer) u64 {
    const old = p.*;
    const q = &old;
    p.middle.leaf.x = 5;
    return q.middle.leaf.x;
}

test "nested field of a volatile copy" {
    var a = outer(1);
    try expectEqual(4, volatileCopy(&a));
    try expectEqual(5, a.middle.leaf.x);
}

const Bits = packed struct(u64) { a: u3, inner: packed struct(u41) { b: u5, c: u33, d: u3 }, e: u20 };
const HasBits = struct { pad: [20]u64, deep: struct { pad: [20]u64, bits: Bits, after: u8 } };

fn readBits(h: HasBits) u33 {
    return h.deep.bits.inner.c;
}

noinline fn packedBetween(p: *HasBits) u64 {
    const old = p.*;
    const q = &old;
    p.deep.bits.inner.c = 1;
    p.deep.bits.inner.d = 7;
    return @as(u64, q.deep.bits.inner.c) * 100 + @as(u64, q.deep.bits.inner.d) * 10 + readBits(p.*);
}

test "packed fields inside of a copied field" {
    var h: HasBits = .{ .pad = @splat(1), .deep = .{
        .pad = @splat(2),
        .bits = .{ .a = 5, .inner = .{ .b = 9, .c = 0x1_2345_6789, .d = 3 }, .e = 77 },
        .after = 4,
    } };
    try expectEqual(0x1_2345_6789 * 100 + 30 + 1, packedBetween(&h));
    try expectEqual(5, h.deep.bits.a);
    try expectEqual(77, h.deep.bits.e);
}

const Choice = union(enum) { none, leaf: Leaf, small: u8, middle: Middle };
const HasChoice = struct { id: u64, choice: Choice, pad: [10]u64 };
const Bare = union { leaf: Leaf, words: [40]u64 };
const HasBare = struct { id: u64, bare: Bare };

fn readChoice(h: HasChoice) u64 {
    return switch (h.choice) {
        .none => 1,
        .leaf => |leaf| leaf.x,
        .small => |small| small,
        .middle => |middle| middle.leaf.x + middle.count,
    };
}

noinline fn unionBetween(p: *HasChoice, new: Choice) u64 {
    const old = p.*;
    const q = &old;
    p.choice = new;
    const before = switch (q.choice) {
        .leaf => q.choice.leaf.x,
        .middle => q.choice.middle.leaf.x,
        else => 0,
    };
    return before * 10_000 + readChoice(p.*);
}

test "unions inside of a copied field" {
    var h: HasChoice = .{ .id = 1, .choice = .{ .leaf = outer(1).middle.leaf }, .pad = @splat(3) };
    try expectEqual(40_009, unionBetween(&h, .{ .small = 9 }));
    try expectEqual(1, unionBetween(&h, .none));
    try expectEqual(1 * 0 + 13 + 15, unionBetween(&h, .{ .middle = outer(10).middle }));
    try expectEqual(130_001, unionBetween(&h, .none));

    var b: HasBare = .{ .id = 2, .bare = .{ .leaf = outer(1).middle.leaf } };
    const old = b;
    const q = &old;
    b.bare = .{ .words = @splat(6) };
    try expectEqual(4, q.bare.leaf.x);
    try expectEqual(6, b.bare.words[30]);
}

const HasOthers = struct {
    id: u64,
    deep: struct { list: [9]Leaf, maybe: ?Leaf, result: error{Bad}!Leaf, slice: []const u8 },
};

noinline fn othersBetween(p: *HasOthers, i: usize) u64 {
    const old = p.*;
    const q = &old;
    p.deep.list[i].x = 1;
    p.deep.maybe = null;
    p.deep.result = error.Bad;
    p.deep.slice = "";
    const maybe = if (q.deep.maybe) |*leaf| leaf.x else 0;
    const result = if (q.deep.result) |*leaf| leaf.x else |_| 0;
    return q.deep.list[i].x * 1000 + maybe * 100 + result * 10 + q.deep.slice.len;
}

test "arrays, optionals, error unions and slices inside of a copied field" {
    var h: HasOthers = .{ .id = 1, .deep = .{
        .list = undefined,
        .maybe = outer(2).middle.leaf,
        .result = outer(3).middle.leaf,
        .slice = "abc",
    } };
    for (&h.deep.list, 0..) |*leaf, i| leaf.* = outer(@intCast(i)).middle.leaf;
    try expectEqual(7000 + 500 + 60 + 3, othersBetween(&h, 4));
    try expectEqual(1, h.deep.list[4].x);
    try expect(h.deep.maybe == null);
    try expectEqual(1000, othersBetween(&h, 4));
}

noinline fn inLoop(p: *Outer, n: usize) u64 {
    var sum: u64 = 0;
    const first = p.*;
    const f = &first;
    for (0..n) |i| {
        const old = p.*;
        const q = &old;
        p.middle.leaf.x += i;
        if (i % 2 == 0) p.middle.count += 1 else sum += q.middle.count;
        sum += q.middle.leaf.x + f.middle.leaf.x;
    }
    return sum;
}

test "nested fields of copies before and in a loop" {
    var a = outer(1);
    // x is 4, 4, 5, 7 and the count 7, 8 in the odd rounds.
    try expectEqual((4 + 4 + 5 + 7) + 4 * 4 + 7 + 8, inLoop(&a, 4));
}

noinline fn branches(p: *Outer, which: u8) u64 {
    const old = p.*;
    const q = &old;
    if (which & 1 != 0) p.* = outer(100);
    if (which & 2 != 0) return q.middle.leaf.x;
    const whole = q.middle.leaf;
    if (which & 4 != 0) return whole.pad[29] + q.middle.leaf.y;
    return readX(q.*) + p.middle.leaf.x;
}

test "nested fields and whole parts in different branches" {
    for (0..8) |which| {
        var a = outer(1);
        const now: u64 = if (which & 1 != 0) 103 else 4;
        const want: u64 = if (which & 2 != 0) 4 else if (which & 4 != 0) 3 + 5 else 4 + now;
        try expectEqual(want, branches(&a, @intCast(which)));
    }
}

noinline fn copyOfCopy(p: *Outer) u64 {
    const a = p.*;
    const b = a;
    const qa = &a;
    const qb = &b;
    p.* = outer(100);
    const c = b.middle;
    const qc = &c;
    return qa.middle.leaf.x + qb.middle.leaf.y * 100 + qc.leaf.pad[3] * 10_000 + @as(u64, qc.count) * 1_000_000;
}

test "nested fields of a copy of a copy" {
    var a = outer(1);
    try expectEqual(4 + 500 + 30_000 + 6_000_000, copyOfCopy(&a));
}

noinline fn lowAlign(p: *align(1) Outer) u64 {
    const old = p.*;
    const q = &old;
    p.middle.leaf.y = 0;
    return q.middle.leaf.x * 100 + q.middle.leaf.y;
}

test "nested fields with less than the natural alignment" {
    var bytes: [@sizeOf(Outer) + 1]u8 = undefined;
    const p: *align(1) Outer = @ptrCast(bytes[1..]);
    p.* = outer(1);
    try expectEqual(405, lowAlign(p));
}

test "copies for nested fields need no memory" {
    if (builtin.zig_backend != .stage2_x86_64 or builtin.single_threaded or !builtin.strip_debug_info)
        return error.SkipZigTest;

    const Runner = struct {
        inline fn inlined(o: Outer) u64 {
            return o.middle.leaf.x;
        }

        noinline fn recurse(result: *volatile u64, o: *const Outer, depth: usize) void {
            inline for (0..6) |_| {
                result.* += inlined(o.*);
                const copy = o.*;
                const q = &copy;
                result.* += q.middle.leaf.x;
            }
            if (depth != 0) recurse(result, o, depth - 1);
            result.* += 1;
        }
    };

    // Twelve copies of the 0.8 KiB in each frame need 1.2 MiB.
    var result: u64 = 0;
    const a = outer(1);
    const thread = try std.Thread.spawn(.{ .stack_size = 512 * 1024 }, Runner.recurse, .{ &result, &a, 127 });
    thread.join();
    try expectEqual(128 * (12 * 4 + 1), result);
}
