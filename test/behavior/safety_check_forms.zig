//! Values right at the limit of a safety check, which must not panic, and the code around checks.
//! `test/cases/safety/checks of every form.zig` has the values which must.

const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

noinline fn cast(comptime To: type, value: anytype) To {
    return @intCast(value);
}

test "integer casts up to the limits of the destination" {
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest; // TODO: negative values cast to i33 are wrong
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    @setEvalBranchQuota(100_000);
    const ints = .{ u1, i2, u7, i7, u8, i8, u9, i15, u16, i16, u31, i31, u32, i32, u33, i33, u63, i63, u64, i64, u65, i100, u128, i128 };
    inline for (ints) |From| inline for (ints) |To| {
        const max = @min(std.math.maxInt(From), std.math.maxInt(To));
        const min = @max(std.math.minInt(From), std.math.minInt(To));
        inline for (.{ min, min + 1, min / 2, 0, 1, max / 2, max - 1, max }) |value| {
            try expectEqual(value, cast(To, @as(From, value)));
        }
    };
}

noinline fn mul(comptime T: type, value: T, comptime factor: T) T {
    return value * factor;
}

test "multiplication by a constant up to the limit" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    @setEvalBranchQuota(100_000);
    inline for (.{ u7, i7, u8, i8, u15, u16, i16, u24, u31, u32, i32, u33, i33, u63, u64, i64, u65, u128 }) |T| {
        const max = std.math.maxInt(T);
        inline for (.{ 0, 1, 2, 3, 8, 10, 24, 32, 63 }) |factor| {
            inline for (.{ 0, 1, 2, max / @max(factor, 1) - 1, max / @max(factor, 1) }) |value| {
                if (value * factor <= max) {
                    try expectEqual(value * factor, mul(T, value, factor));
                    try expectEqual(value * factor, struct {
                        noinline fn commuted(x: T) T {
                            return factor * x;
                        }
                    }.commuted(value));
                }
            }
        }
    }
}

test "repeated checks in branches and loops" {
    const S = struct {
        noinline fn sum(a: []const u32, i: usize, flag: bool) u32 {
            var total = a[i];
            if (flag) {
                total += a[i] * 10;
                for (0..3) |k| total += a[i] + a[k];
            } else total += a[i] * 100;
            return total + a[i];
        }
        noinline fn swap(a: []u32, i: usize, j: usize) void {
            const old = a[i];
            a[i] = a[j];
            a[j] = old;
        }
    };
    var array = [_]u32{ 1, 2, 3, 4 };
    try expectEqual(4 + 40 + 12 + 6 + 4, S.sum(&array, 3, true));
    try expectEqual(4 + 400 + 4, S.sum(&array, 3, false));
    S.swap(&array, 0, 3);
    try expectEqual([4]u32{ 4, 2, 3, 1 }, array);
}

const Error = error{ Low, High };

noinline fn half(x: u32) Error!u32 {
    if (x == 1) return error.Low;
    if (x > 100) return error.High;
    return x / 2;
}

test "cold branches which continue" {
    const S = struct {
        noinline fn run(x: u32, log: *[3]u32) Error!u32 {
            errdefer log[0] += 1;
            var y = try half(x);
            if (y == 7) {
                @branchHint(.cold);
                log[1] += y;
                y += 100;
            }
            const z = half(y) catch |err| switch (err) {
                error.Low => 50,
                error.High => blk: {
                    @branchHint(.cold);
                    log[2] += 1;
                    break :blk y;
                },
            };
            return z + switch (x) {
                2 => 1000,
                4 => blk: {
                    @branchHint(.cold);
                    break :blk y * 2000;
                },
                6 => 3000,
                8 => 4000,
                else => blk: {
                    @branchHint(.cold);
                    if (x == 90) return error.Low;
                    break :blk 0;
                },
            };
        }

        noinline fn both(x: u32) u32 {
            var result: u32 = 1;
            for (0..x) |i| {
                if (i % 3 == 0) {
                    @branchHint(.cold);
                    if (i == 6) continue;
                    result += 10;
                } else {
                    @branchHint(.cold);
                    if (i == 7) break;
                    result += 100;
                }
                result *= 2;
            }
            return result;
        }
    };
    var log: [3]u32 = @splat(0);
    try expectError(error.Low, S.run(1, &log));
    try expectError(error.High, S.run(101, &log));
    try expectEqual([3]u32{ 2, 0, 0 }, log);
    try expectEqual(107, try S.run(14, &log));
    try expectEqual([3]u32{ 2, 7, 1 }, log);
    try expectEqual(1050, try S.run(2, &log));
    try expectEqual(4001, try S.run(4, &log));
    try expectEqual(4002, try S.run(8, &log));
    try expectEqual(10, try S.run(20, &log) + 5);
    try expectError(error.Low, S.run(90, &log));
    try expectEqual([3]u32{ 3, 7, 1 }, log);
    try expectEqual(1, S.both(0));
    try expectEqual(22, S.both(1));
    try expectEqual((22 + 100) * 2, S.both(2));
    try expectEqual(S.both(6), S.both(20));
}

const expectError = std.testing.expectError;

test "cold branch right behind another one" {
    const S = struct {
        // Not marked inline, so that the operand of `try` is only known after semantic analysis.
        fn increment(value: Error!u32) Error!u32 {
            return try value + 1;
        }
        noinline fn run(x: u32) Error!u32 {
            if (x > 3) return increment(error.High);
            if (try half(x) == 1) return increment(error.Low);
            return increment(x);
        }
        noinline fn inlined(x: u32) Error!u32 {
            _ = try half(x);
            _ = try increment(error.High);
            return 5;
        }
    };
    try expectError(error.High, S.run(4));
    try expectError(error.Low, S.run(2));
    try expectError(error.Low, S.run(1));
    try expectEqual(1, S.run(0));
    try expectError(error.High, S.inlined(8));
    try expectError(error.Low, S.inlined(1));
}

test "cold branch which ends in a loop" {
    const S = struct {
        noinline fn run(a: []const u32, flag: bool, value: Error!u32) u32 {
            var sum: u32 = 0;
            if (flag) {
                sum += 1000;
            } else {
                @branchHint(.cold);
                for (a) |x| {
                    sum += x;
                    sum += value catch continue;
                }
            }
            return sum * 2;
        }
        noinline fn both(a: []const u32, flag: bool) u32 {
            var sum: u32 = 0;
            if (flag) {
                @branchHint(.cold);
                for (a) |x| sum += x;
            } else {
                @branchHint(.cold);
                for (a) |x| sum += 10 * x;
            }
            return sum + a[0];
        }
    };
    try expectEqual(2 * 27, S.run(&.{ 1, 2, 3 }, false, 7));
    try expectEqual(2 * 6, S.run(&.{ 1, 2, 3 }, false, error.Low));
    try expectEqual(2000, S.run(&.{ 1, 2, 3 }, true, 7));
    try expectEqual(0, S.run(&.{}, false, 7));
    try expectEqual(7, S.both(&.{ 1, 2, 3 }, true));
    try expectEqual(61, S.both(&.{ 1, 2, 3 }, false));
}

test "only cold code" {
    const S = struct {
        noinline fn choose(x: u32) u32 {
            @branchHint(.cold);
            if (x < 5) {
                @branchHint(.cold);
                return x + 1;
            } else {
                @branchHint(.cold);
                return x - 1;
            }
        }
    };
    try expectEqual(5, S.choose(4));
    try expectEqual(4, S.choose(5));
}

test "discarded checked results" {
    const S = struct {
        noinline fn run(a: []const u8, i: usize, x: i64) usize {
            _ = a[i];
            _ = @as(u8, @intCast(x));
            _ = i * 8;
            return a.len;
        }
    };
    try expect(S.run("abc", 2, 255) == 3);
}
