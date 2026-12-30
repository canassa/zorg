const std = @import("std");
const expectEqualSlices = std.testing.expectEqualSlices;

// Copies of values that were just written in parts. The x86_64 backend splits such a copy at the borders of the
// stores, so each border and each width of a store is another split.

const size = 104;

const Value = extern struct { bytes: [size]u8 align(8) };

fn pattern(seed: u8) [size]u8 {
    var result: [size]u8 = undefined;
    for (&result, 0..) |*byte, i| byte.* = seed +% @as(u8, @intCast(i)) *% 3;
    return result;
}

/// Two parts, one after the other.
fn Halves(comptime border: usize) type {
    return struct {
        const Parts = extern struct { low: [border]u8, high: [size - border]u8 };

        noinline fn copy(low: *const [border]u8, high: *const [size - border]u8) Parts {
            var parts: Parts = undefined;
            parts.low = low.*;
            parts.high = high.*;
            const copied = parts;
            // The stores after the copy belong to the other value.
            parts.low[0] +%= 1;
            parts.high[0] +%= 1;
            std.mem.doNotOptimizeAway(&parts);
            return copied;
        }
    };
}

test "copy at every border between two stores" {
    const expected = pattern(5);
    inline for (1..size) |border| {
        const result = Halves(border).copy(expected[0..border], expected[border..]);
        try expectEqualSlices(u8, &expected, std.mem.asBytes(&result));
    }
}

/// One store of a word into a value that was written before.
fn Word(comptime Int: type, comptime offset: usize) type {
    return struct {
        noinline fn local(old: *const Value, word: Int) Value {
            var value = old.*;
            std.mem.writeInt(Int, value.bytes[offset..][0..@sizeOf(Int)], word, .little);
            const copied = value;
            value.bytes[offset] +%= 1;
            std.mem.doNotOptimizeAway(&value);
            return copied;
        }

        noinline fn pointer(to: *Value, from: *Value, word: Int) void {
            std.mem.writeInt(Int, from.bytes[offset..][0..@sizeOf(Int)], word, .little);
            to.* = from.*;
            from.bytes[offset] +%= 1;
        }

        fn check() !void {
            var old: Value = .{ .bytes = pattern(40) };
            const word: Int = @truncate(0xf1e2d3c4b5a69788);
            var expected = old.bytes;
            std.mem.writeInt(Int, expected[offset..][0..@sizeOf(Int)], word, .little);
            try expectEqualSlices(u8, &expected, &local(&old, word).bytes);
            var result: Value = undefined;
            pointer(&result, &old, word);
            try expectEqualSlices(u8, &expected, &result.bytes);
        }
    };
}

test "copy after a store of 1 byte at every offset" {
    inline for (0..size) |offset| try Word(u8, offset).check();
}

test "copy after a store of 2 bytes at every offset" {
    inline for (0..size - 1) |offset| try Word(u16, offset).check();
}

test "copy after a store of 4 bytes at every offset" {
    inline for (0..size - 3) |offset| try Word(u32, offset).check();
}

test "copy after a store of 8 bytes at every offset" {
    inline for (0..size - 7) |offset| try Word(u64, offset).check();
}

const State = struct {
    a: u64,
    b: u64,
    state: [3]u64,
    total: usize,
    buffer: [48]u8,
    len: usize,

    inline fn init(seed: u64) State {
        var state: State = .{ .a = undefined, .b = undefined, .state = undefined, .total = 0, .buffer = undefined, .len = 0 };
        state.state[0] = seed ^ 0xa0761d6478bd642f;
        state.state[1] = state.state[0] +% 1;
        state.state[2] = state.state[0] *% 3;
        return state;
    }

    noinline fn run(seed: u64, add: []const u64) u64 {
        var state = init(seed);
        for (add, 0..) |word, i| state.state[i % 3] +%= word;
        state.total = add.len;
        return state.state[0] ^ state.state[1] ^ state.state[2] ^ state.total;
    }
};

test "copy of a state with parts that are not defined" {
    const seed: u64 = 0x1234;
    const first = seed ^ 0xa0761d6478bd642f;
    try std.testing.expectEqual((first +% 7 +% 11) ^ (first +% 1 +% 8) ^ (first *% 3 +% 9) ^ 4, State.run(seed, &.{ 7, 8, 9, 11 }));
}

/// The stores on the two paths have other borders than the one before.
noinline fn afterBranch(old: *const Value, word: u64, half: bool) Value {
    var value = old.*;
    value.bytes[33] = 1;
    if (half) {
        std.mem.writeInt(u32, value.bytes[20..24], @truncate(word), .little);
    } else {
        std.mem.writeInt(u64, value.bytes[60..68], word, .little);
        std.mem.writeInt(u16, value.bytes[7..9], @truncate(word), .little);
    }
    return value;
}

test "copy after stores on two paths" {
    const old: Value = .{ .bytes = pattern(9) };
    for ([_]bool{ true, false }) |half| {
        var expected = old.bytes;
        expected[33] = 1;
        if (half) expected[20..24].* = .{ 8, 7, 6, 5 } else {
            expected[60..68].* = .{ 8, 7, 6, 5, 4, 3, 2, 1 };
            expected[7..9].* = .{ 8, 7 };
        }
        try expectEqualSlices(u8, &expected, &afterBranch(&old, 0x0102030405060708, half).bytes);
    }
}

/// Source and target are the same place or parts of it.
noinline fn overlapping(values: *[3]Value, to: usize, from: usize) void {
    std.mem.writeInt(u16, values[from].bytes[30..32], 0x6261, .little);
    values[to] = values[from];
}

test "copy to the same place after a store" {
    var values: [3]Value = .{ .{ .bytes = pattern(1) }, .{ .bytes = pattern(2) }, .{ .bytes = pattern(3) } };
    var expected = values[1].bytes;
    expected[30..32].* = "ab".*;
    overlapping(&values, 1, 1);
    try expectEqualSlices(u8, &expected, &values[1].bytes);
    overlapping(&values, 2, 1);
    try expectEqualSlices(u8, &expected, &values[2].bytes);
}

/// Without the type of the value, only the stores say how the bytes were written.
fn Untyped(comptime Int: type) type {
    return struct {
        const Bytes = [2 * @sizeOf(Int)]u8;

        noinline fn local(low: Int, high: Int, to: *Bytes) void {
            var from: [2]Int = undefined;
            from[0] = low;
            from[1] = high;
            @memcpy(to, @as(*const Bytes, @ptrCast(&from)));
            from[0] +%= 1;
            std.mem.doNotOptimizeAway(&from);
        }

        noinline fn pointer(low: Int, high: Int, from: *[2]Int, to: *Bytes) void {
            from[0] = low;
            from[1] = high;
            @memcpy(to, @as(*const Bytes, @ptrCast(from)));
            from[0] +%= 1;
        }

        fn check() !void {
            const expected: Bytes = pattern(9)[0..@sizeOf(Bytes)].*;
            const parts: [2]Int = @bitCast(expected);
            var to: Bytes = undefined;
            local(parts[0], parts[1], &to);
            try expectEqualSlices(u8, &expected, &to);
            var from: [2]Int = undefined;
            to = @splat(0);
            pointer(parts[0], parts[1], &from, &to);
            try expectEqualSlices(u8, &expected, &to);
        }
    };
}

test "memcpy after stores" {
    inline for (.{ u8, u16, u32, u64, u128 }) |Int| try Untyped(Int).check();
}
