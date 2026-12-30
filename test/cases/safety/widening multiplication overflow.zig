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

const max = std.math.maxInt;
const min = std.math.minInt;

/// The operands are extended to the type of the result, but not every product fits into it.
const cases = [_]*const fn () void{
    mul(i128, u64, max(u64), u64, max(u64)),
    mul(i127, i64, min(i64), i64, min(i64)),
    mul(i127, u64, max(u64), i64, min(i64)),
    mul(u127, u64, max(u64), u64, max(u64)),
    mul(u126, u64, max(u64), u63, max(u63)),
    mul(u65, u33, max(u33), u33, max(u33)),
    mul(u64, u33, max(u33), u32, max(u32)),
    mul(i64, u32, max(u32), u32, max(u32)),
    mul(i64, i33, min(i33), i32, min(i32)),
    mul(i32, i16, min(i16), i17, min(i17)),
    mul(u16, u9, max(u9), u8, max(u8)),
    mul(u8, u4, max(u4), u5, 18),
    // A constant.
    mul(u64, u32, max(u32), u64, (1 << 32) + 2),
    mul(i128, u64, max(u64), i128, (1 << 63) + 1),
    mul(i64, i32, min(i32), i64, min(i32) * 2),
    // Only the sum of both has one bit more.
    add(u64, u64, max(u64), u64, 1),
    add(i64, u63, max(u63), u1, 1),
    sub(u64, u32, 1, u32, 2),
    sub(i32, i32, min(i32), u8, 1),
};

fn mul(comptime T: type, comptime A: type, comptime a: A, comptime B: type, comptime b: B) *const fn () void {
    return &struct {
        fn run() void {
            var x = a;
            var y = b;
            _ = .{ &x, &y };
            // A constant is one of the type of the result.
            std.mem.doNotOptimizeAway(@as(T, x) * if (B == T) b else @as(T, y));
        }
    }.run;
}

fn add(comptime T: type, comptime A: type, comptime a: A, comptime B: type, comptime b: B) *const fn () void {
    return &struct {
        fn run() void {
            var x = a;
            var y = b;
            _ = .{ &x, &y };
            std.mem.doNotOptimizeAway(@as(T, x) + @as(T, y));
        }
    }.run;
}

fn sub(comptime T: type, comptime A: type, comptime a: A, comptime B: type, comptime b: B) *const fn () void {
    return &struct {
        fn run() void {
            var x = a;
            var y = b;
            _ = .{ &x, &y };
            std.mem.doNotOptimizeAway(@as(T, x) - @as(T, y));
        }
    }.run;
}

// run
// backend=selfhosted,llvm
// target=x86_64-linux
