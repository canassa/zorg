const std = @import("std");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

var calls: u64 = 0;

noinline fn note(x: u64) void {
    calls +%= x;
}

noinline fn sumOfSquares(items: []const u32) u64 {
    var sum: u64 = 0;
    var i: usize = 0;
    while (i < items.len) : (i += 1) {
        sum +%= @as(u64, items[i]) * items[i];
        if (sum & 1 == 0) sum += 3;
    }
    return sum;
}

test "counters and sums of a loop" {
    try expectEqual(1 + 4 + 9 + 3 + 16, sumOfSquares(&.{ 1, 2, 3, 4 }));
    try expectEqual(0, sumOfSquares(&.{}));
}

/// The bit above the number is set in the same variable that the next round truncates.
noinline fn tagged(count: u32, out: []u64) u32 {
    var last: u32 = 0xffff_fff0;
    for (0..count) |i| {
        var value: u64 = last;
        value |= 1 << 32;
        out[i] = value;
        last = @truncate(value);
        last +%= 7;
    }
    return last;
}

test "a bit above the bytes that a copy keeps" {
    var out: [4]u64 = undefined;
    try expectEqual(0xffff_fff0 +% @as(u32, 28), tagged(4, &out));
    try expectEqual([4]u64{ 0x1_ffff_fff0, 0x1_ffff_fff7, 0x1_ffff_fffe, 0x1_0000_0005 }, out);
}

fn Narrow(comptime Small: type) type {
    return struct {
        noinline fn low(start: u64, count: u32) [2]u64 {
            var wide = start;
            var sum: u64 = 0;
            for (0..count) |_| {
                const small: Small = @truncate(wide +% 1);
                wide = (wide & ~@as(u64, std.math.maxInt(Small))) | small;
                sum +%= wide;
            }
            return .{ wide, sum };
        }

        noinline fn extended(start: u64, count: u32) [2]u64 {
            var wide = start;
            var signs: u64 = 0;
            for (0..count) |_| {
                const small: Small = @truncate(wide +% 1);
                wide = small;
                const signed: @Int(.signed, @bitSizeOf(Small)) = @bitCast(small);
                signs +%= @bitCast(@as(i64, signed));
            }
            return .{ wide, signs };
        }
    };
}

test "a few low bytes of a wider value" {
    const start = 0x0123_4567_89ab_ffff;
    inline for (.{ u8, u16, u32 }) |Small| {
        const mask: u64 = std.math.maxInt(Small);
        const expected = (start & ~mask) | ((start + 2) & mask);
        const result = Narrow(Small).low(start, 2);
        try expectEqual(expected, result[0]);
        try expectEqual(expected +% ((start & ~mask) | ((start + 1) & mask)), result[1]);
        try expectEqual((start + 2) & mask, Narrow(Small).extended(start, 2)[0]);
    }
    try expectEqual(@as(u64, @bitCast(@as(i64, -3))), Narrow(u8).extended(0xfd, 2)[1]);
}

noinline fn addOr(x: u32, y: u32, failed: *u32) error{Overflow}!u32 {
    var value = x;
    value = std.math.add(u32, value, y) catch |err| {
        failed.* = value;
        return err;
    };
    return value;
}

noinline fn countUntilOverflow(start: u8) [2]u32 {
    var value = start;
    var rounds: u32 = 0;
    while (true) {
        const next = @addWithOverflow(value, 50);
        if (next[1] != 0) return .{ value, rounds };
        value = next[0];
        rounds += 1;
    }
}

noinline fn wrapped(start: u32) [2]u32 {
    var value = start;
    const next = @addWithOverflow(value, 1);
    value = next[0];
    if (next[1] != 0) note(value);
    return .{ value, next[1] };
}

test "the old value after an overflow" {
    var failed: u32 = 1;
    try expectEqual(7, try addOr(3, 4, &failed));
    try expectEqual(1, failed);
    try std.testing.expectError(error.Overflow, addOr(0xffff_fffe, 4, &failed));
    try expectEqual(0xffff_fffe, failed);
    try expectEqual([2]u32{ 210, 4 }, countUntilOverflow(10));
    try expectEqual([2]u32{ 0, 1 }, wrapped(0xffff_ffff));
    try expectEqual([2]u32{ 6, 0 }, wrapped(5));
}

noinline fn differences(items: []u64) u64 {
    var last: u64 = 1;
    var sum: u64 = 0;
    for (items) |*item| {
        const old = last;
        last +%= item.*;
        // Both the old and the new value.
        item.* = last ^ old;
        if (last > old) sum +%= last * old else sum -%= old;
        note(old);
    }
    return sum;
}

test "the old value next to the new one" {
    var items = [_]u64{ 1, 2, 3, std.math.maxInt(u64) };
    calls = 0;
    const sum = differences(&items);
    try expectEqual([4]u64{ 3, 6, 3, 1 }, items);
    try expectEqual(2 + 8 + 28 - 7, sum);
    try expectEqual(1 + 2 + 4 + 7, calls);
}

noinline fn shifted(value: u64, amount: u5) [3]u64 {
    var low: u32 = @truncate(value);
    low <<= amount;
    var right: u32 = @truncate(value);
    right >>= amount;
    var signed: i32 = @bitCast(@as(u32, @truncate(value)));
    signed >>= amount;
    return .{ low, right, @as(u32, @bitCast(signed)) };
}

test "shifts of 4 bytes, also by zero" {
    try expectEqual([3]u64{ 0x89ab_cdef, 0x89ab_cdef, 0x89ab_cdef }, shifted(0x0123_4567_89ab_cdef, 0));
    try expectEqual([3]u64{ 0x9abc_def0, 0x089a_bcde, 0xf89a_bcde }, shifted(0x0123_4567_89ab_cdef, 4));
}

threadlocal var in_thread: u64 = 5;

noinline fn threadLocal(count: u32) u64 {
    var sum: u64 = 0;
    for (0..count) |i| {
        var value = in_thread;
        value += i;
        in_thread = value;
        sum += value;
    }
    return sum;
}

test "thread-local variables" {
    in_thread = 5;
    try expectEqual(5 + 6 + 8, threadLocal(3));
    try expectEqual(8, in_thread);
    try expect(in_thread != 0);
}

noinline fn numbers(result: *[8]u64) void {
    for (result, 0..) |*number, i| number.* = i;
}

noinline fn uselessLoads(x: u64, small: u8, other: u8, count: u32) u64 {
    var array: [8]u64 = undefined;
    numbers(&array);
    var left = count;
    var i: usize = x & 7;
    var unused: u64 = 0;
    var byte = small;
    // Nothing needs `i & 3` but a load whose result nobody reads. Without the load, it can go away.
    while (byte <= 0) : (i = x & 3) {
        unused = array[i];
        while (byte < other) : (byte -%= 2) {}
        left -= 1;
        if (left == 0) return 7;
        i = x *% 0x123456789abcdef1;
        while (i & 0xff > left) : (i -%= 0x1000000000001) {}
    }
    return left;
}

test "a load that nobody needs in front of a counter" {
    var sum: u64 = 0;
    for (1..20) |i| sum += uselessLoads(i * 256, 0, 0, 5);
    try expectEqual(19 * 7, sum);
}
