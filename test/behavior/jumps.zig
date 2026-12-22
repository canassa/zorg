const std = @import("std");
const expectEqual = std.testing.expectEqual;

test "branches which only leave a block" {
    const S = struct {
        noinline fn classify(x: u32, f: f32, flag: bool) u32 {
            var result: u32 = 1;
            outer: {
                if (x > 100) break :outer;
                result += 1;
                inner: {
                    if (flag) break :inner;
                    result += 10;
                    if (f == 0.5) break :outer;
                    result += 100;
                }
                result += 1000;
                if (f != f) break :outer;
                result += 10000;
            }
            return result;
        }

        noinline fn pick(x: u32, flag: bool) u32 {
            return result: {
                if (x == 1) break :result x + 5;
                if (flag) break :result x;
                break :result 9;
            };
        }
    };
    const nan = std.math.nan(f32);
    try expectEqual(1, S.classify(101, 0, false));
    try expectEqual(11002, S.classify(100, 0, true));
    try expectEqual(1002, S.classify(100, nan, true));
    try expectEqual(12, S.classify(0, 0.5, false));
    try expectEqual(1112, S.classify(0, nan, false));
    try expectEqual(11112, S.classify(0, 1, false));
    try expectEqual(6, S.pick(1, true));
    try expectEqual(2, S.pick(2, true));
    try expectEqual(9, S.pick(2, false));
}

noinline fn chains(x: u32) u32 {
    var n = x;
    var steps: u32 = 0;
    while (true) {
        steps += 1;
        if (n % 2 == 0) {
            if (n % 4 == 0) {
                n /= 4;
            } else {
                n /= 2;
            }
        } else if (n == 1) {
            break;
        } else {
            if (n % 3 == 0) {
                n /= 3;
                continue;
            }
            n -= 1;
        }
    }
    return steps;
}

test "jumps to jumps" {
    @setEvalBranchQuota(10000);
    inline for (1..40) |x| try expectEqual(comptime chains(x), chains(x));
}
