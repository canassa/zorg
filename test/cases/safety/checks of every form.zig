const std = @import("std");

/// The panic handler goes on with the next case, so that one program covers them all.
var next_case: usize = 0;

pub fn panic(message: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    if (!std.mem.startsWith(u8, message, cases[next_case].message)) std.process.exit(1);
    next_case += 1;
    runNextCase();
}

fn runNextCase() noreturn {
    if (next_case == cases.len) std.process.exit(0);
    cases[next_case].run();
    std.process.exit(2); // it did not panic
}

pub fn main() !void {
    runNextCase();
}

const Case = struct { message: []const u8, run: *const fn () void };

const cases = cases: {
    @setEvalBranchQuota(100_000);
    var list: []const Case = &.{};
    const ints = .{ u1, i2, u7, i7, u8, i8, u9, i15, u16, i16, u31, i31, u32, i32, u33, i33, u63, i63, u64, i64, u65, i100, u128, i128 };
    for (ints) |From| for (ints) |To| {
        const max = std.math.maxInt(To);
        const min = std.math.minInt(To);
        if (max < std.math.maxInt(From)) {
            list = list ++ .{ cast(From, To, max + 1), cast(From, To, std.math.maxInt(From)) };
        }
        if (min > std.math.minInt(From)) {
            list = list ++ .{ cast(From, To, min - 1), cast(From, To, std.math.minInt(From)) };
        }
    };
    for (.{ u7, u8, u16, u31, u32, u33, u63, u64, u128 }) |T| for (.{ 2, 3, 10, 64, 100 }) |factor| {
        const max = std.math.maxInt(T);
        list = list ++ .{ mul(T, max / factor + 1, factor), mul(T, max, factor) };
    };
    const oob = "index out of bounds";
    list = list ++ .{
        Case{ .message = oob, .run = &secondIndex },
        Case{ .message = oob, .run = &indexAfterBranch },
        Case{ .message = oob, .run = &indexAfterLoop },
        Case{ .message = oob, .run = &otherSlice },
        Case{ .message = oob, .run = &changedIndex },
        Case{ .message = oob, .run = &afterManyChecks },
        Case{ .message = "attempt to use null value", .run = &changedOptional },
        Case{ .message = "attempt to unwrap error: Fail", .run = &unwrapError },
        Case{ .message = "reached unreachable code", .run = &unreachableProng },
        Case{ .message = "start index 3 is larger than end index 2", .run = &sliceStart },
        Case{ .message = "division by zero", .run = &divide },
    };
    break :cases list[0..list.len].*;
};

fn cast(comptime From: type, comptime To: type, comptime value: From) Case {
    return .{ .message = "integer does not fit in destination type", .run = &struct {
        fn run() void {
            consume(To, @as(To, @intCast(opaqueValue(From, value))));
        }
    }.run };
}

fn mul(comptime T: type, comptime value: T, comptime factor: T) Case {
    return .{ .message = "integer overflow", .run = &struct {
        fn run() void {
            consume(T, opaqueValue(T, value) * factor);
        }
    }.run };
}

noinline fn opaqueValue(comptime T: type, value: T) T {
    var copy = value;
    _ = &copy;
    return copy;
}

noinline fn consume(comptime T: type, value: T) void {
    _ = value;
}

noinline fn sumAt(a: []const u32, i: usize, j: usize) u32 {
    return a[i] + a[i] + a[j] + a[i];
}
fn secondIndex() void {
    consume(u32, sumAt(&.{ 1, 2, 3 }, 2, 3));
}

noinline fn inBranch(a: []const u32, i: usize, flag: bool) u32 {
    var sum: u32 = 0;
    if (flag) sum += a[i];
    return sum + a[i];
}
fn indexAfterBranch() void {
    consume(u32, inBranch(&.{ 1, 2, 3 }, 3, false));
}

noinline fn inLoop(a: []const u32, n: usize, i: usize) u32 {
    var sum: u32 = 0;
    for (0..n) |_| sum += a[i];
    return sum + a[i];
}
fn indexAfterLoop() void {
    consume(u32, inLoop(&.{ 1, 2, 3 }, 0, 3));
}

noinline fn twoSlices(a: []const u32, b: []const u32, i: usize) u32 {
    return a[i] + b[i];
}
fn otherSlice() void {
    consume(u32, twoSlices(&.{ 1, 2, 3 }, &.{ 1, 2 }, 2));
}

noinline fn moving(a: []const u32, start: usize) u32 {
    var i = start;
    const first = a[i];
    i += 1;
    return first + a[i];
}
fn changedIndex() void {
    consume(u32, moving(&.{ 1, 2, 3 }, 2));
}

noinline fn many(a: []const u32, i: usize, j: usize) u32 {
    var sum = a[i];
    {
        sum += a[j + 1] + a[j + 2] + a[j + 3] + a[j + 4] + a[j + 5];
        if (sum > 0) sum += a[j + 6] + a[j + 7] + a[j + 8] + a[j + 9] + a[j + 10];
    }
    return sum + a[i] + a[j] + a[j + 11];
}
fn afterManyChecks() void {
    consume(u32, many(&@as([11]u32, @splat(1)), 10, 0));
}

noinline fn unwrapTwice(p: *?u32) u32 {
    const first = p.*.?;
    p.* = null;
    return first + p.*.?;
}
fn changedOptional() void {
    var value: ?u32 = 4;
    consume(u32, unwrapTwice(&value));
}

noinline fn fails(flag: bool) error{Fail}!u32 {
    return if (flag) error.Fail else 1;
}
fn unwrapError() void {
    consume(u32, fails(true) catch |err| switch (err) {
        error.Fail => fails(true) catch unreachable,
    });
}

noinline fn prong(x: u32) u32 {
    return switch (x) {
        1 => 5,
        2 => 7,
        4 => 8,
        7 => 11,
        else => unreachable,
    };
}
fn unreachableProng() void {
    consume(u32, prong(3));
}

noinline fn cut(a: []const u32, start: usize, end: usize) []const u32 {
    return a[start..end];
}
fn sliceStart() void {
    consume(usize, cut(&.{ 1, 2, 3, 4 }, 3, 2).len);
}

fn divide() void {
    consume(u32, 100 / opaqueValue(u32, 0));
}

// run
// backend=selfhosted,llvm
// target=x86_64-linux
