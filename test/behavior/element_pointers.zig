const std = @import("std");
const builtin = @import("builtin");
const expectEqual = std.testing.expectEqual;

const Table = struct {
    len: u32,
    bytes: [40]u8,
    words: [40]u16,
    ints: [40]u32,
    longs: [40]u64,
    pairs: [40][2]u64,
    slices: [8][]const u8,
    odd: [40][3]u8,
    records: [10]Record,

    const Record = struct { a: u64, b: u32, c: u8, d: f32, e: ?u32 };

    noinline fn init(table: *Table) void {
        table.len = 40;
        for (0..40) |i| {
            table.bytes[i] = @intCast(i * 5);
            table.words[i] = @intCast(i * 1001);
            table.ints[i] = @intCast(i * 70001);
            table.longs[i] = @as(u64, i) * 0x1_0000_0001;
            table.pairs[i] = .{ i, ~i };
            table.odd[i] = .{ @intCast(i), @intCast(i + 1), @intCast(i + 2) };
        }
        for (&table.slices, 0..) |*slice, i| slice.* = "abcdefgh"[i..];
        for (&table.records, 0..) |*record, i| {
            const n: u8 = @intCast(i);
            record.* = .{ .a = n * @as(u64, 3), .b = n, .c = n + 100, .d = n, .e = if (n % 2 == 0) n else null };
        }
    }

    noinline fn sum(table: *const Table, i: usize) u64 {
        const record = &table.records[i % 10];
        var total: u64 = table.bytes[i];
        total += table.words[i];
        total += table.ints[i];
        total += table.longs[i];
        total += table.pairs[i][0];
        total ^= table.pairs[i][1];
        total +%= table.odd[i][2];
        total +%= table.slices[i % 8].len;
        total +%= table.slices[i % 8][0];
        total +%= record.a + record.b + record.c;
        total +%= @intFromFloat(record.d);
        total +%= record.e orelse 7;
        return total;
    }

    noinline fn scramble(table: *Table, i: usize, j: usize) void {
        table.bytes[i] = table.bytes[j] +% 1;
        table.words[j] = table.bytes[i];
        table.ints[i] +%= table.words[j];
        table.longs[j] = j;
        table.pairs[i] = table.pairs[j];
        table.pairs[j][1] = i;
        table.odd[i] = table.odd[j];
        table.slices[i % 8] = table.slices[j % 8];
        table.records[i % 10] = table.records[j % 10];
        table.records[j % 10].e = null;
        table.records[i % 10].b = 0;
    }
};

fn checkTable() !u64 {
    var table: Table = undefined;
    table.init();
    var total: u64 = 0;
    for (0..40) |i| total = total *% 31 +% table.sum(i);
    for (0..40) |i| table.scramble(i, (i * 7 + 3) % 40);
    for (0..40) |i| total = total *% 31 +% table.sum(i);
    return total;
}

test "loads and stores through element and field pointers" {
    @setEvalBranchQuota(20000);
    try expectEqual(comptime try checkTable(), try checkTable());
}

noinline fn pickElement(a: *[4]u32, b: *[8]u32, i: usize, first: bool) u32 {
    const ptr = if (first) &a[i] else &b[i + 1];
    return ptr.*;
}
noinline fn storeElement(a: *[4]u32, b: *[8]u32, i: usize, first: bool, value: u32) void {
    (if (first) &a[i] else &b[i + 1]).* = value;
}
noinline fn usePointerTwice(a: []u16, i: usize) u32 {
    const ptr = &a[i];
    const before = ptr.*;
    ptr.* = before +% 3;
    return @as(u32, before) * 1000 + ptr.*;
}
noinline fn storeOwnAddress(a: []usize, i: usize) bool {
    const ptr = &a[i];
    ptr.* = @intFromPtr(ptr);
    return a[i] == @intFromPtr(&a[i]);
}
noinline fn storeIndex(a: []usize, i: usize) void {
    a[i] = i;
}
noinline fn localArray(i: usize, j: usize) u32 {
    var a: [6]u32 = .{ 1, 2, 3, 4, 5, 6 };
    var b: [6]u8 = .{ 10, 20, 30, 40, 50, 60 };
    a[i] += b[j];
    b[i] = @truncate(a[j]);
    return a[i] * 1000 + b[i] + a[(i + j) % 6];
}

test "element pointers from several places" {
    var a: [4]u32 = .{ 1, 2, 3, 4 };
    var b: [8]u32 = .{ 10, 20, 30, 40, 50, 60, 70, 80 };
    try expectEqual(3, pickElement(&a, &b, 2, true));
    try expectEqual(40, pickElement(&a, &b, 2, false));
    storeElement(&a, &b, 1, true, 77);
    storeElement(&a, &b, 5, false, 88);
    try expectEqual([4]u32{ 1, 77, 3, 4 }, a);
    try expectEqual([8]u32{ 10, 20, 30, 40, 50, 60, 88, 80 }, b);

    var c: [3]u16 = .{ 5, 65535, 7 };
    try expectEqual(65535 * 1000 + 2, usePointerTwice(&c, 1));
    var d: [3]usize = @splat(0);
    try expectEqual(true, storeOwnAddress(&d, 1));
    storeIndex(&d, 2);
    try expectEqual(2, d[2]);
    try expectEqual(comptime localArray(2, 5), localArray(2, 5));
    try expectEqual(comptime localArray(3, 3), localArray(3, 3));
}

test "constant indices far beyond the base" {
    if (@bitSizeOf(usize) < 64) return error.SkipZigTest;

    const base = 1 << 40;
    inline for (.{ u8, u16, u32, u64, u128, [3]u64 }) |T| {
        var ptr: [*]T = @ptrFromInt(base);
        _ = &ptr;
        inline for (.{ 1 << 27, 1 << 28, (1 << 29) - 1, 1 << 29, (1 << 31) - 1, 1 << 31, 1 << 32 }) |index| {
            try expectEqual(base + index * @sizeOf(T), @intFromPtr(ptr + index));
            try expectEqual(base - index * @sizeOf(T), @intFromPtr(ptr - index));
            try expectEqual(base + index * @sizeOf(T), @intFromPtr(&ptr[index]));
        }
    }
}

fn elementOr(comptime T: type, array: [5]T, index: usize, default: T) T {
    @setRuntimeSafety(false);
    if (index >= array.len) return default;
    return array[index];
}

test "constant index out of bounds in dead code" {
    if (@bitSizeOf(usize) < 64) return error.SkipZigTest;

    inline for (.{ u8, u16, u32, u64 }) |T| {
        var array: [5]T = .{ 1, 2, 3, 4, 5 };
        _ = &array;
        inline for (.{ 5, 1 << 29, (1 << 31) - 1, 1 << 31, 1 << 62, (1 << 64) - 1 }) |index|
            try expectEqual(9, elementOr(T, array, index, 9));
        try expectEqual(5, elementOr(T, array, 4, 9));
    }
}

test "fields far from the start of a struct" {
    if (@bitSizeOf(usize) < 64) return error.SkipZigTest;

    const base = 1 << 40;
    inline for (.{ 1 << 30, (1 << 31) - 8, 1 << 31, (1 << 32) - 64 }) |size| {
        const Large = extern struct { bytes: [size]u8, first: u64, last: [4]u32 };
        const S = struct {
            noinline fn last(large: *Large) *[4]u32 {
                return &large.last;
            }
            noinline fn parent(field: *[4]u32) *Large {
                return @alignCast(@fieldParentPtr("last", field));
            }
        };
        const large: *Large = @ptrFromInt(base);
        try expectEqual(base + size + 8, @intFromPtr(S.last(large)));
        try expectEqual(base, @intFromPtr(S.parent(S.last(large))));
        try expectEqual(base + size + 12, @intFromPtr(&S.last(large)[1]));
    }
}

var global: [64]u32 = undefined;

noinline fn farFromGlobal(comptime offset: usize) [*]u8 {
    return comptime @as([*]u8, @ptrCast(&global)) + offset;
}

test "comptime-known pointers far from a global" {
    if (@bitSizeOf(usize) < 64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest; // TODO: more than 4 GiB is out of range for `adrp`

    const base = @intFromPtr(&global);
    inline for (.{ 8, (1 << 31) - 1, 1 << 31, (1 << 32) - 1, 1 << 32, 1 << 33 }) |offset| {
        try expectEqual(base + offset, @intFromPtr(farFromGlobal(offset)));
    }
}
