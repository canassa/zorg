//! A `@Vector(len, bool)` that is made from the bits of an integer: by `@bitCast`, by a load, or because a call passes
//! or returns it that way. Every element has to follow its own bit, for lengths that are no power of two too.

const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;

fn Mask(comptime len: usize) type {
    return @Int(.unsigned, len);
}

fn Lane(comptime T: type) type {
    return @Int(.unsigned, @bitSizeOf(T));
}

/// Which way the condition takes to its use.
const Source = enum { bit_cast, bit_cast_ptr, param, result, load, field, not, from_bytes };

noinline fn returned(comptime len: usize, bits: Mask(len)) @Vector(len, bool) {
    return @bitCast(bits);
}

fn Holder(comptime len: usize) type {
    return struct { before: u8, cond: @Vector(len, bool), after: u8 };
}

fn Use(comptime T: type, comptime len: usize) type {
    return struct {
        const Cond = @Vector(len, bool);
        const Vec = @Vector(len, T);

        /// The results of all uses of one condition.
        const Result = struct {
            selected: [len]T,
            extended: [len]Lane(T),
            any: bool,
            all: bool,
            count: usize,
        };

        inline fn uses(cond: Cond, a: *const [len]T, b: *const [len]T) Result {
            const x: Vec = a.*;
            const y: Vec = b.*;
            const ones: @Vector(len, Lane(T)) = @splat(1);
            const zeros: @Vector(len, Lane(T)) = @splat(0);
            const counts: @Vector(len, u16) = @intFromBool(cond);
            return .{
                .selected = @select(T, cond, x, y),
                .extended = zeros -% @select(Lane(T), cond, ones, zeros),
                .any = @reduce(.Or, cond),
                .all = @reduce(.And, cond),
                .count = @reduce(.Add, counts),
            };
        }

        noinline fn bitCast(bits: Mask(len), a: *const [len]T, b: *const [len]T) Result {
            return uses(@bitCast(bits), a, b);
        }
        noinline fn bitCastPtr(bits: *const Mask(len), a: *const [len]T, b: *const [len]T) Result {
            return uses(@bitCast(bits.*), a, b);
        }
        noinline fn param(cond: Cond, a: *const [len]T, b: *const [len]T) Result {
            return uses(cond, a, b);
        }
        noinline fn result(bits: Mask(len), a: *const [len]T, b: *const [len]T) Result {
            return uses(returned(len, bits), a, b);
        }
        noinline fn load(cond: *const Cond, a: *const [len]T, b: *const [len]T) Result {
            return uses(cond.*, a, b);
        }
        noinline fn field(holder: Holder(len), a: *const [len]T, b: *const [len]T) Result {
            return uses(holder.cond, a, b);
        }
        noinline fn not(bits: Mask(len), a: *const [len]T, b: *const [len]T) Result {
            return uses(~@as(Cond, @bitCast(~bits)), a, b);
        }
        noinline fn fromBytes(bytes: @Vector(@divExact(len, 8), u8), a: *const [len]T, b: *const [len]T) Result {
            return uses(@bitCast(bytes), a, b);
        }

        fn run(source: Source, bits: Mask(len), a: *const [len]T, b: *const [len]T) ?Result {
            return switch (source) {
                .bit_cast => bitCast(bits, a, b),
                .bit_cast_ptr => bitCastPtr(&bits, a, b),
                .param => param(@bitCast(bits), a, b),
                .result => result(bits, a, b),
                .load => load(&@as(Cond, @bitCast(bits)), a, b),
                .field => field(.{ .before = 0xff, .cond = @bitCast(bits), .after = 0xff }, a, b),
                .not => not(bits, a, b),
                .from_bytes => if (len % 8 == 0) fromBytes(@bitCast(bits), a, b) else null,
            };
        }
    };
}

fn testMask(comptime T: type, comptime len: usize) !void {
    var a: [len]T = undefined;
    var b: [len]T = undefined;
    for (&a, &b, 0..) |*x, *y, i| {
        const n: Lane(T) = @truncate(i);
        x.* = if (@typeInfo(T) == .float) @floatFromInt(n) else n;
        y.* = if (@typeInfo(T) == .float) @floatFromInt(@as(u32, 1000) + n) else ~n;
    }
    var random: u64 = 0x9e3779b97f4a7c15;
    for (0..len + 6) |pattern| {
        var bits: Mask(len) = 0;
        for (0..len) |i| {
            random = random *% 0xd1342543de82ef95 +% 1;
            // One bit alone shows best which elements follow it.
            const set = if (pattern < len) i == pattern else if (pattern == len) true else pattern != len + 1 and random >> 63 != 0;
            if (set) bits |= @as(Mask(len), 1) << @intCast(i);
        }
        for (std.enums.values(Source)) |source| {
            // With optimization LLVM counts the last element of the negated condition the wrong way there.
            if (builtin.zig_backend == .stage2_llvm and builtin.cpu.arch == .aarch64 and
                len == 65 and source == .not) continue; // TODO
            const result = Use(T, len).run(source, bits, &a, &b) orelse continue;
            for (0..len) |i| {
                const set = bits >> @intCast(i) & 1 != 0;
                try expect(result.selected[i] == if (set) a[i] else b[i]);
                try expect(result.extended[i] == if (set) @as(Lane(T), std.math.maxInt(Lane(T))) else 0);
            }
            try expect(result.any == (bits != 0));
            try expect(result.all == (bits == std.math.maxInt(Mask(len))));
            try expect(result.count == @popCount(bits));
        }
    }
}

fn testLengths(comptime T: type) !void {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest; // TODO: "unsupported dynamic vector element"
    inline for (.{ 8, 9, 12, 15, 16, 17, 24, 31, 32, 33, 40, 48, 63, 64, 65, 96, 127, 128 }) |len| try testMask(T, len);
}

test "condition of u8 elements made from bits" {
    try testLengths(u8);
}

test "condition of u16 elements made from bits" {
    try testLengths(u16);
}

test "condition of u32 elements made from bits" {
    try testLengths(u32);
}

test "condition of u64 elements made from bits" {
    try testLengths(u64);
}

test "condition of f32 elements made from bits" {
    try testLengths(f32);
}

test "condition of f64 elements made from bits" {
    try testLengths(f64);
}
