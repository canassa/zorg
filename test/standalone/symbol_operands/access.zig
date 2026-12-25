const Record = extern struct { a: u64, b: [3]u16, c: u8, d: bool, e: [2]f32, f: ?*const u64 };

var words: [16]u64 = undefined;
var bytes: [16]u8 = undefined;
var halves: [16]u16 = undefined;
var floats: [16]f32 = undefined;
var records: [16]Record = undefined;
var wide: [2]u128 = undefined;
var count: u32 = 0;
threadlocal var local: [16]u64 = undefined;
const table: [16]u32 = .{ 3, 1, 4, 1, 5, 9, 2, 6, 5, 3, 5, 8, 9, 7, 9, 3 };
const names: [4][]const u8 = .{ "zero", "one", "two", "three" };

/// The same memory for functions that do not see which symbol it is.
var pointers: struct { *[16]u64, *[16]u8, *[16]u16, *[16]f32, *[16]Record } = .{ &words, &bytes, &halves, &floats, &records };

noinline fn reset() void {
    for (pointers[0], pointers[1], pointers[2], pointers[3], pointers[4], 0..) |*word, *byte, *half, *float, *record, i| {
        word.* = i * 1000;
        byte.* = @intCast(i);
        half.* = @intCast(i * 300);
        float.* = @floatFromInt(i);
        record.* = .{ .a = i, .b = .{ @intCast(i), @intCast(i + 1), @intCast(i + 2) }, .c = @intCast(i), .d = i & 1 == 0, .e = .{ @floatFromInt(i), 0.5 }, .f = word };
    }
    wide = .{ 1, 2 };
}

noinline fn load(i: usize) u64 {
    return words[i] + words[3] + bytes[i] + halves[i + 1] + table[i] + table[2];
}

noinline fn store(i: usize, value: u64) void {
    words[i] = value;
    words[1] = value + 1;
    bytes[i] = @truncate(value);
    halves[i] = @truncate(value);
}

noinline fn storeNumbers(i: usize) void {
    words[i] = 0x12345678;
    words[2] = 0x7fffffff;
    bytes[i] = 0x21;
    halves[i] = 0x4321;
    records[i].a = 9;
    records[i].d = true;
    count = 77;
}

noinline fn change(i: usize, value: u64) void {
    words[i] += value;
    words[i] ^= 1;
    words[2] += 1000;
    bytes[i] |= 0x80;
    halves[i] -%= 1;
    count += 0x10000;
}

noinline fn compare(i: usize, value: u64) u32 {
    var result: u32 = 0;
    if (words[i] == value) result |= 1;
    if (words[i] < 100) result |= 2;
    if (bytes[i] == 6) result |= 4;
    if (halves[4] > halves[i]) result |= 8;
    if (records[i].d) result |= 16;
    if (records[3].c == 3) result |= 32;
    return result;
}

noinline fn floatSum(i: usize) f32 {
    const vector: @Vector(4, f32) = floats[4..8].*;
    return floats[i] + floats[1] * records[i].e[1] + @reduce(.Add, vector);
}

noinline fn copyRecord(i: usize) Record {
    records[0] = records[i];
    records[1].b = records[i].b;
    return records[i];
}

noinline fn addWide(value: u128) u128 {
    wide[1] += value;
    return wide[0] + wide[1];
}

noinline fn useLocal(i: usize, value: u64) u64 {
    local[i] = value;
    local[1] = 4;
    local[i] += 1;
    return local[i] * local[1];
}

noinline fn atomics(i: usize, value: u64) u64 {
    _ = @atomicRmw(u64, &words[i], .Add, value, .seq_cst);
    _ = @atomicRmw(u8, &bytes[i], .Or, 0x40, .seq_cst);
    _ = @atomicRmw(u16, &halves[i], .Sub, 1, .seq_cst);
    _ = @atomicRmw(u32, &count, .Add, 5, .seq_cst);
    const before = @atomicRmw(u64, &words[i], .Add, 1, .seq_cst);
    const byte = @atomicRmw(u8, &bytes[i], .Xchg, 9, .seq_cst);
    const other = @cmpxchgStrong(u64, &words[i], before + 1, before + 2, .seq_cst, .seq_cst);
    const same = @cmpxchgStrong(u16, &halves[i], 1, 2, .seq_cst, .seq_cst) orelse 0;
    @atomicStore(u64, &words[2], value, .seq_cst);
    @atomicStore(u8, &bytes[2], 77, .release);
    return before + byte + same + @atomicLoad(u64, &words[i], .seq_cst) + @intFromBool(other == null);
}

noinline fn nameLength(i: usize) usize {
    return names[i & 3].len;
}

fn expect(what: bool) !void {
    if (!what) return error.WrongValue;
}

pub noinline fn check(i: usize) !void {
    reset();
    try expect(load(i) == i * 1000 + 3000 + i + (i + 1) * 300 + ([_]u32{ 9, 2, 6, 5 })[i - 5] + 4);

    try expect(compare(i, i * 1000) == @as(u32, 1) + @as(u32, if (i == 6) 4 else 0) + @as(u32, if (i & 1 == 0) 16 else 0) + 32);

    store(i, 0xabcd1234);
    try expect(pointers[0][i] == 0xabcd1234 and pointers[0][1] == 0xabcd1235 and pointers[0][i + 1] == (i + 1) * 1000);
    try expect(pointers[1][i] == 0x34 and pointers[1][i + 1] == i + 1);
    try expect(pointers[2][i] == 0x1234 and pointers[2][i + 1] == (i + 1) * 300);

    storeNumbers(i);
    try expect(pointers[0][i] == 0x12345678 and pointers[0][2] == 0x7fffffff);
    try expect(pointers[1][i] == 0x21 and pointers[2][i] == 0x4321 and pointers[2][i - 1] == (i - 1) * 300);
    try expect(pointers[4][i].a == 9 and pointers[4][i].d and pointers[4][i].c == i and count == 77);

    change(i, 10);
    try expect(pointers[0][i] == 0x12345682 ^ 1 and pointers[0][2] == 0x7fffffff + 1000);
    try expect(pointers[1][i] == 0xa1 and pointers[2][i] == 0x4320 and count == 77 + 0x10000);

    const float: f32 = @floatFromInt(i);
    try expect(floatSum(i) == float + 0.5 + 22);

    const record = copyRecord(i);
    try expect(record.a == 9 and record.b[2] == i + 2 and record.f == &pointers[0][i]);
    try expect(pointers[4][0].a == 9 and pointers[4][0].e[0] == float and pointers[4][1].b[1] == i + 1 and pointers[4][1].a == 1);

    try expect(addWide(1 << 70) == (1 << 70) + 3);
    reset();
    count = 1;
    const sum = i * 1000 + 30;
    try expect(atomics(i, 30) == sum + (i | 0x40) + (i * 300 - 1) + (sum + 2) + 1);
    try expect(pointers[0][i] == sum + 2 and pointers[0][2] == 30 and pointers[0][i + 1] == (i + 1) * 1000);
    try expect(pointers[1][i] == 9 and pointers[1][2] == 77 and pointers[2][i] == i * 300 - 1 and count == 6);

    try expect(useLocal(i, 20) == 84);
    try expect(nameLength(i) == ([_]usize{ 3, 3, 5, 4 })[i - 5]);
}
