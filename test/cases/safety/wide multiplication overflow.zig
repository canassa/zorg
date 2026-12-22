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

const cases = [_]*const fn () void{
    // Only a carry into the third limb tells that these do not fit.
    mul(u128, 113427455640312821154458202477256070486, 3),
    mul(u128, 34028236692093846346337460743176821146, 10),
    mul(u128, 5401307411443467674021819165583622405, 63),
    mul(u128, std.math.maxInt(u128), std.math.maxInt(u128)),
    mul(u127, std.math.maxInt(u127), 3),
    mul(u100, 1 << 50, 1 << 50),
    mul(u65, 1 << 64, 2),
    mul(i128, 113427455640312821154458202477256070486, 3),
    mul(i128, 113427455640312821154458202477256070486, -3),
    mul(i128, std.math.minInt(i128), -1),
    mul(i128, -1, std.math.minInt(i128)),
    mul(i128, std.math.minInt(i128), std.math.minInt(i128)),
    mul(i100, std.math.minInt(i100), -1),
    mul(i65, std.math.minInt(i65), -1),
};

fn mul(comptime T: type, comptime a: T, comptime b: T) *const fn () void {
    return &struct {
        fn run() void {
            var x = a;
            var y = b;
            _ = .{ &x, &y };
            const product = x * y;
            std.mem.doNotOptimizeAway(product);
        }
    }.run;
}

// run
// backend=selfhosted,llvm
// target=x86_64-linux
