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
