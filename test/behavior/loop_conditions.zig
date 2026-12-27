//! Loops whose condition can also be tested behind the body.

const builtin = @import("builtin");
const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

var limit: u32 = 0;
var table: [16]u32 = undefined;
var calls: u32 = 0;

noinline fn countToLimit() u32 {
    var count: u32 = 0;
    // The condition reads a variable that the body changes.
    while (count < limit) {
        count += 1;
        if (count == 5) limit -= 2;
    }
    return count;
}

noinline fn untilZero(start: usize) usize {
    var index = start;
    while (table[index] != 0) index += 1;
    return index;
}

test "conditions that read variables" {
    for ([_]u32{ 0, 1, 4, 5, 6, 7, 8, 20 }, [_]u32{ 0, 1, 4, 5, 5, 5, 6, 18 }) |start, expected| {
        limit = start;
        try expectEqual(expected, countToLimit());
    }
    table = @splat(1);
    table[0] = 0;
    table[9] = 0;
    table[15] = 0;
    for ([_]usize{ 0, 1, 9, 10, 15 }, [_]usize{ 0, 9, 9, 15, 15 }) |start, expected| try expectEqual(expected, untilZero(start));
}

noinline fn sumEven(items: []const u32) u32 {
    var sum: u32 = 0;
    var index: usize = 0;
    while (index < items.len) : (index += 1) {
        if (items[index] & 1 != 0) continue;
        if (items[index] == 6) continue;
        sum += items[index];
    }
    return sum;
}

noinline fn sumUntil(items: []const u32, end: u32) u32 {
    var sum: u32 = 0;
    for (items, 0..) |item, index| {
        if (item == end) break;
        sum += item * @as(u32, @intCast(index));
    } else sum += 1000;
    return sum;
}

test "loops with several ways back and out" {
    const items = [_]u32{ 1, 2, 3, 4, 6, 8, 9, 10 };
    try expectEqual(24, sumEven(&items));
    try expectEqual(0, sumEven(items[0..1]));
    try expectEqual(0, sumEven(items[0..0]));
    try expectEqual(2 + 6 + 12, sumUntil(&items, 6));
    try expectEqual(1000, sumUntil(items[0..0], 6));
    try expectEqual(1000 + 2, sumUntil(items[0..2], 6));
}

noinline fn countPairs(rows: []const []const u8) usize {
    var count: usize = 0;
    for (rows) |row| {
        // The outer body starts with the condition of the inner loop.
        for (row) |item| count += item;
    }
    return count;
}

noinline fn nested(a: u32, b: u32) u32 {
    var result: u32 = 0;
    var i: u32 = 0;
    outer: while (i < a) : (i += 1) {
        var j: u32 = i;
        while (j < b) : (j += 1) {
            if (i * j == 6) continue :outer;
            if (i * j == 20) break :outer;
            result = result *% 3 +% j;
        }
    }
    return result +% i;
}

fn nestedSlow(a: u32, b: u32) u32 {
    var result: u32 = 0;
    var i: u32 = 0;
    outer: while (true) {
        if (i >= a) break;
        var j: u32 = i;
        while (true) {
            if (j >= b) break;
            if (i * j == 6) break;
            if (i * j == 20) break :outer;
            result = result *% 3 +% j;
            j += 1;
        }
        i += 1;
    }
    return result +% i;
}

test "loops in loops" {
    try expectEqual(1 + 2 + 3 + 4, countPairs(&.{ &.{ 1, 2 }, &.{}, &.{3}, &.{4}, &.{} }));
    try expectEqual(0, countPairs(&.{}));
    for (0..7) |a| for (0..7) |b| try expectEqual(nestedSlow(@intCast(a), @intCast(b)), nested(@intCast(a), @intCast(b)));
}

const Node = struct { next: ?*Node, value: i32 };

noinline fn sumList(first: ?*const Node, end: i32) i32 {
    var node = first;
    var sum: i32 = 0;
    while (node) |current| : (node = current.next) {
        if (current.value == end) return -sum;
        sum += current.value;
    }
    return sum;
}

noinline fn find(items: []const f32, value: f32) usize {
    var index: usize = 0;
    // Two conditions, and one of floats, which can be neither equal nor less.
    while (index < items.len and items[index] != value) index += 1;
    return index;
}

fn next(items: []const u8, position: *usize) error{Odd}!?u8 {
    if (position.* == items.len) return null;
    defer position.* += 1;
    calls += 1;
    if (items[position.*] == 7) return error.Odd;
    return items[position.*];
}

noinline fn sumNext(items: []const u8) error{Odd}!u32 {
    var position: usize = 0;
    var sum: u32 = 0;
    while (try next(items, &position)) |item| sum += item;
    return sum;
}

test "conditions with values" {
    var nodes = [_]Node{ .{ .next = null, .value = 4 }, .{ .next = null, .value = 5 }, .{ .next = null, .value = 6 } };
    nodes[0].next = &nodes[1];
    nodes[1].next = &nodes[2];
    try expectEqual(15, sumList(&nodes[0], 9));
    try expectEqual(-9, sumList(&nodes[0], 6));
    try expectEqual(0, sumList(null, 6));

    const floats = [_]f32{ 1, std.math.nan(f32), 3, 4 };
    try expectEqual(2, find(&floats, 3));
    try expectEqual(4, find(&floats, std.math.nan(f32)));
    try expectEqual(0, find(&floats, 1));

    calls = 0;
    try expectEqual(6, try sumNext(&.{ 1, 2, 3 }));
    try expectEqual(3, calls);
    try std.testing.expectError(error.Odd, sumNext(&.{ 1, 7, 3 }));
    try expectEqual(5, calls);
}

noinline fn sumSmall(items: []const u8, count: usize) u8 {
    var sum: u8 = 0;
    var index: usize = 0;
    // The check of the index is in the condition.
    while (items[index] != 0) : (index += 1) {
        sum += items[index];
        if (index == count) break;
    }
    return sum;
}

noinline fn collatz(start: u64) u32 {
    var value = start;
    var steps: u32 = 0;
    while (value != 1) : (steps += 1) value = switch (value % 4) {
        0 => value / 4,
        2 => value / 2,
        else => value * 3 + 1,
    };
    return steps;
}

test "conditions with checks and a body with many ends" {
    try expectEqual(6, sumSmall(&.{ 1, 2, 3, 0 }, 9));
    try expectEqual(3, sumSmall(&.{ 1, 2, 3, 0 }, 1));
    try expectEqual(0, collatz(1));
    try expectEqual(7, collatz(6) + collatz(2));
}

var reads: u32 = 0;
var state: u32 = 0;

fn read() u32 {
    _ = @atomicRmw(u32, &reads, .Add, 1, .monotonic);
    return @atomicLoad(u32, &state, .acquire);
}

noinline fn waitFor(value: u32) u32 {
    var steps: u32 = 0;
    while (read() != value) : (steps += 1) @atomicStore(u32, &state, steps, .release);
    return steps;
}

noinline fn takeAll(left: *volatile u32) u32 {
    var steps: u32 = 0;
    while (left.* != 0) : (steps += 1) left.* -= 1;
    return steps;
}

test "conditions with atomic and volatile accesses" {
    // The condition runs once more than the body.
    for ([_]u32{ 7, 0, 3 }, [_]u32{ 0, 1, 4 }) |value, steps| {
        reads = 0;
        state = 7;
        try expectEqual(steps, waitFor(value));
        try expectEqual(steps + 1, reads);
    }
    var left: u32 = 5;
    try expectEqual(5, takeAll(&left));
    try expectEqual(0, takeAll(&left));
}

noinline fn mulWide(comptime T: type, a: T, b: T) @Int(.unsigned, 2 * @bitSizeOf(T)) {
    return std.math.mulWide(T, a, b);
}

test "a multiplication that needs a loop" {
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest; // TODO: no wide multiplications, as in Zig 0.17.1

    inline for (.{ u256, u512, u1024 }) |T| {
        // TODO: LLVM writes wrong debug info for a constant of 256 bytes, and stops if it is built with assertions.
        if (T == u1024 and builtin.zig_backend == .stage2_llvm and !builtin.strip_debug_info) continue;
        const max = std.math.maxInt(T);
        const Wide = @Int(.unsigned, 2 * @bitSizeOf(T));
        // (2^n - 1)^2 = 2^2n - 2^(n + 1) + 1
        try expectEqual(@as(Wide, 0) -% (@as(Wide, 2) << @bitSizeOf(T)) +% 1, mulWide(T, max, max));
        try expectEqual(@as(Wide, max) * 3, mulWide(T, 3, max));
        try expectEqual(@as(Wide, 1) << (@bitSizeOf(T) + 60), mulWide(T, 1 << 70, 1 << (@bitSizeOf(T) - 10)));
        try expectEqual(0, mulWide(T, 0, max));
    }
}
