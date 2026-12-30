const std = @import("std");

/// The panic handler goes on with the next case, so that one program covers them all.
var next_case: usize = 0;

pub fn panic(message: []const u8, _: ?*std.builtin.StackTrace, _: ?usize) noreturn {
    if (!std.mem.eql(u8, message, cases[next_case].message)) std.process.exit(1);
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

const cases = [_]Case{
    exact(u32, 11, 10),
    exact(u64, std.math.maxInt(u64), 10),
    exact(u64, 6, 4),
    exact(u8, 255, 128),
    exact(i32, -11, 10),
    exact(i64, std.math.minInt(i64), 7),
    exact(i64, std.math.minInt(i64) + 1, std.math.minInt(i64)),
    exact(i8, -3, -2),
    overflow(i8),
    overflow(i32),
    overflow(i33),
    overflow(i64),
};

fn exact(comptime T: type, comptime a: T, comptime d: T) Case {
    return .{ .message = "exact division produced remainder", .run = struct {
        fn run() void {
            var x = a;
            _ = &x;
            std.mem.doNotOptimizeAway(@divExact(x, d));
        }
    }.run };
}

fn overflow(comptime T: type) Case {
    return .{ .message = "integer overflow", .run = struct {
        fn run() void {
            var x: T = std.math.minInt(T);
            _ = &x;
            std.mem.doNotOptimizeAway(@divTrunc(x, -1));
        }
    }.run };
}

// run
// backend=selfhosted,llvm
// target=x86_64-linux
