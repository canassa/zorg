//! Copies of values in memory: values with a tag, structs with padding, every
//! small size, unaligned and overlapping places, and undefined memory.

const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;

const guard = 0x5c;

fn Bytes(comptime n: usize) type {
    return extern struct { bytes: [n]u8 };
}

fn pattern(comptime n: usize, seed: u8) [n]u8 {
    @setRuntimeSafety(false);
    var bytes: [n]u8 = undefined;
    for (&bytes, 0..) |*byte, i| byte.* = @as(u8, @truncate(i *% 7)) +% seed;
    return bytes;
}

/// Copies through a local, with a guard on both sides of the destination.
noinline fn copyBytes(comptime n: usize, dst: *align(1) Bytes(n), src: *align(1) const Bytes(n)) void {
    const local = src.*;
    var other = local;
    _ = &other;
    dst.* = other;
}

test "copy every small size to every alignment" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    @setEvalBranchQuota(10_000);
    inline for (1..131) |n| {
        const src = pattern(n + 9, n);
        for (0..9) |off| {
            var dst: [n + 18]u8 = @splat(guard);
            copyBytes(n, @ptrCast(dst[off + 1 ..][0..n]), @ptrCast(src[8 - off ..][0..n]));
            try expectEqualSlices(u8, src[8 - off ..][0..n], dst[off + 1 ..][0..n]);
            for (dst[0 .. off + 1]) |byte| try expectEqual(guard, byte);
            for (dst[off + 1 + n ..]) |byte| try expectEqual(guard, byte);
        }
    }
}

noinline fn moveArray(comptime n: usize, dst: *[n]u8, src: *const [n]u8) void {
    dst.* = src.*;
}

test "assign overlapping arrays" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    @setEvalBranchQuota(10_000);
    inline for (1..131) |n| {
        const original = pattern(n + 40, 3);
        for ([_]usize{ 0, 1, 3, 4, 8, 15, 16, 31, 33 }) |distance| {
            var up = original;
            moveArray(n, up[distance..][0..n], up[0..n]);
            try expectEqualSlices(u8, original[0..n], up[distance..][0..n]);
            try expectEqualSlices(u8, original[0..distance], up[0..distance]);
            try expectEqualSlices(u8, original[distance + n ..], up[distance + n ..]);

            var down = original;
            moveArray(n, down[0..n], down[distance..][0..n]);
            try expectEqualSlices(u8, original[distance..][0..n], down[0..n]);
            try expectEqualSlices(u8, original[n..], down[n..]);
        }
    }
}

noinline fn setUndefined(comptime T: type, ptr: *align(1) T) void {
    ptr.* = undefined;
}
noinline fn memsetUndefined(comptime T: type, comptime n: usize, ptr: *align(1) [n]T) void {
    @memset(ptr, undefined);
}
noinline fn localUndefined(comptime n: usize, dst: *[n]u8) void {
    var local: [n]u8 = undefined;
    const ptr: *volatile [n]u8 = &local;
    for (dst, 0..) |*byte, i| byte.* = ptr[i];
}

fn expectUndefined(bytes: []const u8) !void {
    for (bytes) |byte| try expectEqual(0xaa, byte);
}

test "undefined memory of every small size is filled" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_wasm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_c) return error.SkipZigTest;
    if (!std.debug.runtime_safety) return error.SkipZigTest;

    @setEvalBranchQuota(10_000);
    const larger = [_]usize{ 159, 160, 168, 255, 256, 257, 344, 700 };
    comptime var sizes: [130 + larger.len]usize = undefined;
    comptime for (sizes[0..130], 1..) |*size, n| {
        size.* = n;
    };
    comptime @memcpy(sizes[130..], &larger);
    inline for (sizes) |n| {
        var buffer: [n + 6]u8 = @splat(guard);
        setUndefined(Bytes(n), @ptrCast(buffer[3..][0..n]));
        try expectUndefined(buffer[3..][0..n]);
        try expectEqualSlices(u8, &@as([3]u8, @splat(guard)), buffer[0..3]);
        try expectEqualSlices(u8, &@as([3]u8, @splat(guard)), buffer[3 + n ..]);

        buffer = @splat(guard);
        memsetUndefined(u8, n, buffer[3..][0..n]);
        try expectUndefined(buffer[3..][0..n]);
        try expectEqualSlices(u8, &@as([3]u8, @splat(guard)), buffer[0..3]);
        try expectEqualSlices(u8, &@as([3]u8, @splat(guard)), buffer[3 + n ..]);

        var copy: [n]u8 = @splat(guard);
        localUndefined(n, &copy);
        try expectUndefined(&copy);
    }
    inline for (.{ 1, 2, 3, 7, 30, 100 }) |n| {
        var buffer: [n * 12 + 2]u8 = @splat(guard);
        memsetUndefined([3]u32, n, @ptrCast(buffer[1..][0 .. n * 12]));
        try expectUndefined(buffer[1..][0 .. n * 12]);
        try expectEqual(guard, buffer[0]);
        try expectEqual(guard, buffer[n * 12 + 1]);
    }
}

noinline fn memsetValue(comptime n: usize, comptime value: u8, ptr: *[n]u8) void {
    @memset(ptr, value);
}

test "memset small arrays to a constant" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    @setEvalBranchQuota(10_000);
    inline for (1..131) |n| inline for (.{ 0, 1, 0x7f, 0x80, 0xff }) |value| {
        var buffer: [n + 2]u8 = @splat(guard);
        memsetValue(n, value, buffer[1..][0..n]);
        for (buffer[1..][0..n]) |byte| try expectEqual(value, byte);
        try expectEqual(guard, buffer[0]);
        try expectEqual(guard, buffer[n + 1]);
    };
}

const Vec3 = struct { x: f32, y: f32, z: f32 };
const Mixed = struct { a: u64, b: u16, c: u8, d: bool, e: u32 };
const Padded = extern struct { a: u8, b: u32, c: u16, d: u64, e: u8 };
const Bits = packed struct(u96) { a: u5, b: u33, c: u58 };
const SmallBits = packed struct(u24) { a: u5, b: u19 };
const Tagged = union(enum) { none, byte: u8, vec: Vec3, text: []const u8, wide: [5]u64 };
const Bare = extern union { bytes: [12]u8, words: [3]u32 };
const Nested = struct { opt: ?u32, err: anyerror!u16, vec: ?Vec3, tag: Tagged, last: u8 };
const Many = struct { a: [6]u32, b: ?u64, c: u8, d: [3]u16 };
const Big = struct { items: [9]u64, tag: ?u8 };

/// The value goes through a tag, a return, a field, a pointer and a block.
fn Path(comptime T: type) type {
    return struct {
        const Err = error{ First, Second };
        const Holder = struct { before: u8, opt: ?T, err: Err!T, after: u16 };
        const Union = union(enum) { empty, value: T, number: u64 };

        noinline fn some(value: *const T, present: bool) ?T {
            return if (present) value.* else null;
        }
        noinline fn ok(value: *const T, which: u8) Err!T {
            if (which == 1) return error.First;
            if (which == 2) return error.Second;
            return value.*;
        }
        noinline fn active(value: *const T, which: u8) Union {
            return switch (which) {
                0 => .{ .value = value.* },
                1 => .{ .number = 0x0123456789abcdef },
                else => .empty,
            };
        }
        noinline fn hold(opt: ?T, err: Err!T) Holder {
            return .{ .before = 1, .opt = opt, .err = err, .after = 2 };
        }
        noinline fn unwrap(holder: *const Holder, fallback: T) T {
            const copy = holder.*;
            return copy.opt orelse copy.err catch fallback;
        }
        noinline fn setTag(opt: *?T, err: *Err!T, value: T) void {
            opt.* = value;
            err.* = value;
        }

        fn check(value: T, other: T) !void {
            for ([_]bool{ false, true }) |present| for (0..3) |which| {
                const opt = some(&value, present);
                const err = ok(&value, @intCast(which));
                try expectEqual(present, opt != null);
                if (opt) |payload| try expectSame(T, value, payload);
                if (err) |payload| {
                    try expectEqual(0, which);
                    try expectSame(T, value, payload);
                } else |e| try expectEqual(if (which == 1) error.First else error.Second, e);

                var holder = hold(opt, err);
                try expectEqual(1, holder.before);
                try expectEqual(2, holder.after);
                try expectSame(T, if (present or which == 0) value else other, unwrap(&holder, other));
                setTag(&holder.opt, &holder.err, other);
                try expectEqual(1, holder.before);
                try expectEqual(2, holder.after);
                try expectSame(T, other, holder.opt.?);
                try expectSame(T, other, try holder.err);

                switch (active(&value, @intCast(which))) {
                    .value => |payload| {
                        try expectEqual(0, which);
                        try expectSame(T, value, payload);
                    },
                    .number => |number| {
                        try expectEqual(1, which);
                        try expectEqual(0x0123456789abcdef, number);
                    },
                    .empty => try expectEqual(2, which),
                }
            };
        }
    };
}

fn expectSame(comptime T: type, expected: T, actual: T) !void {
    if (T == Bare) return expectEqualSlices(u8, &expected.bytes, &actual.bytes);
    try std.testing.expectEqualDeep(expected, actual);
}

test "values behind tags" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    try Path(u8).check(0xff, 0);
    try Path(i8).check(-1, 1);
    try Path(bool).check(true, false);
    try Path(u16).check(0xffff, 1);
    try Path(i16).check(-2, 0x7fff);
    try Path(u24).check(0xffffff, 1);
    try Path(u32).check(0xffffffff, 2);
    try Path(i32).check(-3, 0x7fffffff);
    try Path(f32).check(-1.5, 2.25);
    try Path(u64).check(0xffffffffffffffff, 3);
    try Path(f64).check(-1.5, 2.25);
    try Path(u128).check(0xffffffffffffffffffffffff, 4);
    try Path(enum(u8) { a, b = 200, c }).check(.b, .c);
    try Path([]const u8).check("abc", "");
    try Path(?[]const u8).check("abc", null);
    try Path(?u32).check(7, null);
    try Path(anyerror!u32).check(error.Third, 9);
    try Path([2]u32).check(.{ 1, 2 }, .{ 3, 4 });
    try Path([3]u8).check(.{ 1, 2, 3 }, .{ 4, 5, 6 });
    try Path([5]u8).check(.{ 1, 2, 3, 4, 255 }, .{ 5, 6, 7, 8, 9 });
    try Path([7]u8).check(.{ 1, 2, 3, 4, 255, 254, 253 }, .{ 5, 6, 7, 8, 9, 10, 11 });
    try Path([3]u16).check(.{ 1, 2, 3 }, .{ 4, 5, 6 });
    try Path(@Vector(4, f32)).check(.{ 1, 2, 3, 4 }, .{ 5, 6, 7, 8 });
}

test "structs and unions behind tags" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    try Path(Vec3).check(.{ .x = 1, .y = -2, .z = 3 }, .{ .x = 4, .y = 5, .z = -6 });
    try Path(Mixed).check(
        .{ .a = 1 << 63, .b = 0xffff, .c = 3, .d = true, .e = 0xfffffffe },
        .{ .a = 5, .b = 6, .c = 7, .d = false, .e = 8 },
    );
    try Path(Padded).check(
        .{ .a = 1, .b = 0xfffffffe, .c = 3, .d = 1 << 63, .e = 255 },
        .{ .a = 6, .b = 7, .c = 8, .d = 9, .e = 10 },
    );
    try Path(Bits).check(.{ .a = 31, .b = 1 << 32, .c = 1 << 57 }, .{ .a = 1, .b = 2, .c = 3 });
    try Path(SmallBits).check(.{ .a = 31, .b = 1 << 18 }, .{ .a = 1, .b = 2 });
    try Path(Tagged).check(.{ .vec = .{ .x = 1, .y = 2, .z = 3 } }, .none);
    try Path(Tagged).check(.{ .wide = .{ 1, 2, 3, 4, 1 << 63 } }, .{ .byte = 255 });
    try Path(Tagged).check(.{ .text = "text" }, .{ .wide = .{ 5, 4, 3, 2, 1 } });
    try Path(Bare).check(.{ .words = .{ 1, 0xffffffff, 3 } }, .{ .bytes = "twelve bytes".* });
    try Path(Nested).check(.{
        .opt = 1,
        .err = error.Third,
        .vec = .{ .x = 1, .y = 2, .z = 3 },
        .tag = .{ .byte = 4 },
        .last = 5,
    }, .{ .opt = null, .err = 6, .vec = null, .tag = .none, .last = 7 });
    try Path(Many).check(
        .{ .a = .{ 1, 2, 3, 4, 5, 6 }, .b = 7, .c = 8, .d = .{ 9, 10, 11 } },
        .{ .a = .{ 6, 5, 4, 3, 2, 1 }, .b = null, .c = 1, .d = .{ 2, 3, 4 } },
    );
    try Path(Big).check(
        .{ .items = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9 }, .tag = 10 },
        .{ .items = .{ 9, 8, 7, 6, 5, 4, 3, 2, 1 }, .tag = null },
    );
    try Path(struct { u8, u32, ?u16 }).check(.{ 1, 2, 3 }, .{ 4, 5, null });
}

/// A part of a value is passed on in other registers while the whole value stays in use.
fn LivePart(comptime T: type, comptime F: type, comptime get: fn (T) callconv(.@"inline") F) type {
    return struct {
        noinline fn make(value: *const T) T {
            return value.*;
        }
        noinline fn take(a: F, b: F, c: F) [3]F {
            return .{ a, b, c };
        }
        noinline fn put(dst: *T, value: T) void {
            dst.* = value;
        }

        noinline fn fromReturn(src: *const T, dst: *T) [3]F {
            const value = make(src);
            const parts = take(get(value), get(value), get(value));
            put(dst, value);
            return parts;
        }
        noinline fn fromParam(value: T, dst: *T) [3]F {
            const parts = take(get(value), get(value), get(value));
            put(dst, value);
            return parts;
        }
        noinline fn fromMemory(src: *const T, dst: *T) [3]F {
            const value = src.*;
            put(dst, value);
            const parts = take(get(value), get(value), get(value));
            put(dst, value);
            return parts;
        }
        noinline fn inBranch(src: *const T, dst: *T, first: bool) [3]F {
            const value = make(src);
            const parts = if (first) take(get(value), get(value), get(value)) else other: {
                put(dst, value);
                break :other @as([3]F, @splat(get(value)));
            };
            put(dst, value);
            return parts;
        }

        fn check(value: T) !void {
            const expected: [3]F = @splat(get(value));
            for (0..5) |which| {
                var copy: T = undefined;
                const parts = switch (which) {
                    0 => fromReturn(&value, &copy),
                    1 => fromParam(value, &copy),
                    2 => fromMemory(&value, &copy),
                    3 => inBranch(&value, &copy, true),
                    4 => inBranch(&value, &copy, false),
                    else => unreachable,
                };
                try std.testing.expectEqualDeep(expected, parts);
                try std.testing.expectEqualDeep(value, copy);
            }
        }
    };
}

fn checkLivePayload(comptime T: type, value: T) !void {
    const Err = error{ First, Second };
    const Union = union(enum) { value: T, byte: u8, none };
    const get = struct {
        inline fn some(opt: ?T) T {
            return opt.?;
        }
        inline fn ok(err: Err!T) T {
            return err catch unreachable;
        }
        inline fn active(un: Union) T {
            return un.value;
        }
    };
    try LivePart(?T, T, get.some).check(value);
    try LivePart(Err!T, T, get.ok).check(value);
    try LivePart(Union, T, get.active).check(.{ .value = value });
}

fn checkLiveFields(value: anytype) !void {
    const T = @TypeOf(value);
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        const F = @FieldType(T, name);
        try LivePart(T, F, struct {
            inline fn get(whole: T) F {
                return @field(whole, name);
            }
        }.get).check(value);
    }
    try checkLivePayload(T, value);
}

test "payloads of tagged values that stay in use" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    try checkLivePayload(f16, -1.5);
    try checkLivePayload(f32, -1.5);
    try checkLivePayload(f64, -1.5);
    try checkLivePayload(f80, -1.5);
    try checkLivePayload(f128, -1.5);
    try checkLivePayload(?f128, -1.5);
    try checkLivePayload(struct { a: f128, b: f64 }, .{ .a = -1.5, .b = 2 });
    try checkLivePayload(u32, 0xfffffffe);
    try checkLivePayload([1]f32, .{-1.5});
    try checkLivePayload([2]f16, .{ 1, -2 });
    try checkLivePayload([3]f16, .{ 1, -2, 3 });
    try checkLivePayload([6]f16, .{ 1, -2, 3, -4, 5, -6 });
    try checkLivePayload([2]f32, .{ 1, -2 });
    try checkLivePayload([3]f32, .{ 1, -2, 3 });
    try checkLivePayload([4]f32, .{ 1, -2, 3, -4 });
    try checkLivePayload(@Vector(2, f32), .{ 1, -2 });
    try checkLivePayload(@Vector(4, f32), .{ 1, -2, 3, -4 });
}

test "fields of structs and tuples that stay in use" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    try checkLiveFields(@as(Vec3, .{ .x = 1, .y = -2, .z = 3 }));
    try checkLiveFields(@as(struct { x: f16, y: f16 }, .{ .x = 1, .y = -2 }));
    try checkLiveFields(@as(struct { x: f32, y: f32 }, .{ .x = 1, .y = -2 }));
    try checkLiveFields(@as(struct { a: u32, b: f32 }, .{ .a = 1, .b = -2 }));
    try checkLiveFields(@as(struct { a: f16, b: u8 }, .{ .a = -1, .b = 200 }));
    try checkLiveFields(@as(struct { a: f16, b: u16, c: f32 }, .{ .a = -1, .b = 200, .c = 3 }));
    try checkLiveFields(@as(struct { a: i8, b: i16, c: f32, d: f64 }, .{ .a = -1, .b = -2, .c = 3, .d = -4 }));
    try checkLiveFields(@as(struct { a: [2]f16, b: u32 }, .{ .a = .{ 1, -2 }, .b = 3 }));
    try checkLiveFields(@as(struct { a: ?f32, b: f32 }, .{ .a = -1, .b = 2 }));
    try checkLiveFields(@as(struct { a: Vec3, b: struct { f32, u8 } }, .{ .a = .{ .x = 1, .y = 2, .z = 3 }, .b = .{ 4, 5 } }));
    try checkLiveFields(@as(extern struct { x: f32, y: f32 }, .{ .x = 1, .y = -2 }));
    try checkLiveFields(@as(extern struct { a: u8, b: f32, c: f16, d: u8 }, .{ .a = 1, .b = -2, .c = 3, .d = 4 }));
    try checkLiveFields(@as(extern struct { a: u8, b: f32 align(1), c: u8 }, .{ .a = 1, .b = -2, .c = 3 }));
    try checkLiveFields(@as(struct { f32, f32 }, .{ 1, -2 }));
    try checkLiveFields(@as(struct { u8, f32 }, .{ 1, -2 }));
    try checkLiveFields(@as(struct { u8, f16, f32, f32 }, .{ 1, -2, 3, -4 }));
}

noinline fn weigh(a: [3]i16, less: bool, b: [5]u8, c: [3]u8, more: bool, d: [6]u8) i64 {
    var sum: i64 = if (less) 1 << 30 else 0;
    if (more) sum += 1 << 31;
    for (a) |x| sum = sum * 3 + x;
    for (b ++ c ++ d) |x| sum = sum * 3 + x;
    return sum;
}
noinline fn weighParts(p: *const [17]u8, x: u32, y: u32) i64 {
    const a: [3]i16 = .{ p[0], -@as(i16, p[1]), p[2] };
    return weigh(a, x < y, p[3..8].*, p[8..11].*, x > y, p[11..17].*);
}

test "small arrays passed in registers next to comparisons" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const p = pattern(17, 200);
    for ([_][2]u32{ .{ 1, 2 }, .{ 2, 1 }, .{ 3, 3 } }) |xy| {
        var expected: i64 = if (xy[0] < xy[1]) 1 << 30 else if (xy[0] > xy[1]) 1 << 31 else 0;
        for (p, 0..) |byte, i| expected = expected * 3 + if (i == 1) -@as(i64, byte) else byte;
        try expectEqual(expected, weighParts(&p, xy[0], xy[1]));
    }
}

noinline fn copyVolatile(comptime T: type, dst: *volatile T, src: *const volatile T) void {
    dst.* = src.*;
}

test "volatile copies" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const mixed: Mixed = .{ .a = 1, .b = 2, .c = 3, .d = true, .e = 5 };
    var mixed_copy: Mixed = undefined;
    copyVolatile(Mixed, &mixed_copy, &mixed);
    try expectEqual(mixed, mixed_copy);
    const nested: Nested = .{ .opt = null, .err = 6, .vec = .{ .x = 1, .y = 2, .z = 3 }, .tag = .{ .text = "t" }, .last = 7 };
    var nested_copy: Nested = undefined;
    copyVolatile(Nested, &nested_copy, &nested);
    try std.testing.expectEqualDeep(nested, nested_copy);
    const bytes = pattern(67, 1);
    var bytes_copy: [67]u8 = undefined;
    copyVolatile([67]u8, &bytes_copy, &bytes);
    try expectEqualSlices(u8, &bytes, &bytes_copy);
}

/// Too many live values for the registers at each copy, tag and fill.
noinline fn underPressure(comptime n: usize, p: *const [18]u64, dst: *[2]Bytes(n), src: *const Bytes(n), t: *?u32) u64 {
    const a = p[0] +% 1;
    const b = p[1] +% a;
    const c = p[2] ^ b;
    const d = p[3] +% c;
    const e = p[4] ^ d;
    const f = p[5] +% e;
    const g = p[6] ^ f;
    const h = p[7] +% g;
    const i = p[8] ^ h;
    const j = p[9] +% i;
    const k = p[10] ^ j;
    const l = p[11] +% k;
    const m = p[12] ^ l;
    dst[0] = src.*;
    const o: ?u32 = @truncate(m);
    dst[1] = undefined;
    t.* = o;
    dst[1] = dst[0];
    var hash = a;
    for ([_]u64{ b, c, d, e, f, g, h, i, j, k, l, m }) |value| hash = hash *% 31 +% value;
    return hash +% (a ^ b) +% (c ^ d) +% (e ^ f) +% (g ^ h) +% (i ^ j) +% (k ^ l) +% m;
}

test "copies and fills without a free register" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    @setEvalBranchQuota(10_000);
    const p: [18]u64 = comptime p: {
        var p: [18]u64 = undefined;
        for (&p, 1..) |*value, i| value.* = @as(u64, i) *% 0x9e3779b97f4a7c15;
        break :p p;
    };
    var hash: ?u64 = null;
    inline for (.{ 1, 2, 3, 5, 8, 9, 12, 15, 16, 17, 24, 31, 32, 33, 63, 64, 65, 100, 128, 130, 200, 300 }) |n| {
        const src: Bytes(n) = .{ .bytes = pattern(n, 9) };
        var dst: [2]Bytes(n) = undefined;
        var tag: ?u32 = null;
        const got = underPressure(n, &p, &dst, &src, &tag);
        if (hash) |expected| try expectEqual(expected, got) else hash = got;
        for (dst) |copy| try expectEqualSlices(u8, &src.bytes, &copy.bytes);
        try expect(tag != null);
    }
}

test "payload of an error union in a register keeps its value when its padding is cleared" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        noinline fn payload(p: *const [16]u64, x: *const (anyerror![3]u16), out: *[15]u64) anyerror![3]u16 {
            const v0 = p[0] *% 3;
            const v1 = p[1] *% 3;
            const v2 = p[2] *% 3;
            const v3 = p[3] *% 3;
            const v4 = p[4] *% 3;
            const v5 = p[5] *% 3;
            const v6 = p[6] *% 3;
            const v7 = p[7] *% 3;
            const v8 = p[8] *% 3;
            const v9 = p[9] *% 3;
            const v10 = p[10] *% 3;
            const v11 = p[11] *% 3;
            const v12 = p[12] *% 3;
            const v13 = p[13] *% 3;
            const v14 = p[14] *% 3;
            // Frees one register, all others are in use.
            out[12] = v12;
            const value = try x.*;
            out[0] = v0;
            out[1] = v1;
            out[2] = v2;
            out[3] = v3;
            out[4] = v4;
            out[5] = v5;
            out[6] = v6;
            out[7] = v7;
            out[8] = v8;
            out[9] = v9;
            out[10] = v10;
            out[11] = v11;
            out[13] = v13;
            out[14] = v14;
            return value;
        }
    };
    var in: [16]u64 = undefined;
    for (&in, 0..) |*x, i| x.* = i;
    var out: [15]u64 = undefined;
    const value: anyerror![3]u16 = .{ 4, 5, 6 };
    try std.testing.expectEqual([3]u16{ 4, 5, 6 }, try S.payload(&in, &value, &out));
    for (out, 0..) |x, i| try std.testing.expectEqual(i * 3, x);
}
