const builtin = @import("builtin");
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

/// Instructions of one byte.
fn nops(comptime n: usize) *const [4 * n]u8 {
    return @ptrCast(&@as([n][4]u8, @splat("nop\n".*)));
}

/// Jumps over `n` bytes forward and back, which other tests only get close to.
noinline fn bytes(comptime n: usize, count: u32, skip: bool) u32 {
    var x: u32 = 0;
    var i: u32 = 0;
    while (true) {
        asm volatile (nops(n));
        i += 1;
        if (i >= count) break;
    }
    if (skip) {
        x += 1;
    } else {
        asm volatile (nops(n));
        x += 2;
    }
    return x + i;
}

test "jumps over an exact number of bytes" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    @setEvalBranchQuota(100000);
    inline for (90..132) |n| {
        try expectEqual(4, bytes(n, 3, true));
        try expectEqual(3, bytes(n, 0, false));
    }
}

/// The labels of inline assembly are offsets between instructions too.
noinline fn labels(comptime n: usize, count: usize) usize {
    var left = count;
    return asm volatile (
        \\ leaq 1f(%%rip), %%rdx
        \\ leaq 2f(%%rip), %%rcx
        \\ subq %%rdx, %%rcx
        \\ xorl %%eax, %%eax
        \\ jmp 1f
        \\0:
        \\
    ++ nops(n) ++
        \\1:
        \\ addq %%rcx, %%rax
        \\ decq %[left]
        \\ jnz 0b
        \\2:
        \\
        : [ret] "={rax}" (-> usize),
          [left] "+{rsi}" (left),
        :
        : .{ .rcx = true, .rdx = true, .cc = true });
}

test "labels of inline assembly" {
    if (builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    @setEvalBranchQuota(100000);
    inline for (110..130) |n| {
        // `add` and `dec` with 3 bytes each, and a jump with 2 or 6.
        const is_short = n + 3 + 3 + 2 <= 128;
        try expectEqual(@as(usize, 5) * if (is_short) 8 else 12, labels(n, 5));
    }
}

/// A jump table in a loop that also has other blocks behind jumps.
noinline fn table(comptime n: usize, input: []const u8) u32 {
    @setRuntimeSafety(false);
    var x: u32 = 1;
    for (input) |byte| {
        for (0..byte % 4) |k| {
            if (k == 2) {
                inline for (0..n) |_| x ^= byte;
                continue;
            }
            x +%= 5;
        }
        switch (byte) {
            0 => x +%= 1,
            1 => inline for (0..n) |_| {
                x *%= 3;
            },
            2 => x ^= 7,
            3 => {
                x >>= 1;
                continue;
            },
            4 => x -%= 9,
            5 => inline for (0..n / 2) |_| {
                x +%= byte;
            },
            6 => x = ~x,
            7 => if (x % 2 == 0) break,
            8 => x *%= 11,
            else => {},
        }
        x +%= byte;
    }
    return x;
}

test "jump tables between jumps of every distance" {
    @setEvalBranchQuota(1000000);
    const input = "\x00\x01\x02\x03\x04\x05\x06\x08\x09\x0b\x07\x01\x05\x07\x00\x07";
    inline for (0..40) |n| try expectEqual(comptime table(n, input), table(n, input));
}
