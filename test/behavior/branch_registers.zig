//! Branches with more live values than registers: a value that the branch
//! displaces must be reloaded on every path.

const std = @import("std");
const builtin = @import("builtin");
const expectEqual = std.testing.expectEqual;

const max = 36;

/// Loads `count` values, branches in `Choice.pick`, and stores the values
/// after it. Around the number of registers of the target, one of the counts
/// leaves no register free at the branch.
fn Around(comptime Choice: type, comptime count: usize) type {
    return struct {
        noinline fn run(p: *const [max]u64, arg: *const Choice.Arg, out: *[max + 1]u64) void {
            level(0, p, arg, out, 0, 0, 0);
        }
        inline fn level(
            comptime i: usize,
            p: *const [max]u64,
            arg: *const Choice.Arg,
            out: *[max + 1]u64,
            a: u64,
            b: u64,
            c: u64,
        ) void {
            if (i == count) return Choice.pick(arg.*, &out[max], a, b, c);
            const value = p[i] +% i;
            level(i + 1, p, arg, out, if (i == 4) value else a, if (i == 5) value else b, if (i == 6) value else c);
            out[i] = value;
        }
    };
}

fn check(comptime Choice: type, args: []const Choice.Arg) !void {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    var p: [max]u64 = undefined;
    for (&p, 1..) |*value, i| value.* = @as(u64, i) *% 0x9e3779b97f4a7c15;
    inline for (8..max) |count| for (args) |arg| {
        var out: [max + 1]u64 = @splat(0);
        Around(Choice, count).run(&p, &arg, &out);
        for (p[0..count], out[0..count], 0..) |value, copy, i| try expectEqual(value +% i, copy);
        var expected: u64 = 0;
        Choice.pick(arg, &expected, p[4] +% 4, p[5] +% 5, p[6] +% 6);
        try expectEqual(expected, out[max]);
    };
}

test "switch with a compare chain under register pressure" {
    const Choice = struct {
        const Arg = u32;
        inline fn pick(arg: Arg, dst: *u64, a: u64, b: u64, c: u64) void {
            switch (arg) {
                0, 5 => dst.* = a,
                90...100 => dst.* = b,
                7000 => dst.* = c,
                else => {},
            }
        }
    };
    try check(Choice, &.{ 0, 5, 6, 89, 90, 95, 100, 101, 7000, 7001 });
}

test "exhaustive switch under register pressure" {
    const Tag = enum(u8) { none, value, number };
    const Choice = struct {
        const Arg = Tag;
        inline fn pick(arg: Arg, dst: *u64, a: u64, b: u64, c: u64) void {
            switch (arg) {
                .value => dst.* = a,
                .none => dst.* = b,
                .number => dst.* = c,
            }
        }
    };
    try check(Choice, &.{ .none, .value, .number });
}

test "switch with a branch table under register pressure" {
    const Choice = struct {
        const Arg = u32;
        inline fn pick(arg: Arg, dst: *u64, a: u64, b: u64, c: u64) void {
            switch (arg) {
                10 => dst.* = a,
                11 => dst.* = b,
                12 => dst.* = c,
                13 => dst.* = 13,
                14 => dst.* = 14,
                15 => {},
                16 => dst.* = b,
                17 => dst.* = c,
                else => {},
            }
        }
    };
    try check(Choice, &.{ 0, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 1 << 31 });
}

test "switch on a wide integer under register pressure" {
    const big = 1 << 90;
    const Choice = struct {
        const Arg = u128;
        inline fn pick(arg: Arg, dst: *u64, a: u64, b: u64, c: u64) void {
            switch (arg) {
                1, big, big + 5 => dst.* = a,
                7, 9 => dst.* = b,
                big * 2...big * 3 => dst.* = c,
                else => {},
            }
        }
    };
    try check(Choice, &.{ 0, 1, 7, 8, 9, big - 1, big, big + 1, big + 5, big * 2 - 1, big * 2, big * 3, big * 3 + 1 });
}

noinline fn double(value: *u64) void {
    value.* *%= 2;
}

test "switch on a wide integer with calls in its prongs" {
    const Choice = struct {
        const Arg = u128;
        inline fn pick(arg: Arg, dst: *u64, a: u64, b: u64, c: u64) void {
            switch (arg) {
                1, 1 << 90 => {
                    dst.* = a;
                    double(dst);
                    dst.* +%= b;
                },
                7...9 => {
                    dst.* = c ^ b;
                    double(dst);
                    dst.* +%= a;
                    double(dst);
                },
                20, 1 << 91 => {
                    dst.* = b;
                    double(dst);
                },
                else => {},
            }
        }
    };
    try check(Choice, &.{ 0, 1, 1 << 90, 6, 7, 8, 9, 10, 20, 1 << 91 });
}

test "labeled switch under register pressure" {
    const Choice = struct {
        const Arg = u32;
        inline fn pick(arg: Arg, dst: *u64, a: u64, b: u64, c: u64) void {
            state: switch (arg) {
                1000 => {
                    dst.* = a;
                    continue :state 3;
                },
                3 => {
                    dst.* = b;
                    continue :state 77;
                },
                77 => {
                    dst.* = c;
                    continue :state if (arg == 77) 500 else 4;
                },
                500 => {},
                else => dst.* = a,
            }
        }
    };
    try check(Choice, &.{ 1000, 3, 77, 500, 4 });
}

test "@tagName under register pressure" {
    const Tag = enum(u32) { first = 5, second = 70000, third = 0x12345678, last = 9 };
    const Choice = struct {
        const Arg = Tag;
        inline fn pick(arg: Arg, dst: *u64, a: u64, b: u64, c: u64) void {
            _ = .{ a, b, c };
            dst.* = @tagName(arg).len;
        }
    };
    try check(Choice, &.{ .first, .second, .third, .last });
}

test "@tagName of a wide enum under register pressure" {
    const Tag = enum(u128) { first = 5, second = 1 << 90, third = 0x12345678 << 70, last = 9 };
    const Choice = struct {
        const Arg = Tag;
        inline fn pick(arg: Arg, dst: *u64, a: u64, b: u64, c: u64) void {
            _ = .{ a, b, c };
            dst.* = @tagName(arg)[1];
        }
    };
    try check(Choice, &.{ .first, .second, .third, .last });
}

test "wide integer to enum under register pressure" {
    const Tag = enum(u128) { first = 5, second = 1 << 90, third = 0x12345678 << 70, last = 9 };
    const Choice = struct {
        const Arg = u128;
        inline fn pick(arg: Arg, dst: *u64, a: u64, b: u64, c: u64) void {
            _ = .{ b, c };
            @setRuntimeSafety(true);
            const tag: Tag = @fromBackingInt(arg);
            dst.* = a;
            if (tag == .second) dst.* = 1;
        }
    };
    try check(Choice, &.{ 5, 1 << 90, 0x12345678 << 70, 9 });
}

const Inner = struct { a: u128, b: u8, c: u16, d: u32, e: u33 };
const Variant = struct { index: u8, value: union { word: u32, byte: ?u8 } };
const Large = struct {
    a: anyerror,
    b: u128,
    c: error{ First, Second }!Inner,
    d: error{ First, Second }!u32,
    e: Variant,
};

fn unwrapOr(value: error{Other}!Large, other: Large) Large {
    return value catch other;
}
fn select(first: bool, a: Large, b: Large) Large {
    return if (first) a else b;
}
noinline fn selectLarge(out: *Large, p: *const [2]Large, q: *const error{Other}!Large, bits: u64) void {
    out.* = select(bits & 4 != 0, p[0], unwrapOr(q.*, p[1]));
}

fn large(number: u32) Large {
    return .{
        .a = if (number == 1) error.Some else error.Thing,
        .b = @as(u128, number) << 99,
        .c = if (number == 2) error.First else .{ .a = number, .b = 2, .c = 0xfff3, .d = number + 4, .e = 0x1fffffff5 },
        .d = if (number == 3) error.Second else number + 6,
        .e = .{ .index = 7, .value = .{ .word = number + 8 } },
    };
}

fn expectLarge(expected: Large, actual: Large) !void {
    try expectEqual(expected.a, actual.a);
    try expectEqual(expected.b, actual.b);
    try expectEqual(expected.c, actual.c);
    try expectEqual(expected.d, actual.d);
    try expectEqual(expected.e.index, actual.e.index);
    try expectEqual(expected.e.value.word, actual.e.value.word);
}

test "choose between large structs with many small parts" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const p: [2]Large = .{ large(1), large(2) };
    for ([_]error{Other}!Large{ large(3), error.Other }) |q| for ([_]u64{ 0, 4 }) |bits| {
        var out: Large = undefined;
        selectLarge(&out, &p, &q, bits);
        try expectLarge(if (bits & 4 != 0) p[0] else q catch p[1], out);
    };
}
