//! Switches of several shapes, and checks of the machine code that they become.

const builtin = @import("builtin");
const std = @import("std");

pub noinline fn dense(x: u8, y: u32) u32 {
    return switch (x) {
        0 => y +% 1,
        1 => y *% 3,
        2 => y ^ 77,
        3 => y -% 9,
        4 => y << 1,
        5 => y >> 2,
        6 => ~y,
        7 => y *% 5,
        9 => y | 8,
        10 => y & 0xff,
        11 => y *% y,
        else => 0,
    };
}

const Tag = enum(i16) { a = -4, b, c, d, e = 1, f, g, h };
const Tagged = union(Tag) { a: u32, b: u32, c, d: u8, e, f: u32, g, h };

/// Every value is in a prong, so nothing is out of range.
pub noinline fn tagged(x: *const Tagged) u32 {
    return switch (x.*) {
        .a => |v| v +% 1,
        .b => |v| v *% 3,
        .c => 5,
        .d => |v| v,
        .e => 8,
        .f => |v| v ^ 1,
        .g => 11,
        .h => 12,
    };
}

pub noinline fn sparse(x: u16) u32 {
    return switch (x) {
        12000 => 6,
        1 => 10,
        3 => 21,
        77 => 5,
        300 => 9,
        900...950 => 13,
        1500 => 2,
        32770 => 4,
        2004 => 77,
        5000 => 91,
        7000 => 3,
        9000 => 8,
        else => 0,
    };
}

/// A small interpreter with more live values than registers.
pub noinline fn interpret(code: []const u8, start: u64) u64 {
    var a = start;
    var b = start ^ 1;
    var c = start ^ 2;
    var d = start ^ 3;
    var e = start ^ 4;
    var f = start ^ 5;
    var g = start ^ 6;
    var h = start ^ 7;
    var i = start ^ 8;
    var j = start ^ 9;
    var k = start ^ 10;
    var l = start ^ 11;
    var pc: usize = 0;
    return loop: switch (code[pc]) {
        10 => {
            a +%= b *% c;
            pc += 1;
            continue :loop code[pc];
        },
        11 => {
            b +%= c *% d;
            pc += 1;
            continue :loop code[pc];
        },
        12 => {
            c ^= d +% e;
            d ^= f *% 3;
            pc += 1;
            continue :loop code[pc];
        },
        13 => {
            e -%= f ^ g;
            f +%= h;
            pc += 1;
            continue :loop code[pc];
        },
        14 => {
            g +%= h *% i;
            h ^= j;
            pc += 1;
            continue :loop code[pc];
        },
        15 => {
            i +%= j ^ k;
            j -%= l;
            pc += 1;
            continue :loop code[pc];
        },
        16 => {
            k +%= l *% a;
            l ^= a;
            pc += 1;
            continue :loop code[pc];
        },
        17 => a ^ b ^ c ^ d ^ e ^ f ^ g ^ h ^ i ^ j ^ k ^ l,
        else => 0,
    };
}

const Counts = struct {
    /// Jumps through a table: `jmp [index * 8 + address]`.
    absolute: u32 = 0,
    /// Jumps to a register.
    relative: u32 = 0,
    /// Conditional jumps for less or greater.
    ordered: u32 = 0,
};

/// Good enough for the functions here, the operands could also look like one of these instructions.
fn count(code: []const u8) Counts {
    var counts: Counts = .{};
    for (code[0 .. code.len - 3], code[1 .. code.len - 2], code[2 .. code.len - 1]) |a, b, c| {
        if (a == 0xff and b == 0x24 and c & 0xc7 == 0xc5) counts.absolute += 1;
        if (a == 0xff and b & 0xf8 == 0xe0) counts.relative += 1;
        if (a == 0x0f) switch (b) {
            0x82, 0x83, 0x86, 0x87, 0x8c...0x8f => counts.ordered += 1,
            else => {},
        };
        switch (a) {
            0x72, 0x73, 0x76, 0x77, 0x7c...0x7f => counts.ordered += 1,
            else => {},
        }
    }
    return counts;
}

fn codeOf(function: anytype) []const u8 {
    return @as([*]const u8, @ptrCast(function))[0..160];
}

fn check(ok: bool, name: []const u8) !void {
    if (ok) return;
    std.debug.print("{s} is wrong\n", .{name});
    return error.TestFailed;
}

pub const Table = enum { absolute, relative };

pub fn run(table: Table) !void {
    for ([_]u32{ 0, 1, 12345, 0xffffffff }) |y| {
        const results = [_]u32{ y +% 1, y *% 3, y ^ 77, y -% 9, y << 1, y >> 2, ~y, y *% 5, 0, y | 8, y & 0xff, y *% y };
        for (0..256) |x| try check(dense(@intCast(x), y) == if (x < results.len) results[x] else 0, "dense");
    }
    const unions = [_]Tagged{ .{ .a = 1 }, .{ .b = 2 }, .c, .{ .d = 7 }, .e, .{ .f = 8 }, .g, .h };
    for (&unions, [_]u32{ 2, 6, 5, 7, 8, 9, 11, 12 }) |*x, result| try check(tagged(x) == result, "tagged");
    for (0..65536) |x| try check(sparse(@intCast(x)) == @as(u32, switch (x) {
        1 => 10,
        3 => 21,
        77 => 5,
        300 => 9,
        900...950 => 13,
        1500 => 2,
        2004 => 77,
        5000 => 91,
        7000 => 3,
        9000 => 8,
        12000 => 6,
        32770 => 4,
        else => 0,
    }), "sparse");

    const code = [_]u8{ 10, 12, 11, 16, 13, 15, 14, 10, 11, 12, 13, 14, 15, 16, 16, 10, 17 };
    try check(interpret(&code, 12345) == comptime interpret(&code, 12345), "interpret");
    try check(interpret(&.{ 10, 255 }, 1) == 0, "interpret");
    try check(interpret(&.{ 10, 9 }, 1) == 0, "interpret");

    if (builtin.zig_backend != .stage2_x86_64) return;
    for ([_][]const u8{ codeOf(&dense), codeOf(&tagged) }) |function| {
        const counts = count(function);
        try check(switch (table) {
            .absolute => counts.absolute == 1,
            .relative => counts.relative == 1 and counts.absolute == 0,
        }, "the code for a dense switch");
    }
    try check(count(codeOf(&sparse)).ordered >= 3, "the code for a sparse switch");
}
