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
    const overflow = "integer overflow";
    const no_fit = "integer does not fit in destination type";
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
    const three = conditions.three;
    const max = std.math.maxInt(usize);
    list = list ++ .{
        condition(oob, conditions.changedInBody, .{three}),
        condition(oob, conditions.changedInInnerLoop, .{three}),
        condition(oob, conditions.changedInBranch, .{ three, 2, true }),
        condition(oob, conditions.changedByPointer, .{ three, 2 }),
        condition(oob, conditions.changedByCall, .{ three, 2 }),
        condition(oob, conditions.changedLength, .{ &conditions.slice, 2 }),
        condition(oob, conditions.lengthChangedByCall, .{1}),
        condition(oob, conditions.limitFromMemory, .{ three, 2 }),
        condition(oob, conditions.otherLength, .{ three, three[0..2] }),
        condition(oob, conditions.greaterLimit, .{three[0..3]}),
        condition(oob, conditions.wrapAdd, .{ three, max }),
        condition(oob, conditions.wrapSub, .{ three, 3 }),
        condition(oob, conditions.truncated, .{ three, 1 << 32 }),
        condition(no_fit, conditions.negativeIndex, .{ three, -1 }),
        condition(no_fit, conditions.countDown, .{three}),
        condition(no_fit, conditions.countDownTooFar, .{three}),
        condition(oob, conditions.onlyLowerLimit, .{ three, 3 }),
        condition(oob, conditions.bitCast, .{ three[0..3], -1 }),
        condition(oob, conditions.reversed, .{ three, 3 }),
        condition(oob, conditions.reversedExit, .{ three, 4 }),
        condition(oob, conditions.offByOne, .{ three, 3 }),
        condition(oob, conditions.afterLoop, .{three}),
        condition(oob, conditions.either, .{ three, 3, true }),
        condition(oob, conditions.notBoth, .{ three, 3, true }),
        condition(oob, conditions.eitherBit, .{ three, 3, true }),
        condition(oob, conditions.notBothBits, .{ three, 3, false }),
        condition(oob, conditions.negated, .{ three, 3 }),
        condition(oob, conditions.afterOneSide, .{ three, 3, true }),
        condition(oob, conditions.otherWayOut, .{ three, 3, true }),
        condition(oob, conditions.afterBothSides, .{ three, 3 }),
        condition(oob, conditions.otherProng, .{ three, 2 }),
        condition(oob, conditions.reassigned, .{ three, three[0..2], 2 }),
        condition(no_fit, conditions.narrow, .{ u32, u8, .{ 0, 256 }, 256 }),
        condition(no_fit, conditions.narrow, .{ i32, u8, .{ -1, 255 }, -1 }),
        condition(no_fit, conditions.narrow, .{ i32, i8, .{ -129, 127 }, -129 }),
        condition(no_fit, conditions.narrow, .{ i64, i8, .{ -128, 128 }, 128 }),
        condition(no_fit, conditions.narrow, .{ u64, i64, .{ 0, 1 << 63 }, 1 << 63 }),
        condition(no_fit, conditions.narrow, .{ i64, u64, .{ -1, 5 }, -1 }),
        condition(no_fit, conditions.narrow, .{ i128, u64, .{ -1, 5 }, -1 }),
        condition(no_fit, conditions.narrow, .{ u128, u64, .{ 0, 1 << 64 }, 1 << 64 }),
        condition(overflow, sums.belowPlus, .{ u64, 2, max - 1, max }),
        condition(overflow, sums.belowPlus, .{ u8, 2, 254, 255 }),
        condition(overflow, sums.belowPlus, .{ i32, 2, std.math.maxInt(i32) - 1, std.math.maxInt(i32) }),
        condition(overflow, sums.belowPlus, .{ i8, -1, -128, 5 }),
        condition(overflow, sums.belowPlus, .{ u128, 2, std.math.maxInt(u128) - 1, std.math.maxInt(u128) }),
        condition(overflow, sums.atMostPlusOne, .{ max, max }),
        condition(overflow, sums.belowWider, .{ 255, 1000 }),
        condition(overflow, sums.aboveMinus, .{ i8, 2, -127, -128 }),
        condition(overflow, sums.aboveMinus, .{ u8, 2, 1, 0 }),
        condition(overflow, sums.notEqualMinusOne, .{ u8, 1, 0 }),
        condition(overflow, sums.notEqualMinusOne, .{ i8, 0, -128 }),
        condition(overflow, sums.notEqualPlusOne, .{ u8, 254, 255 }),
        condition(overflow, sums.notEqualPlusOne, .{ i8, -1, 127 }),
        condition(overflow, sums.zeroMinusOne, .{0}),
        condition(overflow, sums.minusLarger, .{ 3, 2 }),
        condition(overflow, sums.minusNegative, .{ 100, -100 }),
        condition(overflow, sums.twice, .{ max - 1, max }),
        condition(overflow, sums.inLoop, .{ 3, 5 }),
        condition(overflow, sums.afterCast, .{255}),
        condition(overflow, sums.wideByte, .{ 65281, 255 }),
        condition(overflow, sums.negativeSum, .{-1}),
        condition(overflow, sums.fromConstant, .{ 5, 6 }),
        condition(overflow, sums.belowMinusOne, .{ u8, 200, 0 }),
        condition(overflow, sums.belowMinusOne, .{ i8, 100, -128 }),
        condition(oob, sums.atLength, .{three}),
        condition(oob, sums.afterEarlyExit, .{ three, 3, true }),
        condition(oob, sums.afterBranchInBlock, .{ three, 3, true }),
        condition(oob, chains.notStrict, .{ three, 3, 3 }),
        condition(oob, chains.otherDirection, .{ three, 3, 4 }),
        condition(oob, chains.gap, .{ three, 3, 4, 2 }),
        condition(oob, chains.changedBetween, .{ three, 1, 2 }),
        condition(oob, chains.limitChanged, .{ three, 2, 2 }),
        condition(oob, chains.unequalLengths, .{ three, three[0..2], 2 }),
        condition(oob, chains.equalInOneBranch, .{ three, three[0..2], 2 }),
        condition(oob, chains.equalInOtherBranch, .{ three, three[0..2], 2 }),
        condition(oob, chains.numbers, .{ three, 3 }),
        condition(oob, chains.long, .{ three, 3, 3, 3, 3 }),
        condition(no_fit, chains.negative, .{ three, -1, 2 }),
        condition(overflow, chains.minusLarger, .{ 1, 2, 3 }),
        condition(overflow, chains.plusOne, .{ max, max, max }),
        condition(overflow, chains.plusTwo, .{ max - 1, max }),
        condition(no_fit, chains.widened, .{ 255, 300, 299 }),
        condition(oob, counters.upFromChecked, .{ usize, three, 0 }),
        condition(oob, counters.upFromChecked, .{ i32, three, 0 }),
        condition(no_fit, counters.upFromChecked, .{ i32, three, -1 }),
        condition(no_fit, counters.downFromChecked, .{ i32, three, 2 }),
        condition(oob, counters.downFromChecked, .{ i32, three, 3 }),
        condition(overflow, counters.downFromChecked, .{ usize, three, 2 }),
        condition(oob, counters.downFromChecked, .{ usize, three, 3 }),
        condition(no_fit, counters.downToNegative, .{ i8, three, 1 }),
        condition(no_fit, counters.downToNegative, .{ i33, three, 1 }),
        condition(overflow, counters.distanceUp, .{ u8, 250, .wrap }),
        condition(overflow, counters.distanceUp, .{ u7, 120, .wrap }),
        condition(overflow, counters.distanceUp, .{ u65, std.math.maxInt(u65) - 3, .wrap }),
        condition(overflow, counters.distanceUp, .{ u8, 250, .with_overflow }),
        condition(overflow, counters.distanceUp, .{ u32, 10, .assign }),
        condition(overflow, counters.distanceUp, .{ u32, 10, .down }),
        condition(overflow, counters.distanceUp, .{ u32, 10, .down_in_branch }),
        condition(overflow, counters.distanceUp, .{ u32, 10, .down_in_loop }),
        condition(overflow, counters.distanceUp, .{ u32, 10, .down_in_else }),
        condition(overflow, counters.distanceUp, .{ u32, 10, .down_in_switch }),
        condition(overflow, counters.distanceUp, .{ u32, 10, .by_pointer }),
        condition(overflow, counters.manyLocals, .{10}),
        condition(overflow, counters.otherLocal, .{ 10, 3 }),
        condition(overflow, counters.distanceUp, .{ u32, 10, .limit }),
        condition(overflow, counters.distanceDown, .{ u8, 5, .wrap }),
        condition(overflow, counters.distanceDown, .{ u65, 5, .wrap }),
        condition(overflow, counters.distanceDown, .{ u32, 10, .assign }),
        condition(overflow, counters.distanceDown, .{ u32, 10, .up }),
        condition(overflow, counters.distanceDown, .{ u32, 10, .up_in_branch }),
        condition(overflow, counters.distanceDown, .{ u32, 10, .limit }),
        condition(overflow, counters.stepFromOldValue, .{ 5, 9 }),
        condition(overflow, counters.lowerAfterLoop, .{ 5, 9 }),
        condition(overflow, counters.startInOneBranch, .{ 5, false }),
        condition(no_fit, counters.unknownSign, .{-1}),
        condition(overflow, counters.storedTwice, .{ 9, 3 }),
        condition(overflow, counters.loadedBefore, .{ 3, 5 }),
        condition(oob, counters.upperLimitOnce, .{ usize, three, 2 }),
        condition(oob, counters.upperLimitOnce, .{ i64, three, 2 }),
        condition(no_fit, counters.lowerLimitOnce, .{ three, 2 }),
        condition(overflow, counters.stepItself, .{ u8, 250 }),
        condition(overflow, counters.stepItself, .{ i8, 100 }),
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

fn condition(comptime message: []const u8, comptime function: anytype, comptime args: anytype) Case {
    return .{ .message = message, .run = &struct {
        fn run() void {
            _ = @call(.auto, function, args);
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

/// Conditions which look like they prove the check after them.
const conditions = struct {
    const three: []const u32 = &.{ 1, 2, 3 };
    var limit: usize = 3;
    var slice: []const u32 = three;

    noinline fn changedInBody(a: []const u32) u32 {
        var i: usize = 0;
        while (i < a.len) {
            i += 1;
            if (a[i] == 9) break;
        }
        return 0;
    }

    noinline fn changedInInnerLoop(a: []const u32) u32 {
        var i: usize = 0;
        var sum: u32 = 0;
        while (i < a.len) {
            for (0..2) |_| {
                sum += a[i];
                i += 1;
            }
        }
        return sum;
    }

    noinline fn changedInBranch(a: []const u32, start: usize, flag: bool) u32 {
        var i = start;
        if (i < a.len) {
            if (flag) i += 1;
            return a[i];
        }
        return 0;
    }

    noinline fn changedByPointer(a: []const u32, start: usize) u32 {
        var i = start;
        const p = &i;
        if (i < a.len) {
            p.* += 1;
            return a[i];
        }
        return 0;
    }

    noinline fn changedByCall(a: []const u32, start: usize) u32 {
        var i = start;
        return if (i < a.len and increase(&i)) a[i] else 0;
    }

    noinline fn increase(p: *usize) bool {
        p.* += 1;
        return true;
    }

    noinline fn changedLength(p: *[]const u32, i: usize) u32 {
        if (i < p.len) {
            p.len -= 1;
            return p.*[i];
        }
        return 0;
    }

    noinline fn lengthChangedByCall(i: usize) u32 {
        if (i < slice.len) {
            shorten();
            return slice[i];
        }
        return 0;
    }

    noinline fn shorten() void {
        slice.len -= 1;
    }

    noinline fn limitFromMemory(a: []const u32, i: usize) u32 {
        if (i < limit) {
            limit = 100;
            if (i + 1 < limit) return a[i + 1];
        }
        return 0;
    }

    noinline fn otherLength(a: []const u32, b: []const u32) u32 {
        var i: usize = 0;
        var sum: u32 = 0;
        while (i < a.len) : (i += 1) sum += b[i];
        return sum;
    }

    noinline fn greaterLimit(a: *const [3]u32) u32 {
        var i: usize = 0;
        var sum: u32 = 0;
        while (i <= 3) : (i += 1) sum += a[i];
        return sum;
    }

    noinline fn wrapAdd(a: []const u32, i: usize) u32 {
        return if (i +% 1 < a.len) a[i] else 0;
    }

    noinline fn wrapSub(a: []const u32, i: usize) u32 {
        return if (i -% 1 < a.len) a[i] else 0;
    }

    noinline fn truncated(a: []const u32, i: u64) u32 {
        return if (@as(u32, @truncate(i)) < a.len) a[i] else 0;
    }

    noinline fn negativeIndex(a: []const u32, i: i32) u32 {
        return if (i < 3) a[@intCast(i)] else 0;
    }

    noinline fn countDown(a: []const u32) u32 {
        var i: i32 = 2;
        var sum: u32 = 0;
        while (i < 3) : (i -= 1) sum += a[@intCast(i)];
        return sum;
    }

    noinline fn countDownTooFar(a: []const u32) u32 {
        var i: i32 = 2;
        var sum: u32 = 0;
        while (i >= -1) : (i -= 1) sum += a[@intCast(i)];
        return sum;
    }

    noinline fn onlyLowerLimit(a: []const u32, i: i32) u32 {
        return if (i >= 0) a[@intCast(i)] else 0;
    }

    noinline fn bitCast(a: *const [3]u32, i: i32) u32 {
        return if (i < 3) a[@as(u32, @bitCast(i))] else 0;
    }

    noinline fn narrow(comptime From: type, comptime To: type, comptime limits: [2]From, x: From) To {
        return if (x >= limits[0] and x <= limits[1]) @intCast(x) else 0;
    }

    noinline fn reversed(a: []const u32, i: usize) u32 {
        return if (i >= a.len) a[i] else 0;
    }

    noinline fn reversedExit(a: []const u32, i: usize) u32 {
        if (i <= a.len) return 0;
        return a[i];
    }

    noinline fn offByOne(a: []const u32, i: usize) u32 {
        if (i > a.len) return 0;
        return a[i];
    }

    noinline fn afterLoop(a: []const u32) u32 {
        var i: usize = 0;
        while (i < a.len) i += 1;
        return a[i];
    }

    noinline fn either(a: []const u32, i: usize, flag: bool) u32 {
        return if (i < a.len or flag) a[i] else 0;
    }

    noinline fn notBoth(a: []const u32, i: usize, flag: bool) u32 {
        return if (i < a.len and flag) 0 else a[i];
    }

    noinline fn eitherBit(a: []const u32, i: usize, flag: bool) u32 {
        return if ((i < a.len) | flag) a[i] else 0;
    }

    noinline fn notBothBits(a: []const u32, i: usize, flag: bool) u32 {
        return if (!((i >= a.len) & flag)) a[i] else 0;
    }

    noinline fn negated(a: []const u32, i: usize) u32 {
        return if (!(i < a.len)) a[i] else 0;
    }

    noinline fn afterOneSide(a: []const u32, i: usize, flag: bool) u32 {
        checked: {
            if (flag) break :checked;
            if (i >= a.len) return 0;
        }
        return a[i];
    }

    noinline fn otherWayOut(a: []const u32, i: usize, flag: bool) u32 {
        checked: {
            if (flag) break :checked;
            if (i >= a.len) return 0 else break :checked;
        }
        return a[i];
    }

    noinline fn afterBothSides(a: []const u32, i: usize) u32 {
        var x: u32 = 0;
        if (i < a.len) x = 1 else x = 2;
        return x + a[i];
    }

    noinline fn otherProng(a: []const u32, start: usize) u32 {
        var i = start;
        return state: switch (@as(u32, 0)) {
            0 => if (i < a.len) continue :state 1 else 0,
            1 => {
                if (a[i] == 9) return 9;
                i += 1;
                continue :state 1;
            },
            else => 5,
        };
    }

    noinline fn reassigned(a: []const u32, b: []const u32, i: usize) u32 {
        var s = a;
        if (i < s.len) {
            s = b;
            return s[i];
        }
        return 0;
    }
};

fn divide() void {
    consume(u32, 100 / opaqueValue(u32, 0));
}

/// Several conditions which almost prove the check after them together.
const chains = struct {
    noinline fn notStrict(a: []const u32, i: usize, j: usize) u32 {
        return if (i <= j and j <= a.len) a[i] else 0;
    }

    noinline fn otherDirection(a: []const u32, i: usize, j: usize) u32 {
        return if (i < j and j > a.len) a[i] else 0;
    }

    noinline fn gap(a: []const u32, i: usize, j: usize, k: usize) u32 {
        return if (i < j and k < a.len) a[i] else 0;
    }

    noinline fn changedBetween(a: []const u32, start: usize, end: usize) u32 {
        var i = start;
        var j = end;
        if (i >= j) return 0;
        j += 1;
        i += 2;
        if (j > a.len) return 0;
        return a[i];
    }

    noinline fn limitChanged(a: []const u32, i: usize, end: usize) u32 {
        var j = end;
        if (j >= a.len) return 0;
        j += 1;
        if (i >= j) return 0;
        var k = i;
        k += 1;
        if (k > j) return 0;
        return a[k];
    }

    noinline fn unequalLengths(a: []const u32, b: []const u32, i: usize) u32 {
        return if (a.len != b.len and i < a.len) b[i] else 0;
    }

    noinline fn equalInOneBranch(a: []const u32, b: []const u32, i: usize) u32 {
        var sum: u32 = 0;
        if (a.len == b.len) sum = 1;
        if (i < a.len) sum += b[i];
        return sum;
    }

    noinline fn equalInOtherBranch(a: []const u32, b: []const u32, i: usize) u32 {
        if (a.len == b.len) return 0;
        return if (i < a.len) b[i] else 0;
    }

    noinline fn numbers(a: []const u32, i: usize) u32 {
        return if (i < 4 and a.len >= 3) a[i] else 0;
    }

    noinline fn long(a: []const u32, i: usize, j: usize, k: usize, l: usize) u32 {
        return if (i <= j and j <= k and k <= l and l <= a.len) a[i] else 0;
    }

    noinline fn negative(a: []const u32, i: i32, j: i32) u32 {
        return if (i < j and j < 3) a[@intCast(i)] else 0;
    }

    noinline fn minusLarger(x: u32, y: u32, z: u32) u32 {
        return if (x <= y and y <= z) x - z else 0;
    }

    noinline fn plusOne(x: usize, y: usize, z: usize) usize {
        return if (x <= y and y <= z) x + 1 else 0;
    }

    noinline fn plusTwo(x: usize, y: usize) usize {
        return if (x < y) x + 2 else 0;
    }

    noinline fn widened(x: u8, y: u32, z: u32) u8 {
        return if (x < y and z < y) @intCast(z) else 0;
    }
};

/// Loops that change a value in a way which almost keeps it on one side of what it was before.
const counters = struct {
    noinline fn upFromChecked(comptime T: type, a: []const u32, start: T) u32 {
        var i = start;
        if (i >= a.len) return 0;
        while (true) : (i += 1) if (a[@intCast(i)] == 9) return 1;
    }

    noinline fn downFromChecked(comptime T: type, a: []const u32, start: T) u32 {
        var i = start;
        if (i < 0) return 0;
        while (true) : (i -= 1) if (a[@intCast(i)] == 9) return 1;
    }

    noinline fn downToNegative(comptime T: type, a: []const u32, start: T) u32 {
        var i = start;
        var sum: u32 = 0;
        while (i < 3) : (i -= 1) sum +%= a[@intCast(i)];
        return sum;
    }

    const Change = enum { wrap, with_overflow, assign, down, up, down_in_branch, up_in_branch, down_in_loop, down_in_else, down_in_switch, by_pointer, limit };

    /// `i - start` is right for as long as `i` only goes up from there.
    noinline fn distanceUp(comptime T: type, start: T, comptime change: Change) T {
        var i = start;
        var limit = start;
        const p = if (change == .by_pointer) &i else {};
        var most: T = 0;
        for (0..20) |n| {
            most = @max(most, if (change == .limit) i - limit else i - start);
            switch (change) {
                .wrap => i +%= 1,
                .with_overflow => i = @addWithOverflow(i, 1)[0],
                .assign => {
                    i += 1;
                    if (n == 7) i = 3;
                },
                .down => {
                    i += 1;
                    i -= 2;
                },
                .down_in_branch => if (n == 7) {
                    i -= 8;
                } else {
                    i += 1;
                },
                .down_in_else => if (n < 3) {
                    i += 1;
                } else {
                    i -= 1;
                },
                .down_in_switch => switch (n) {
                    3 => i -= 8,
                    else => i += 1,
                },
                .down_in_loop => {
                    i += 1;
                    for (0..2) |_| i -= 1;
                },
                .by_pointer => p.* -= 1,
                .limit => {
                    i += 1;
                    limit += 2;
                },
                else => comptime unreachable,
            }
        }
        return most;
    }

    /// `start - i` is right for as long as `i` only goes down from there.
    noinline fn distanceDown(comptime T: type, start: T, comptime change: Change) T {
        var i = start;
        var limit = start;
        var most: T = 0;
        for (0..20) |n| {
            most = @max(most, if (change == .limit) limit - i else start - i);
            switch (change) {
                .wrap => i -%= 1,
                .assign => {
                    i -|= 1;
                    if (n == 7) i = start + 1;
                },
                .up => {
                    i -= 1;
                    i += 2;
                },
                .up_in_branch => if (n == 7) {
                    i += 8;
                } else {
                    i -= 1;
                },
                .limit => {
                    i -= 1;
                    limit -= 2;
                },
                else => comptime unreachable,
            }
        }
        return most;
    }

    /// The step does not add to what `i` is, but to what it was before the loop.
    noinline fn stepFromOldValue(start: u32, first: u32) u32 {
        var i = start;
        const old = i;
        i = first;
        var sum: u32 = 0;
        for (0..3) |_| {
            sum += i - first;
            i = old + 1;
        }
        return sum;
    }

    /// More locals change than are looked at, and only the last one goes down.
    noinline fn manyLocals(start: u32) u32 {
        var a: u32, var b: u32, var c: u32, var d: u32 = .{ 0, 1, 2, 3 };
        var e: u32, var f: u32, var g: u32, var h: u32 = .{ 4, 5, 6, 7 };
        var i = start;
        var most: u32 = 0;
        for (0..20) |n| {
            most = @max(most, i - start);
            a += 1;
            b += 2;
            c += 1;
            d += 1;
            e += 1;
            f += 3;
            if (n == 7) i += 1;
            g += 1;
            h += g;
            i -= 1;
        }
        return most + a + b + c + d + e + f + g + h;
    }

    /// The step goes up from another local.
    noinline fn otherLocal(start: u32, first: u32) u32 {
        var i = start;
        var j = first;
        var most: u32 = 0;
        for (0..20) |_| {
            most = @max(most, i - start);
            i = j + 1;
            j += 1;
        }
        return most;
    }

    noinline fn lowerAfterLoop(start: u32, end: u32) u32 {
        var i = start;
        while (i < end) i += 1;
        i -= 5;
        return i - start;
    }

    noinline fn startInOneBranch(start: u32, flag: bool) u32 {
        var i: u32 = 0;
        if (flag) i = start;
        var sum: u32 = 0;
        for (0..3) |_| {
            sum += i - start;
            i += 1;
        }
        return sum;
    }

    noinline fn unknownSign(step: i8) u32 {
        var i: i8 = 0;
        var sum: u32 = 0;
        for (0..3) |_| {
            sum += @as(u8, @intCast(i));
            i += step;
        }
        return sum;
    }

    /// Only the last store before the loop is where the counter starts.
    noinline fn storedTwice(start: u32, first: u32) u32 {
        var i = start;
        i = first;
        var sum: u32 = 0;
        for (0..3) |_| {
            sum += i - start;
            i += 1;
        }
        return sum;
    }

    /// The loop says nothing about a value from before it.
    noinline fn loadedBefore(start: u32, first: u32) u32 {
        var i = start;
        const old = i;
        i = first;
        var sum: u32 = 0;
        for (0..3) |_| {
            sum += old - first;
            i += 1;
        }
        return sum + i;
    }

    /// That an upper limit held once says nothing about the next round.
    noinline fn upperLimitOnce(comptime T: type, a: []const u32, start: T) u32 {
        var i = start;
        var sum: u32 = 0;
        for (0..5) |_| {
            sum +%= a[@intCast(i)];
            i += 1;
        }
        return sum;
    }

    noinline fn lowerLimitOnce(a: []const u32, start: i32) u32 {
        var i = start;
        var sum: u32 = 0;
        for (0..5) |_| {
            sum +%= a[@intCast(i)];
            i -= 1;
        }
        return sum;
    }

    /// That the steps before did not wrap does not keep the next one from it.
    noinline fn stepItself(comptime T: type, start: T) T {
        var i = start;
        while (i >= start) i += 1;
        return i;
    }
};

/// Sums that overflow although a condition looks as if it were enough.
const sums = struct {
    /// An upper bound says nothing about the lower one.
    noinline fn belowMinusOne(comptime T: type, comptime limit: T, value: T) T {
        if (value > limit) return 0;
        return value - 1;
    }

    /// The index and the length are the same, which is not less.
    noinline fn atLength(items: []const u32) u32 {
        return items[items.len];
    }

    noinline fn belowPlus(comptime T: type, comptime change: T, x: T, y: T) T {
        return if (x < y) x + change else 0;
    }

    noinline fn atMostPlusOne(x: usize, y: usize) usize {
        return if (x <= y) x + 1 else 0;
    }

    noinline fn belowWider(x: u8, y: u32) u8 {
        return if (x < y) x + 1 else 0;
    }

    noinline fn aboveMinus(comptime T: type, comptime change: T, x: T, y: T) T {
        return if (x > y) x - change else 0;
    }

    noinline fn notEqualMinusOne(comptime T: type, comptime other: T, x: T) T {
        return if (x != other) x - 1 else 0;
    }

    noinline fn notEqualPlusOne(comptime T: type, comptime other: T, x: T) T {
        return if (x != other) x + 1 else 0;
    }

    noinline fn zeroMinusOne(x: u32) u32 {
        return if (x == 0) x - 1 else 0;
    }

    noinline fn minusLarger(x: u32, y: u32) u32 {
        return if (x >= y) y - x else 0;
    }

    noinline fn minusNegative(x: i8, y: i8) i8 {
        return if (y <= x) x - y else 0;
    }

    noinline fn twice(start: usize, end: usize) usize {
        var i = start;
        while (i < end) {
            i += 1;
            i += 1;
        }
        return i;
    }

    noinline fn inLoop(start: u8, end: u8) u8 {
        var i = start;
        if (i < end) while (true) {
            i += 1;
            if (i == 0) break;
        };
        return i;
    }

    noinline fn afterCast(x: u64) u8 {
        return if (x < 256) @as(u8, @intCast(x)) + 1 else 0;
    }

    noinline fn wideByte(comptime change: u16, x: u8) u16 {
        return @as(u16, x) + change;
    }

    noinline fn negativeSum(x: i32) i32 {
        return if (x > -2) x + std.math.minInt(i32) else 0;
    }

    noinline fn fromConstant(comptime limit: u32, x: u32) u32 {
        return if (x <= limit + 1) limit - x else 0;
    }

    noinline fn afterEarlyExit(a: []const u32, i: usize, flag: bool) u32 {
        check: {
            if (flag) break :check;
            if (i >= a.len) return 0;
        }
        return a[i];
    }

    noinline fn afterBranchInBlock(a: []const u32, i: usize, flag: bool) u32 {
        var x: u32 = 1;
        block: {
            if (!flag) {
                x = a[i];
                break :block;
            }
            x = 2;
        }
        return x + a[i];
    }
};

// run
// backend=selfhosted,llvm
// target=x86_64-linux
