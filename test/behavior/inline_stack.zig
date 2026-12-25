const builtin = @import("builtin");
const std = @import("std");

test "automatic inlining does not add a probed stack frame to recursion" {
    if (builtin.zig_backend != .stage2_x86_64 or builtin.single_threaded)
        return error.SkipZigTest;

    const Runner = struct {
        fn touch() void {
            var scratch: [8192]u8 = undefined;
            const last: *volatile u8 = &scratch[scratch.len - 1];
            last.* = 1;
        }

        noinline fn recurse(result: *volatile u8, depth: usize) void {
            touch();
            if (depth != 0) recurse(result, depth - 1);
            result.* +%= 1;
        }
    };

    var result: u8 = 0;
    const thread = try std.Thread.spawn(.{ .stack_size = 256 * 1024 }, Runner.recurse, .{ &result, 95 });
    thread.join();
    try std.testing.expectEqual(@as(u8, 96), result);
}

/// Its locals are small enough for one caller to inline it, but not every call of it.
fn touchKilobyte(seed: u8) u8 {
    var scratch: [1000]u8 = undefined;
    const last: *volatile u8 = &scratch[scratch.len - 1];
    last.* = seed;
    return last.*;
}

test "automatic inlining of many callees does not add up to a large recursive frame" {
    if (builtin.zig_backend != .stage2_x86_64 or builtin.single_threaded)
        return error.SkipZigTest;

    const Runner = struct {
        noinline fn recurse(result: *volatile u8, depth: usize) void {
            var sum: u8 = 0;
            inline for (0..12) |i| sum +%= touchKilobyte(i);
            if (depth != 0) recurse(result, depth - 1);
            result.* +%= @intFromBool(sum == 66);
        }
    };

    // Twelve inlined callees would need 1.5 MiB.
    var result: u8 = 0;
    const thread = try std.Thread.spawn(.{ .stack_size = 768 * 1024 }, Runner.recurse, .{ &result, 127 });
    thread.join();
    try std.testing.expectEqual(@as(u8, 128), result);
}

test "automatic inlining does not let a large recursive frame grow much" {
    if (builtin.zig_backend != .stage2_x86_64 or builtin.single_threaded)
        return error.SkipZigTest;

    const Runner = struct {
        noinline fn recurse(result: *volatile u8, depth: usize) void {
            var own: [5000]u8 = undefined;
            const last: *volatile u8 = &own[own.len - 1];
            last.* = 0;
            inline for (0..12) |i| last.* +%= touchKilobyte(i);
            if (depth != 0) recurse(result, depth - 1);
            result.* +%= @intFromBool(last.* == 66);
        }
    };

    // The frame is over a page without any inlining: 0.6 MiB. Twelve inlined callees would need 2.1 MiB.
    var result: u8 = 0;
    const thread = try std.Thread.spawn(.{ .stack_size = 1280 * 1024 }, Runner.recurse, .{ &result, 127 });
    thread.join();
    try std.testing.expectEqual(@as(u8, 128), result);
}

const LogArgs = struct { a: u64, b: u64 };

noinline fn logSink(name: []const u8, args: LogArgs) void {
    std.mem.doNotOptimizeAway(name.ptr);
    std.mem.doNotOptimizeAway(args.a +% args.b);
}

/// Has no locals, but needs some bytes for `LogArgs` in each caller that inlines it.
fn log(name: []const u8, a: u64, b: u64) void {
    logSink(name, .{ .a = a +% 1, .b = b +% 2 });
}

test "automatic inlining does not add many small locals to an almost large recursive frame" {
    if (builtin.zig_backend != .stage2_x86_64 or builtin.single_threaded)
        return error.SkipZigTest;

    const Runner = struct {
        noinline fn recurse(result: *volatile u8, depth: usize) void {
            var own: [3500]u8 = undefined;
            const last: *volatile u8 = &own[own.len - 1];
            last.* = 1;
            inline for (0..150) |i| if (depth == 1000 + i) log("name", depth, i);
            if (depth != 0) recurse(result, depth - 1);
            result.* +%= last.*;
        }
    };

    // The frames need 0.43 MiB without any inlining, and 0.72 MiB with all of the callees.
    var result: u8 = 0;
    const thread = try std.Thread.spawn(.{ .stack_size = 640 * 1024 }, Runner.recurse, .{ &result, 127 });
    thread.join();
    try std.testing.expectEqual(@as(u8, 128), result);
}
