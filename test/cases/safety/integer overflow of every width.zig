const std = @import("std");

/// The panic handler goes on with the next case, so that one program covers them all.
var next_case: usize = 0;

pub fn panic(message: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    if (!std.mem.eql(u8, message, "integer overflow")) std.process.exit(1);
    next_case += 1;
    runNextCase();
}

fn runNextCase() noreturn {
    if (next_case == cases.len) std.process.exit(0);
    cases[next_case]();
    std.process.exit(2); // it did not panic
}

pub fn main() !void {
    runNextCase();
}

const types = .{
    u7,   i7,   u8,   i8,   u15,  i15,  u16, i16, u24,  i24,  u31,  i31,  u32,  i32,
    u33,  i33,  u63,  i63,  u64,  i64,  u65, i65, u100, i100, u127, i127, u128, i128,
    u129, i129, u192, i192, u256, i256,
};

const cases = cases: {
    @setEvalBranchQuota(10_000);
    var list: []const *const fn () void = &.{};
    for (types) |T| {
        const max = std.math.maxInt(T);
        const min = std.math.minInt(T);
        const root = @as(T, 1) << (@bitSizeOf(T) + 1) / 2;
        list = list ++ .{
            add(T, max, 1),   add(T, 1, max),     add(T, max, max),
            sub(T, min, 1),   sub(T, min, max),   mul(T, max, 2),
            mul(T, max, max), mul(T, root, root),
        };
        if (min != 0) list = list ++ .{
            add(T, min, -1), add(T, min, min), sub(T, 0, min), sub(T, max, -1), mul(T, min, -1), mul(T, -1, min),
        } else list = list ++ .{
            sub(T, 0, max), sub(T, max - 1, max),
        };
    }
    for (.{ u8, i32, u64 }) |T| {
        const V = @Vector(3, T);
        const max = std.math.maxInt(T);
        const min = std.math.minInt(T);
        list = list ++ .{
            add(V, .{ 0, 0, max }, .{ 1, 1, 1 }),
            sub(V, .{ 1, min, 1 }, .{ 1, 1, 1 }),
            mul(V, .{ max, 1, 1 }, .{ 2, 1, 1 }),
        };
    }
    break :cases list[0..list.len].*;
};

fn add(comptime T: type, comptime lhs: T, comptime rhs: T) *const fn () void {
    return &struct {
        fn run() void {
            var a = lhs;
            var b = rhs;
            _ = .{ &a, &b };
            consume(T, a + b);
        }
    }.run;
}

fn sub(comptime T: type, comptime lhs: T, comptime rhs: T) *const fn () void {
    return &struct {
        fn run() void {
            var a = lhs;
            var b = rhs;
            _ = .{ &a, &b };
            consume(T, a - b);
        }
    }.run;
}

fn mul(comptime T: type, comptime lhs: T, comptime rhs: T) *const fn () void {
    return &struct {
        fn run() void {
            var a = lhs;
            var b = rhs;
            _ = .{ &a, &b };
            consume(T, a * b);
        }
    }.run;
}

noinline fn consume(comptime T: type, value: T) void {
    _ = value;
}

// run
// backend=selfhosted,llvm
// target=x86_64-linux,aarch64-linux
