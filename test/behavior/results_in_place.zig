//! Large results that a function makes when it returns. A backend may build them in the memory that the caller has for
//! the result, but only if neither the function nor anybody else can see them there too early.

const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectError = std.testing.expectError;

const Part = struct { a: u64, b: u64, c: u64, d: u8 };
const Big = struct { x: u64, first: Part, list: [3]Part, y: u32, second: Part };
const Choice = union(enum) { part: Part, big: Big, small: u8 };

fn part(n: u64) Part {
    return Part{ .a = n, .b = n + 1, .c = n + 2, .d = @truncate(n + 3) };
}
fn big(n: u64) Big {
    return Big{ .x = n, .first = part(n + 10), .list = .{ part(n + 20), part(n + 30), part(n + 40) }, .y = @truncate(n + 5), .second = part(n + 50) };
}
noinline fn opaquePart(n: u64) Part {
    return part(n);
}
noinline fn hide(p: *const anyopaque) void {
    std.mem.doNotOptimizeAway(p);
}

/// Every field of the result comes from another field of the memory that the result goes to next.
noinline fn swapped(p: *const Big) Big {
    return Big{
        .x = p.y,
        .first = p.second,
        .list = .{ p.list[2], p.first, .{ .a = p.list[0].c, .b = p.list[0].a, .c = p.x, .d = p.list[1].d } },
        .y = @truncate(p.x),
        .second = .{ .a = p.first.b, .b = p.first.a, .c = p.list[2].b, .d = p.second.d },
    };
}
noinline fn swappedValue(b: Big, p: *Big) Big {
    p.first = part(900);
    return Big{ .x = p.first.a, .first = b.second, .list = .{ b.list[1], p.first, b.first }, .y = b.y, .second = p.list[0] };
}
noinline fn opaqueBig(n: u64) Big {
    return big(n);
}
noinline fn turned(b: Big) Big {
    return Big{ .x = b.y, .first = b.second, .list = .{ b.list[2], b.first, b.list[1] }, .y = @truncate(b.x), .second = b.first };
}
const swapped_big: Big = .{
    .x = 6,
    .first = part(51),
    .list = .{ part(41), part(11), .{ .a = 23, .b = 21, .c = 1, .d = 34 } },
    .y = 1,
    .second = .{ .a = 12, .b = 11, .c = 42, .d = 54 },
};

var global: Big = undefined;

test "an argument that nothing uses after the call" {
    // The caller passes its address, and it must not be the memory for the result, although both have the same type.
    var n: u64 = 1;
    hide(@ptrCast(&n));
    const once = Big{ .x = 6, .first = part(51), .list = .{ part(41), part(11), part(31) }, .y = 1, .second = part(11) };
    try expectEqual(once, turned(opaqueBig(n)));
    try expectEqual(Big{ .x = 1, .first = part(11), .list = .{ part(31), part(51), part(11) }, .y = 6, .second = part(51) }, turned(turned(opaqueBig(n))));
}

test "the result goes to memory that the function reads" {
    var local = big(1);
    local = swapped(&local);
    try expectEqual(swapped_big, local);

    global = big(1);
    global = swapped(&global);
    try expectEqual(swapped_big, global);

    var array: [2]Big = .{ big(1), big(1) };
    const pointer = &array[1];
    hide(@ptrCast(&pointer));
    pointer.* = swapped(pointer);
    try expectEqual(swapped_big, array[1]);

    var outer: struct { n: u64, o: ?Big } = .{ .n = 7, .o = big(1) };
    outer.o = swapped(&outer.o.?);
    try expectEqual(swapped_big, outer.o.?);
    outer.o.? = swapped(&outer.o.?);
    try expectEqual(1, outer.o.?.x);

    var both = big(1);
    both = swappedValue(both, &both);
    try expectEqual(Big{ .x = 900, .first = part(51), .list = .{ part(31), part(900), part(11) }, .y = 6, .second = part(21) }, both);

    var function: *const fn (*const Big) Big = &swapped;
    hide(@ptrCast(&function));
    local = big(1);
    local = function(&local);
    try expectEqual(swapped_big, local);
    local = big(1);
    local = @call(.never_inline, swapped, .{&local});
    try expectEqual(swapped_big, local);
}

noinline fn passOn(p: *Big) Big {
    return swapped(p);
}
noinline fn setGlobal() Big {
    // The caller stores the result there. Until then the old value is visible.
    const old = global.x;
    const result = Big{ .x = global.x + 1, .first = part(global.first.a), .list = @splat(part(3)), .y = 0, .second = global.second };
    global.x = 1000;
    hide(@ptrCast(&global));
    if (global.x != 1000 or old != 1 or global.first.a != 11) return big(0);
    return result;
}

test "a call between the parts and the return" {
    var b = big(1);
    b = passOn(&b);
    try expectEqual(swapped_big, b);
    global = big(1);
    global = setGlobal();
    try expectEqual(Big{ .x = 2, .first = part(11), .list = @splat(part(3)), .y = 0, .second = part(51) }, global);
}

noinline fn severalReturns(n: u64) Big {
    const early = Big{ .x = n, .first = part(n + 1), .list = @splat(part(n)), .y = 1, .second = part(n + 2) };
    if (n == 0) return early;
    if (n == 1) return Big{ .x = 100, .first = part(200), .list = .{ part(1), part(2), part(3) }, .y = 2, .second = part(300) };
    const late = Big{ .x = n + 5, .first = part(n + 6), .list = @splat(part(n + 7)), .y = 3, .second = part(n + 8) };
    if (n == 2) return late;
    if (n == 3) return early;
    return if (n & 1 == 0) late else early;
}

test "several results of which one is returned" {
    try expectEqual(Big{ .x = 0, .first = part(1), .list = @splat(part(0)), .y = 1, .second = part(2) }, severalReturns(0));
    try expectEqual(Big{ .x = 100, .first = part(200), .list = .{ part(1), part(2), part(3) }, .y = 2, .second = part(300) }, severalReturns(1));
    try expectEqual(Big{ .x = 7, .first = part(8), .list = @splat(part(9)), .y = 3, .second = part(10) }, severalReturns(2));
    try expectEqual(Big{ .x = 3, .first = part(4), .list = @splat(part(3)), .y = 1, .second = part(5) }, severalReturns(3));
    try expectEqual(Big{ .x = 9, .first = part(10), .list = @splat(part(11)), .y = 3, .second = part(12) }, severalReturns(4));
    try expectEqual(Big{ .x = 5, .first = part(6), .list = @splat(part(5)), .y = 1, .second = part(7) }, severalReturns(5));
}

noinline fn inLoop(values: []const u64, limit: u64) ?Big {
    var sum: u64 = 0;
    const none = Big{ .x = values[0], .first = part(1), .list = @splat(part(2)), .y = 0, .second = part(3) };
    for (values) |v| {
        const next = Big{ .x = v, .first = part(sum), .list = @splat(part(v)), .y = 9, .second = opaquePart(v) };
        sum += v;
        if (sum > limit) return next;
        if (v == 0) return null;
    }
    return none;
}

test "results that start in a loop" {
    const values = [_]u64{ 5, 6, 7, 0 };
    try expectEqual(Big{ .x = 7, .first = part(11), .list = @splat(part(7)), .y = 9, .second = part(7) }, inLoop(&values, 11).?);
    try expectEqual(Big{ .x = 5, .first = part(1), .list = @splat(part(2)), .y = 0, .second = part(3) }, inLoop(values[0..3], 100).?);
    try expectEqual(null, inLoop(&values, 100));
}

// Other tests look at the order of the names in error sets, which is the order in which the compiler sees them first.
const Error = error{ NoFirstPart, NoSecondPart };
var log: [4]u64 = @splat(0);

noinline fn fails(n: u64) Error!u64 {
    return if (n == 1) error.NoFirstPart else n + 1;
}
noinline fn withErrors(p: *Big, n: u64) Error!Big {
    log[0] = 0;
    errdefer log[0] = p.first.a + p.second.a;
    defer log[1] = p.x;
    const first = part(p.first.a);
    // `p` is where the caller puts the result.
    const result = Big{ .x = try fails(n), .first = first, .list = .{ p.second, part(try fails(n + 1)), p.first }, .y = 4, .second = part(try fails(n -% 1)) };
    p.first.a += 1;
    if (try fails(n) == 9) return error.NoSecondPart;
    return result;
}

test "errors after a part of the result is made" {
    var b = big(1);
    b = try withErrors(&b, 5);
    try expectEqual(Big{ .x = 6, .first = part(11), .list = .{ part(51), part(7), part(11) }, .y = 4, .second = part(5) }, b);
    try expectEqual([2]u64{ 0, 1 }, log[0..2].*);
    b = big(1);
    for ([_]u64{ 1, 0, 2, 8 }, [_]Error{ error.NoFirstPart, error.NoFirstPart, error.NoFirstPart, error.NoSecondPart }, [_]u64{ 62, 62, 62, 63 }) |n, err, sum| {
        try expectError(err, withErrors(&b, n));
        try expectEqual(sum, log[0]);
    }
    b = withErrors(&b, 8) catch b;
    try expectEqual(13, b.first.a);
    try expectEqual(51, b.second.a);
}

noinline fn readBack(n: u64, out: *u64) Big {
    const inner = part(n);
    const result = Big{ .x = n, .first = inner, .list = .{ inner, part(n + 1), inner }, .y = 0, .second = part(n + 2) };
    out.* = result.first.b + result.list[1].a + result.second.c;
    const other = result;
    hide(@ptrCast(&other));
    out.* += other.list[2].c;
    return result;
}
const Self = struct {
    values: [4]u64,
    pointer: ?*const Self,
    other: *const [4]u64,

    noinline fn init(n: u64, previous: *const Self) Self {
        return Self{ .values = .{ n, n + 1, previous.values[3], previous.values[0] }, .pointer = previous, .other = &previous.values };
    }
};

test "a result that is read before the return" {
    var out: u64 = 0;
    const result = readBack(7, &out);
    try expectEqual(8 + 8 + 11 + 9, out);
    try expectEqual(Big{ .x = 7, .first = part(7), .list = .{ part(7), part(8), part(7) }, .y = 0, .second = part(9) }, result);

    var s: Self = .{ .values = .{ 1, 2, 3, 4 }, .pointer = null, .other = undefined };
    s = .init(10, &s);
    try expectEqual([4]u64{ 10, 11, 4, 1 }, s.values);
    try expect(s.pointer == &s and s.other == &s.values);
    s = .init(20, &s);
    try expectEqual([4]u64{ 20, 21, 1, 10 }, s.values);
}

fn Wrapped(comptime T: type) type {
    return Error!?T;
}
noinline fn wrapped(n: u64) Wrapped(Choice) {
    if (n == 0) return error.NoSecondPart;
    if (n == 1) return null;
    if (n == 2) return Choice{ .small = 9 };
    if (n == 3) return Choice{ .part = .{ .a = n, .b = 1, .c = 2, .d = 3 } };
    return Choice{ .big = .{ .x = n, .first = .{ .a = n + 1, .b = n, .c = 7, .d = 8 }, .list = @splat(part(n)), .y = 3, .second = opaquePart(n) } };
}
const Odd = struct { a: u7, u: union { one: [5]u64, two: Part }, o: ?[3]u33, e: Error![4]u24, t: struct { u8, Part } };
noinline fn odd(n: u64) Odd {
    return Odd{
        .a = @truncate(n),
        .u = .{ .two = .{ .a = n, .b = 2, .c = 3, .d = 4 } },
        .o = .{ @truncate(n), 5, 6 },
        .e = .{ 1, 2, 3, @truncate(n) },
        .t = .{ 1, .{ .a = n, .b = 4, .c = 5, .d = 6 } },
    };
}
noinline fn partlyUndefined(n: u64) Big {
    return Big{ .x = n, .first = undefined, .list = .{ part(n), undefined, part(n + 1) }, .y = undefined, .second = .{ .a = n, .b = undefined, .c = 3, .d = 4 } };
}

test "optionals, error unions and unions around a result" {
    try expectError(error.NoSecondPart, wrapped(0));
    try expectEqual(null, try wrapped(1));
    try expectEqual(9, (try wrapped(2)).?.small);
    try expectEqual(Part{ .a = 3, .b = 1, .c = 2, .d = 3 }, (try wrapped(3)).?.part);
    try expectEqual(Big{ .x = 4, .first = .{ .a = 5, .b = 4, .c = 7, .d = 8 }, .list = @splat(part(4)), .y = 3, .second = part(4) }, (try wrapped(4)).?.big);
    const o = odd(300);
    try expectEqual(300 % 128, o.a);
    try expectEqual(Part{ .a = 300, .b = 2, .c = 3, .d = 4 }, o.u.two);
    try expectEqual([3]u33{ 300, 5, 6 }, o.o.?);
    try expectEqual([4]u24{ 1, 2, 3, 300 }, try o.e);
    try expectEqual(1, o.t[0]);
    try expectEqual(Part{ .a = 300, .b = 4, .c = 5, .d = 6 }, o.t[1]);
    const u = partlyUndefined(6);
    try expectEqual(6, u.x);
    try expectEqual([2]Part{ part(6), part(7) }, [2]Part{ u.list[0], u.list[2] });
    try expectEqual([3]u64{ 6, 3, 4 }, [3]u64{ u.second.a, u.second.c, u.second.d });
}

noinline fn recursive(n: u64, previous: *const Big) Big {
    if (n == 0) return Big{ .x = previous.x, .first = previous.second, .list = @splat(previous.first), .y = 0, .second = part(1) };
    const inner = Big{ .x = n + previous.x, .first = part(n), .list = previous.list, .y = 1, .second = previous.first };
    const below = recursive(n - 1, &inner);
    return Big{ .x = below.x + inner.x, .first = below.first, .list = .{ inner.first, below.list[1], previous.second }, .y = below.y + 1, .second = inner.second };
}

test "recursive results" {
    var b = big(1);
    b = recursive(3, &b);
    try expectEqual(7 + 7 + 6 + 4, b.x);
    try expectEqual(part(2), b.first);
    try expectEqual([3]Part{ part(3), part(1), part(51) }, b.list);
    try expectEqual(3, b.y);
    try expectEqual(part(11), b.second);
}

const CPart = extern struct { a: [3]u64, b: f64 };
const CBig = extern struct { p: CPart, q: [2]CPart, r: u8 };
fn cSwapped(p: *const CBig, n: u8) callconv(.c) CBig {
    return CBig{ .p = p.q[1], .q = .{ .{ .a = p.p.a, .b = p.q[0].b }, p.p }, .r = p.r + n };
}
fn winSwapped(p: *const CBig, n: u8) callconv(if (builtin.cpu.arch == .x86_64) .{ .x86_64_win = .{} } else .c) CBig {
    return CBig{ .p = p.q[1], .q = .{ .{ .a = p.p.a, .b = p.q[0].b }, p.p }, .r = p.r + n };
}

test "results with the conventions of C" {
    const one: CPart = .{ .a = .{ 1, 2, 3 }, .b = 0.5 };
    const two: CPart = .{ .a = .{ 4, 5, 6 }, .b = 1.5 };
    const three: CPart = .{ .a = .{ 7, 8, 9 }, .b = 2.5 };
    inline for (.{ &cSwapped, &winSwapped }) |f| {
        var function = f;
        hide(@ptrCast(&function));
        inline for (.{ f, function }) |g| {
            var c: CBig = .{ .p = one, .q = .{ two, three }, .r = 1 };
            c = g(&c, 2);
            try expectEqual([3]u64{ 7, 8, 9 }, c.p.a);
            try expectEqual(2.5, c.p.b);
            try expectEqual([3]u64{ 1, 2, 3 }, c.q[0].a);
            try expectEqual(1.5, c.q[0].b);
            try expectEqual([3]u64{ 1, 2, 3 }, c.q[1].a);
            try expectEqual(0.5, c.q[1].b);
            try expectEqual(3, c.r);
        }
    }
}

noinline fn conditional(n: u64, b: *const Big) [3]?Part {
    return [3]?Part{
        if (n & 1 != 0) null else .{ .a = b.x, .b = n, .c = 1, .d = 2 },
        if (n & 2 != 0) b.first else null,
        switch (n) {
            0 => null,
            1, 2 => opaquePart(n),
            else => b.list[1],
        },
    };
}

test "parts that depend on conditions" {
    const b = big(1);
    try expectEqual([3]?Part{ .{ .a = 1, .b = 0, .c = 1, .d = 2 }, null, null }, conditional(0, &b));
    try expectEqual([3]?Part{ null, null, part(1) }, conditional(1, &b));
    try expectEqual([3]?Part{ .{ .a = 1, .b = 2, .c = 1, .d = 2 }, part(11), part(2) }, conditional(2, &b));
    try expectEqual([3]?Part{ null, part(11), part(31) }, conditional(3, &b));
}

const Uneven = extern struct { a: [7]u16 };
const Small = extern struct { a: [5]u8 };
const Neighbors = extern struct { head: Uneven, inner: extern struct { a: [9]u16 }, small: Small, more: extern struct { a: [19]u8 }, tail: Uneven };

noinline fn uneven(n: u16) Uneven {
    return Uneven{ .a = .{ n, n + 1, n + 2, n + 3, n + 4, n + 5, n + 6 } };
}
noinline fn small(n: u8) Small {
    return Small{ .a = .{ n, n + 1, n + 2, n + 3, n + 4 } };
}
const neighbors_cc: std.builtin.CallingConvention = if (builtin.cpu.arch == .x86_64) .{ .x86_64_sysv = .{} } else .c;
noinline fn neighbors(n: u8) callconv(neighbors_cc) Neighbors {
    // These come from registers. `inner` and `more` are already in the result when they are stored before them.
    const head = uneven(n);
    const tail = uneven(n + 10);
    const s = small(n + 20);
    return Neighbors{
        .head = head,
        .inner = .{ .a = .{ n, 101, 102, 103, 104, 105, 106, 107, n } },
        .small = s,
        .more = .{ .a = .{ n, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, n } },
        .tail = tail,
    };
}

test "parts from registers write nothing beside them" {
    var guarded: struct { before: [16]u8, n: Neighbors, after: [16]u8 } = .{ .before = @splat(7), .n = undefined, .after = @splat(9) };
    hide(@ptrCast(&guarded));
    if (builtin.cpu.arch == .x86_64) {
        // The address of the result is the first argument. So it can go directly between the guards.
        var at: *const fn (*Neighbors, u8) callconv(neighbors_cc) void = @ptrCast(&neighbors);
        hide(@ptrCast(&at));
        at(&guarded.n, 1);
    } else guarded.n = neighbors(1);
    try expectEqual([7]u16{ 1, 2, 3, 4, 5, 6, 7 }, guarded.n.head.a);
    try expectEqual([9]u16{ 1, 101, 102, 103, 104, 105, 106, 107, 1 }, guarded.n.inner.a);
    try expectEqual([5]u8{ 21, 22, 23, 24, 25 }, guarded.n.small.a);
    try expectEqual([19]u8{ 1, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 1 }, guarded.n.more.a);
    try expectEqual([7]u16{ 11, 12, 13, 14, 15, 16, 17 }, guarded.n.tail.a);
    try expectEqual([16]u8{ 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7, 7 }, guarded.before);
    try expectEqual([16]u8{ 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9, 9 }, guarded.after);
}

test "a result needs no copy" {
    if (builtin.zig_backend != .stage2_x86_64 or builtin.mode == .debug) return error.SkipZigTest;
    const Huge = struct { size: usize, parts: ?[24]?Part };
    const S = struct {
        noinline fn depth() usize {
            return @frameAddress();
        }
        noinline fn make(n: u64) Error!Huge {
            if (n == 0) return error.NoFirstPart;
            const size = @frameAddress() - depth();
            const a = Part{ .a = n, .b = 1, .c = 2, .d = 3 };
            const b = Part{ .a = n + 1, .b = 4, .c = 5, .d = 6 };
            return Huge{ .size = size, .parts = .{
                a, null, null, b, null, null, null, null, a, null, null, null,
                b, null, null, a, null, null, null, null, b, null, null, a,
            } };
        }
    };
    const huge = try S.make(5);
    for (huge.parts.?, 0..) |p, i| switch (i) {
        0, 8, 15, 23 => try expectEqual(Part{ .a = 5, .b = 1, .c = 2, .d = 3 }, p.?),
        3, 12, 20 => try expectEqual(Part{ .a = 6, .b = 4, .c = 5, .d = 6 }, p.?),
        else => try expectEqual(null, p),
    };
    try expect(huge.size < 512);
}
