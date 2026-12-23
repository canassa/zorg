const std = @import("std");
const expectEqual = std.testing.expectEqual;

/// Jumps over `n` statements forward and back, to cross the limit of a one byte offset at every distance.
noinline fn distance(comptime n: usize, start: u32, f: f64, skip: bool) u32 {
    @setRuntimeSafety(false);
    var x = start;
    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        if (skip) {
            x ^= 5;
        } else {
            inline for (0..n) |_| x +%= 3;
        }
        if (f != 1.5) {
            inline for (0..n) |_| x ^= i;
            x *%= 3;
        }
        switch (x % 4) {
            0 => x +%= 1,
            1 => inline for (0..n / 2) |_| {
                x *%= 7;
            },
            2 => {},
            else => continue,
        }
        x +%= 11;
    }
    return x;
}

test "jumps of every distance" {
    @setEvalBranchQuota(100000);
    inline for (0..48) |n| {
        inline for (.{ true, false }) |skip| inline for (.{ 1.5, 2, std.math.nan(f64) }) |f| {
            try expectEqual(comptime distance(n, n, f, skip), distance(n, n, f, skip));
        };
    }
}

/// Jumps over a loop, which can start with padding that aligns it.
noinline fn overLoop(comptime n: usize, start: u32, count: u32, skip: bool) u32 {
    @setRuntimeSafety(false);
    var x = start;
    var i: u32 = 0;
    while (i < 3) : (i += 1) {
        if (skip) {
            x ^= 5;
        } else {
            inline for (0..n) |_| x +%= 3;
            var j: u32 = 0;
            while (j < count) : (j += 1) x ^= j;
        }
        if (x == start) continue;
        var k = count;
        while (k > 0) : (k -= 1) x *%= 3;
        var l = count;
        while (l > 0) : (l -= 1) x +%= l;
        inline for (0..n) |_| x ^= i;
    }
    return x;
}

test "jumps over loops" {
    @setEvalBranchQuota(100000);
    inline for (0..48) |n| {
        inline for (.{ true, false }) |skip| inline for (.{ 0, 1, 5 }) |count| {
            try expectEqual(comptime overLoop(n, n, count, skip), overLoop(n, n, count, skip));
        };
    }
}
