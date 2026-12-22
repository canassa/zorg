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
