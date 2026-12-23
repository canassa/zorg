const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;

const First = struct { a: u32 align(16), b: u16 };
const Only = struct { a: u8 align(16) };
const Middle = struct { a: u8, b: u16 align(16), c: u8 };
const Last = struct { a: u8, b: u32, c: u8 align(16) };
const Wide32 = struct { a: u32 align(32), b: u8 };
const Wide64 = struct { a: u64 align(64), b: u16 };
const Pair = struct { a: u8 align(16), b: u8 align(16) };
const Small = struct { a: u8 align(8) };
const SmallMiddle = struct { a: u8, b: u16 align(8), c: u8 };
const SmallLast = struct { a: u64, b: u8, c: u8 align(4) };
const TaggedUnion = union(enum) { a: u32 align(8), b: u8 };
const Nested = struct { a: First, b: u8 };
const NestedDeep = struct { a: u8, b: struct { c: Only, d: u16 }, e: u8 };
const Bare = extern union { a: u8 align(16), b: u16 };

/// Moves values by value and in memory, whole and in parts.
fn Mover(comptime T: type) type {
    return struct {
        noinline fn copy(dst: *T, src: *const T) void {
            dst.* = src.*;
        }
        noinline fn load(p: *const T) T {
            return p.*;
        }
        noinline fn store(p: *T, value: T) void {
            p.* = value;
        }
        noinline fn pass(value: T) T {
            var local = value;
            std.mem.doNotOptimizeAway(&local);
            return local;
        }
        noinline fn passLate(_: u8, _: [2]u64, _: [2]u64, _: [2]u64, _: u64, value: T, last: u8) !T {
            try expectEqual(77, last);
            return value;
        }
        noinline fn choose(which: bool, a: *const T, b: *const T) T {
            const value = if (which) a.* else b.*;
            return value;
        }
        noinline fn swap(a: *T, b: *T) void {
            const old = a.*;
            a.* = b.*;
            b.* = old;
        }
        noinline fn inArray(p: *const T, index: usize) [3]T {
            var array: [3]T = @splat(p.*);
            array[index] = pass(array[(index + 1) % 3]);
            return array;
        }
        noinline fn optional(p: *const T, some: bool) ?T {
            return if (some) p.* else null;
        }
        noinline fn errorUnion(p: *const T, ok: bool) error{Bad}!T {
            return if (ok) p.* else error.Bad;
        }
        const Tagged = union(enum) { value: T, other: u8 };
        noinline fn tagged(p: *const T, is_value: bool) Tagged {
            return if (is_value) .{ .value = p.* } else .{ .other = 5 };
        }
        const Outer = struct { before: u8, value: T, after: u16 };
        noinline fn outer(p: *const T) Outer {
            return .{ .before = 1, .value = p.*, .after = 2 };
        }

        fn check(value: T, comptime equal: fn (T, T) anyerror!void) !void {
            var src = value;
            std.mem.doNotOptimizeAway(&src);
            var dst: T = undefined;
            copy(&dst, &src);
            try equal(value, dst);
            dst = undefined;
            store(&dst, load(&src));
            try equal(value, dst);
            try equal(value, pass(src));
            try equal(value, pass(value));
            try equal(value, try passLate(1, @splat(2), @splat(3), @splat(4), 5, src, 77));
            try equal(value, choose(true, &src, &dst));
            try equal(value, choose(false, &dst, &src));
            var other: T = undefined;
            swap(&src, &other);
            try equal(value, other);
            swap(&other, &src);
            for (0..3) |index| for (inArray(&src, index)) |elem| try equal(value, elem);
            try equal(value, optional(&src, true).?);
            try expect(optional(&src, false) == null);
            try equal(value, try errorUnion(&src, true));
            try std.testing.expectError(error.Bad, errorUnion(&src, false));
            try equal(value, tagged(&src, true).value);
            try expectEqual(5, tagged(&src, false).other);
            const whole = outer(&src);
            try expectEqual(1, whole.before);
            try equal(value, whole.value);
            try expectEqual(2, whole.after);
        }

        fn sameFields(a: T, b: T) !void {
            try expectEqual(a, b);
        }

        /// Every byte of a copy equals the original, also those of the padding.
        fn checkPadding() !void {
            const size = @sizeOf(T);
            var src: [size]u8 align(@alignOf(T)) = undefined;
            for (&src, 0..) |*byte, i| byte.* = @truncate(i *% 7 +% 0x31);
            const typed: *T = @ptrCast(&src);
            var dst: [size]u8 align(@alignOf(T)) = @splat(0);
            copy(@ptrCast(&dst), typed);
            try expectEqualSlices(u8, &src, &dst);
            dst = @splat(0);
            store(@ptrCast(&dst), load(typed));
            try expectEqualSlices(u8, &src, &dst);
            dst = @splat(0);
            store(@ptrCast(&dst), pass(load(typed)));
            try expectEqualSlices(u8, &src, &dst);
        }
    };
}

test "copy, pass and return structs with an over-aligned field" {
    try Mover(First).check(.{ .a = 0x12345678, .b = 0x9abc }, Mover(First).sameFields);
    try Mover(Only).check(.{ .a = 0x91 }, Mover(Only).sameFields);
    try Mover(Middle).check(.{ .a = 1, .b = 0xfedc, .c = 3 }, Mover(Middle).sameFields);
    try Mover(Last).check(.{ .a = 1, .b = 0xfedcba98, .c = 3 }, Mover(Last).sameFields);
    try Mover(Pair).check(.{ .a = 0xf1, .b = 0xf2 }, Mover(Pair).sameFields);
    try Mover(Small).check(.{ .a = 0xf1 }, Mover(Small).sameFields);
    try Mover(SmallMiddle).check(.{ .a = 1, .b = 0xfedc, .c = 3 }, Mover(SmallMiddle).sameFields);
    try Mover(SmallLast).check(.{ .a = 0xfedcba9876543210, .b = 0xf1, .c = 3 }, Mover(SmallLast).sameFields);
}

test "copy, pass and return structs with more tail padding than 16 bytes" {
    try Mover(Wide32).check(.{ .a = 0xfedcba98, .b = 0x99 }, Mover(Wide32).sameFields);
    try Mover(Wide64).check(.{ .a = 0xfedcba9876543210, .b = 0x9988 }, Mover(Wide64).sameFields);
}

test "copy, pass and return nested structs with over-aligned fields" {
    try Mover(Nested).check(.{ .a = .{ .a = 0xfedcba98, .b = 0x9988 }, .b = 0x77 }, Mover(Nested).sameFields);
    try Mover(NestedDeep).check(.{
        .a = 1,
        .b = .{ .c = .{ .a = 0xf2 }, .d = 0xf3f4 },
        .e = 5,
    }, Mover(NestedDeep).sameFields);
    try Mover([2]First).check(.{
        .{ .a = 0xfedcba98, .b = 0x9988 },
        .{ .a = 0x12345678, .b = 0x7766 },
    }, Mover([2]First).sameFields);
}

test "copy, pass and return unions with an over-aligned field" {
    try Mover(Bare).check(.{ .b = 0xfedc }, struct {
        fn equal(a: Bare, b: Bare) !void {
            try expectEqual(a.b, b.b);
        }
    }.equal);
    try Mover(TaggedUnion).check(.{ .a = 0xfedcba98 }, Mover(TaggedUnion).sameFields);
    try Mover(TaggedUnion).check(.{ .b = 0xf1 }, Mover(TaggedUnion).sameFields);
}

test "copies of values with an over-aligned field keep their padding" {
    // The language does not promise this, see value_padding.zig.
    if (builtin.zig_backend != .stage2_x86_64 and builtin.zig_backend != .stage2_aarch64) return error.SkipZigTest;

    try Mover(First).checkPadding();
    try Mover(Only).checkPadding();
    try Mover(Wide32).checkPadding();
    try Mover(Wide64).checkPadding();
    try Mover(Small).checkPadding();
    try Mover(SmallMiddle).checkPadding();
    try Mover(SmallLast).checkPadding();
    try Mover([2]First).checkPadding();
    try Mover(Bare).checkPadding();
}
