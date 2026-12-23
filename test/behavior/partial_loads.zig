//! Values loaded from memory of which only parts are used, while the memory
//! changes between the load and the use of a part.

const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const Vec = struct { x: f32, y: f32, z: f32 };
const Item = struct { id: u32, pos: Vec, tag: ?u16, name: [4]u8, big: [6]u64 };
const Shape = union(enum) { none, circle: Vec, box: struct { a: Vec, b: Vec }, id: u8 };
const Failure = error{ Bad, Worse };

fn item(n: u32) Item {
    return .{
        .id = n,
        .pos = .{ .x = @floatFromInt(n), .y = @floatFromInt(n + 1), .z = @floatFromInt(n + 2) },
        .tag = @intCast(n + 3),
        .name = @splat(@truncate(n + 4)),
        .big = @splat(n + 5),
    };
}

var global: Item = undefined;
var global_opt: ?Vec = null;
var global_items: [4]Item = undefined;

noinline fn clobberGlobals() void {
    global = item(900);
    global_opt = null;
    global_items = @splat(item(800));
}

noinline fn throughPointer(p: *Item, alias: *Item) u32 {
    const old = p.*;
    alias.id = 7;
    alias.pos.y = 70;
    return old.id * 1000 + @as(u32, @intFromFloat(old.pos.y));
}

test "store through an alias between load and use" {
    var a = item(3);
    try expectEqual(3004, throughPointer(&a, &a));
    try expectEqual(7, a.id);
    try expectEqual(70, a.pos.y);
}

noinline fn throughSlice(items: []Item, i: usize, j: usize) u64 {
    const old = items[i];
    items[j].id = 1;
    items[j].big[2] = 2;
    return old.id + old.big[2] * 100;
}

test "store through a slice element between load and use" {
    var items: [3]Item = .{ item(1), item(2), item(3) };
    try expectEqual(2 + 700, throughSlice(&items, 1, 1));
    try expectEqual(3 + 800, throughSlice(&items, 2, 0));
    try expectEqual(1, items[1].id);
}

noinline fn throughCall() f32 {
    const old = global;
    const opt = global_opt;
    clobberGlobals();
    return old.pos.z * 100 + if (opt) |v| v.x else -1;
}

test "call that changes a global between load and use" {
    global = item(5);
    global_opt = .{ .x = 9, .y = 8, .z = 7 };
    try expectEqual(709, throughCall());
    try expectEqual(null, global_opt);
    try expectEqual(90200 - 1, throughCall());
}

fn overwrite(p: *Item) void {
    p.* = item(50);
}
inline fn overwriteInline(p: *Item, n: u32) void {
    p.pos.x = @floatFromInt(n);
    p.id = n;
}

noinline fn throughInlined(p: *Item) u32 {
    const old = p.*;
    overwriteInline(p, 40);
    const middle = p.*;
    overwrite(p);
    return old.id + middle.id * 100 + p.id * 10000 + @as(u32, @intFromFloat(middle.pos.x + old.pos.x));
}

test "inlined callees that write between load and use" {
    var a = item(3);
    try expectEqual(3 + 4000 + 500000 + 43, throughInlined(&a));
}

noinline fn oneBranch(p: *Item, change: bool) u32 {
    const old = p.*;
    if (change) p.id = 100;
    return old.id + p.id * 1000;
}

test "store in only one branch between load and use" {
    var a = item(3);
    try expectEqual(3003, oneBranch(&a, false));
    try expectEqual(100003, oneBranch(&a, true));
}

noinline fn conditionalUse(p: *?Item, clear: bool) u64 {
    const old = p.*;
    if (clear) p.* = null;
    if (old) |v| return v.big[5] + v.id;
    return 0;
}

test "optional cleared before its payload is used" {
    var a: ?Item = item(3);
    try expectEqual(11, conditionalUse(&a, false));
    try expectEqual(11, conditionalUse(&a, true));
    try expectEqual(0, conditionalUse(&a, true));
}

noinline fn storeLaterInLoop(p: *Item, n: u32) u64 {
    var sum: u64 = 0;
    var last = p.*;
    for (0..n) |i| {
        const now = p.*;
        sum = sum * 10 + now.id + last.big[1];
        last = p.*;
        p.id += 1;
        p.big[1] = i;
        sum += last.id;
    }
    return sum;
}

test "store later in the body of a loop" {
    var a = item(1);
    // 1 + 6 + 1, then 2 + 6 + 2, then 3 + 0 + 3
    try expectEqual((8 * 10 + 10) * 10 + 6, storeLaterInLoop(&a, 3));
}

noinline fn swapFields(p: *Item, q: *Item) void {
    const a = p.*;
    const b = q.*;
    p.pos = b.pos;
    q.pos = a.pos;
    p.tag = b.tag;
    q.tag = a.tag;
}

test "swap fields of two loaded values" {
    var a = item(1);
    var b = item(10);
    swapFields(&a, &b);
    try expectEqual(10, a.pos.x);
    try expectEqual(1, b.pos.x);
    try expectEqual(13, a.tag);
    try expectEqual(4, b.tag);
    swapFields(&a, &a);
    try expectEqual(13, a.tag);
}

noinline fn unions(p: *Shape, q: *Shape) f32 {
    const old = p.*;
    q.* = .{ .id = 9 };
    return switch (old) {
        .none => -1,
        .circle => |v| v.y,
        .box => |b| b.a.x * 10 + b.b.z,
        .id => |i| @floatFromInt(i),
    };
}

test "union replaced before its payload is used" {
    var a: Shape = .{ .circle = .{ .x = 1, .y = 2, .z = 3 } };
    try expectEqual(2, unions(&a, &a));
    try expectEqual(9, unions(&a, &a));
    a = .{ .box = .{ .a = .{ .x = 4, .y = 5, .z = 6 }, .b = .{ .x = 7, .y = 8, .z = 9 } } };
    try expectEqual(49, unions(&a, &a));
    a = .none;
    try expectEqual(-1, unions(&a, &a));
}

noinline fn unionInItself(p: *Shape) void {
    switch (p.*) {
        .box => |b| p.* = .{ .circle = b.b },
        .circle => |v| p.* = .{ .box = .{ .a = v, .b = v } },
        else => {},
    }
}

test "union built from its own payload" {
    var a: Shape = .{ .box = .{ .a = .{ .x = 4, .y = 5, .z = 6 }, .b = .{ .x = 7, .y = 8, .z = 9 } } };
    unionInItself(&a);
    try expectEqual(8, a.circle.y);
    unionInItself(&a);
    try expectEqual(7, a.box.b.x);
    try expectEqual(9, a.box.a.z);
}

noinline fn errors(p: *Failure!Item, next: Failure!Item) Failure!u32 {
    const old = p.*;
    p.* = next;
    const v = try old;
    return v.id + v.tag.?;
}

test "error union replaced before it is unwrapped" {
    var a: Failure!Item = item(3);
    try expectEqual(9, try errors(&a, error.Worse));
    try std.testing.expectError(error.Worse, errors(&a, item(5)));
    try expectEqual(13, try errors(&a, error.Bad));
}

noinline fn runtimeIndex(p: *Item, i: usize, j: usize) u64 {
    const old = p.*;
    p.big[j] = 1;
    p.name[j] = 2;
    return old.big[i] * 100 + old.name[i];
}

test "array element at a runtime index after a store" {
    var a = item(3);
    try expectEqual(807, runtimeIndex(&a, 2, 2));
    try expectEqual(102, runtimeIndex(&a, 2, 3));
}

noinline fn indexChanges(p: *Item) u64 {
    const old = p.*;
    p.id += 1;
    p.big[p.id] = 99;
    return old.big[p.id];
}

test "array index computed after the load" {
    var a = item(3);
    a.big = .{ 0, 1, 2, 3, 4, 5 };
    try expectEqual(4, indexChanges(&a));
    try expectEqual(5, indexChanges(&a));
}

const Node = struct { next: ?*Node, data: Item };

noinline fn follow(first: *Node) u32 {
    var node = first;
    var sum: u32 = 0;
    while (true) {
        const n = node.*;
        node.data.id = 0;
        node.next = null;
        sum = sum * 10 + n.data.id;
        node = n.next orelse return sum;
    }
}

test "list whose links are cleared before they are followed" {
    var c: Node = .{ .next = null, .data = item(3) };
    var b: Node = .{ .next = &c, .data = item(2) };
    var a: Node = .{ .next = &b, .data = item(1) };
    try expectEqual(123, follow(&a));
    try expectEqual(0, follow(&a));
}

noinline fn volatileParts(p: *volatile Item) u64 {
    const v = p.*;
    return v.id + v.big[0];
}

noinline fn atomics(p: *Item) u32 {
    const old = p.*;
    const before = @atomicRmw(u32, &p.id, .Add, 5, .seq_cst);
    return old.id * 100 + before * 10 + @atomicLoad(u32, &p.id, .seq_cst);
}

test "volatile and atomic accesses" {
    var a = item(3);
    try expectEqual(3 + 8, volatileParts(&a));
    try expectEqual(300 + 30 + 8, atomics(&a));
}

noinline fn assemblyWrites(p: *Item) u32 {
    const old = p.*;
    if (builtin.cpu.arch == .x86_64) asm volatile ("movl $77, (%[p])"
        :
        : [p] "r" (&p.id),
        : .{ .memory = true }) else p.id = 77;
    return old.id * 100 + p.id;
}

test "inline assembly that writes between load and use" {
    var a = item(3);
    try expectEqual(377, assemblyWrites(&a));
}

noinline fn uninitialized(set: bool) u32 {
    var v: Item = undefined;
    v.id = 4;
    if (set) v.tag = 5;
    const copy = v;
    v.id = 6;
    return copy.id * 10 + if (set) @as(u32, copy.tag.?) else 0;
}

test "value with undefined parts" {
    try expectEqual(40, uninitialized(false));
    try expectEqual(45, uninitialized(true));
}

const Bits = packed struct(u64) { a: u5, b: u27, c: bool, d: u31 };

noinline fn packedParts(p: *Bits, q: *align(1:5:8) u27) u64 {
    const old = p.*;
    q.* = 1;
    return @as(u64, old.b) * 10 + old.a + p.b;
}

test "packed struct changed through a bit pointer" {
    var v: Bits = .{ .a = 3, .b = 20, .c = true, .d = 9 };
    try expectEqual(200 + 3 + 1, packedParts(&v, @ptrCast(&v.b)));
}

noinline fn passedOn(p: *Item) u32 {
    const old = p.*;
    const pos = old.pos;
    const tag = old.tag;
    p.* = item(60);
    return take(pos, tag) + take(p.pos, p.tag) * 1000;
}
noinline fn take(pos: Vec, tag: ?u16) u32 {
    return @as(u32, @intFromFloat(pos.x + pos.y + pos.z)) + tag.?;
}

test "parts of a value passed to a call" {
    var a = item(3);
    try expectEqual((60 + 61 + 62 + 63) * 1000 + 3 + 4 + 5 + 6, passedOn(&a));
}

noinline fn temporary(x: u32, y: u32) u32 {
    const items = [_]Item{ item(x), item(y) };
    var sum: u32 = 0;
    for (items, 0..) |it, i| {
        if (i == 0) global = it;
        sum = sum * 100 + it.id + global.id;
    }
    return sum;
}

test "elements of a temporary array" {
    try expectEqual(604 + 0, temporary(3, 1));
}

const Big = struct {
    a: u64,
    b: u32,
    c: u8,
    d: [3]u64,
    e: f64,
    f: Inner,

    const Inner = struct { x: u32, y: u64 };

    fn init(n: u32) Big {
        return .{ .a = n, .b = n + 1, .c = @truncate(n + 2), .d = .{ n, n + 3, n + 4 }, .e = @floatFromInt(n + 5), .f = .{ .x = n + 6, .y = n + 7 } };
    }
};

noinline fn loadBeforeLoop(items: []Big, n: u32) u64 {
    const first = items[0];
    var sum: u64 = 0;
    for (0..n) |i| {
        sum = sum *% 3 +% first.b +% first.d[i % 3];
        items[0].b +%= 5;
        items[0].d[i % 3] +%= 9;
    }
    return sum;
}

noinline fn loadInLoop(items: []Big, n: u32) u64 {
    var previous: u64 = 0;
    var sum: u64 = 0;
    var i: usize = 0;
    while (i < n) {
        const v = items[i % items.len];
        items[i % items.len] = .init(@intCast(i));
        i += 1;
        items[i % items.len].b += 1;
        sum = sum *% 7 +% v.b +% previous;
        if (v.b & 1 == 0) continue;
        previous = v.a;
    }
    return sum;
}

test "fields of loads before and in loops that change the memory" {
    const expected = comptime expected: {
        var a = [_]Big{ .init(1), .init(2), .init(3) };
        const before = loadBeforeLoop(&a, 7);
        break :expected .{ before, loadInLoop(&a, 11) };
    };
    var a = [_]Big{ .init(1), .init(2), .init(3) };
    try expectEqual(expected[0], loadBeforeLoop(&a, 7));
    try expectEqual(expected[1], loadInLoop(&a, 11));
}

const Padded = extern struct { a: u8, b: u32, c: u8, d: u64, e: u16 };

noinline fn copyAndField(dest: *Padded, src: *Padded) u64 {
    const v = src.*;
    src.d = 1;
    src.a = 2;
    dest.* = v;
    return v.d + v.a;
}

noinline fn copyInBranch(dest: *Padded, src: *Padded, copy: bool) u64 {
    const v = src.*;
    src.* = .{ .a = 0, .b = 0, .c = 0, .d = 0, .e = 0 };
    if (copy) dest.* = v;
    return v.b;
}

test "values that are also copied keep all fields" {
    const start: Padded = .{ .a = 3, .b = 4, .c = 5, .d = 6, .e = 7 };
    var src = start;
    var dest: Padded = .{ .a = 0, .b = 0, .c = 0, .d = 0, .e = 0 };
    try expectEqual(9, copyAndField(&dest, &src));
    try expectEqual(start, dest);
    src = start;
    dest.c = 100;
    try expectEqual(4, copyInBranch(&dest, &src, false));
    try expectEqual(100, dest.c);
    src = start;
    try expectEqual(4, copyInBranch(&dest, &src, true));
    try expectEqual(start, dest);
}

noinline fn takeWhole(v: Padded) u64 {
    return v.a + v.b + v.c + v.d + v.e;
}

noinline fn passAndField(src: *Padded) u64 {
    const v = src.*;
    src.d = 1000;
    return takeWhole(v) * 100 + v.d;
}

noinline fn returnWhole(src: *Padded, seen: *u64) Padded {
    const v = src.*;
    seen.* = v.b;
    src.b = 1;
    return v;
}

test "values that are also passed or returned keep all fields" {
    var src: Padded = .{ .a = 3, .b = 4, .c = 5, .d = 6, .e = 7 };
    try expectEqual(2506, passAndField(&src));
    var seen: u64 = 0;
    const result = returnWhole(&src, &seen);
    try expectEqual(Padded{ .a = 3, .b = 4, .c = 5, .d = 1000, .e = 7 }, result);
    try expectEqual(4, seen);
}

const TagFirst = union(enum(u64)) { a: [3]u32, b: u8 = 0xffff_ffff_ffff, c: u16 };

noinline fn onlyTag(items: []TagFirst) u64 {
    var sum: u64 = 0;
    for (items) |*p| {
        const v = p.*;
        p.* = .{ .a = .{ 1, 2, 3 } };
        sum = sum *% 5 +% @backingInt(v);
    }
    return sum;
}

test "tag of a union with a large tag type" {
    var items = [_]TagFirst{ .{ .b = 3 }, .{ .a = .{ 9, 9, 9 } }, .{ .c = 4 } };
    const b: u64 = @backingInt(TagFirst.b);
    try expectEqual((b *% 5 +% @backingInt(TagFirst.a)) *% 5 +% @backingInt(TagFirst.c), onlyTag(&items));
}

const TwoWords = packed struct(u128) { a: u3, b: u61, c: i7, d: bool, e: u56 };
const WithBits = struct { x: u64, bits: TwoWords, small: packed struct(u16) { p: u5, q: u11 }, z: bool };

noinline fn packedFields(p: *TwoWords, q: *WithBits) [6]i64 {
    const v = p.*;
    const w = q.*;
    p.* = @bitCast(@as(u128, 0));
    q.bits = @bitCast(~@as(u128, 0));
    q.small = .{ .p = 1, .q = 2 };
    return .{ v.a, v.c, @intFromBool(v.d), w.bits.c, w.small.q, @intCast(w.bits.e) };
}

test "fields of packed structs that are overwritten" {
    var bits: TwoWords = .{ .a = 5, .b = 1 << 60, .c = -3, .d = true, .e = 12345 };
    var with: WithBits = .{ .x = 1, .bits = .{ .a = 1, .b = 2, .c = -64, .d = false, .e = 54321 }, .small = .{ .p = 31, .q = 2047 }, .z = true };
    try expectEqual([6]i64{ 5, -3, 1, -64, 2047, 54321 }, packedFields(&bits, &with));
}

noinline fn unaligned(p: *align(1) Big) [3]u64 {
    const v = p.*;
    p.a = 0;
    p.d[2] = 0;
    return .{ v.a, v.d[2], @trunc(v.e) };
}

const LowField = struct { x: u8, v: @Vector(4, f32) align(4), w: @Vector(4, u32) align(1), y: u64 };

noinline fn lowFields(p: *LowField) [2]f32 {
    const v = p.*;
    p.v = @splat(0);
    p.w = @splat(0);
    const w: @Vector(4, f32) = @floatFromInt(v.w);
    return .{ @reduce(.Add, v.v), @reduce(.Add, w) };
}

test "fields with less than the natural alignment" {
    var bytes: [@sizeOf(Big) + 8]u8 align(8) = undefined;
    inline for (.{ 0, 1, 3, 4 }) |offset| {
        const p: *align(1) Big = @ptrCast(bytes[offset..][0..@sizeOf(Big)]);
        p.* = .init(70);
        try expectEqual([3]u64{ 70, 74, 75 }, unaligned(p));
    }
    var items: [3]LowField = @splat(.{ .x = 1, .v = .{ 1, 2, 3, 4 }, .w = .{ 5, 6, 7, 8 }, .y = 2 });
    for (&items) |*p| try expectEqual([2]f32{ 10, 26 }, lowFields(p));
}

const Method = struct {
    items: []const u32,
    base: u64,
    extra: [4]u64,

    fn sum(m: *const Method) u64 {
        var s = m.base;
        for (m.items) |x| s += x;
        return s + m.extra[1];
    }
};

noinline fn throughLocal(p: *Method) u64 {
    const copy = p.*;
    const again = copy;
    p.* = .{ .items = &.{}, .base = 0, .extra = @splat(0) };
    return again.sum() * 10 + copy.items.len;
}

test "fields read through a copy of a copy" {
    var m: Method = .{ .items = &.{ 1, 2, 3 }, .base = 10, .extra = .{ 0, 100, 0, 0 } };
    try expectEqual(1163, throughLocal(&m));
    try expectEqual(0, m.base);
}

const Choice = union(enum(u32)) { small: u8, vector: @Vector(4, u32), words: [3]u64 };

noinline fn unalignedUnion(p: *align(1) Choice) u64 {
    const v = p.*;
    p.* = .{ .words = @splat(1) };
    return switch (v) {
        .small => |x| x,
        .vector => |x| @reduce(.Add, x),
        .words => |x| x[2],
    };
}

test "tag and payload of a union with less than the natural alignment" {
    var bytes: [@sizeOf(Choice) + 16]u8 align(16) = undefined;
    inline for (.{ 0, 1, 2, 7, 8 }) |offset| {
        const p: *align(1) Choice = @ptrCast(bytes[offset..][0..@sizeOf(Choice)]);
        p.* = .{ .small = 200 };
        try expectEqual(200, unalignedUnion(p));
        p.* = .{ .vector = .{ 1, 2, 3, 4 } };
        try expectEqual(10, unalignedUnion(p));
        try expectEqual(1, unalignedUnion(p));
    }
}

noinline fn mix(a: u64, b: u64) u64 {
    return a *% 31 +% b;
}

noinline fn manyParts(p: *[8]Big) u64 {
    const v0 = p[0];
    const v1 = p[1];
    const v2 = p[2];
    const v3 = p[3];
    const v4 = p[4];
    const v5 = p[5];
    for (p) |*x| x.* = .init(0);
    var s = mix(v0.a, v1.b);
    s = mix(s, v2.c);
    if (s % 2 == 0) s = mix(s, v3.f.y);
    s = mix(s, v4.a) + v5.b;
    return mix(s, v0.b) + v1.a + v2.d[1] + v3.b + v4.f.x + @as(u64, @trunc(v5.e));
}

test "more parts than registers across calls" {
    const init = comptime init: {
        var a: [8]Big = undefined;
        for (&a, 0..) |*x, i| x.* = .init(100 * i + 7);
        break :init a;
    };
    const expected = comptime expected: {
        var a = init;
        break :expected manyParts(&a);
    };
    var a = init;
    try expectEqual(expected, manyParts(&a));
}
