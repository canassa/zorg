//! A crash handler often runs on a small signal stack, and nothing tells it when the trace needs more than that:
//! it writes over the memory below. 64 KiB is a common size.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;

const pattern = 0xa7;
var stack: [1 << 20]u8 align(std.heap.page_size_max) = undefined;
var trace_buffer: [1 << 16]u8 = undefined;
var trace_len: usize = 0;

fn handler(_: linux.SIG, _: *const linux.siginfo_t, context_ptr: ?*anyopaque) callconv(.c) void {
    const context = std.debug.cpu_context.fromPosixSignalContext(context_ptr).?;
    var writer: std.Io.Writer = .fixed(&trace_buffer);
    std.debug.writeCurrentStackTrace(.{
        .context = &context,
        .allow_unsafe_unwind = true,
    }, .{ .writer = &writer, .mode = .no_color }) catch {};
    trace_len = writer.end;
}

noinline fn crash() void {
    std.posix.raise(.USR1) catch unreachable;
    std.mem.doNotOptimizeAway(&trace_len);
}
inline fn inlined() void {
    crash();
}
noinline fn caller() void {
    inlined();
    std.mem.doNotOptimizeAway(&trace_len);
}

test "the trace of a crash handler fits on a signal stack of 64 KiB" {
    if (std.debug.cpu_context.Native == noreturn) return error.SkipZigTest;

    @memset(&stack, pattern);
    const new: linux.stack_t = .{ .sp = &stack, .flags = 0, .size = stack.len };
    var old: linux.stack_t = undefined;
    try std.testing.expectEqual(0, linux.sigaltstack(&new, &old));
    defer _ = linux.sigaltstack(&old, null);

    const action: std.posix.Sigaction = .{
        .handler = .{ .sigaction = handler },
        .mask = std.posix.sigemptyset(),
        .flags = linux.SA.SIGINFO | linux.SA.ONSTACK,
    };
    std.posix.sigaction(.USR1, &action, null);
    caller();

    const trace = trace_buffer[0..trace_len];
    if (builtin.mode == .debug) for ([_][]const u8{ " in crash (", " in inlined (", " in caller (", "    inlined();\n", "small_signal_stack.zig:" }) |part| {
        if (std.mem.find(u8, trace, part) == null) {
            std.debug.print("no '{s}' in the trace:\n{s}", .{ part, trace });
            return error.TestUnexpectedResult;
        }
    };

    const used = stack.len - std.mem.findNone(u8, &stack, &.{pattern}).?;
    if (used > 60 << 10) {
        std.debug.print("the trace needs {d} bytes of stack\n", .{used});
        return error.TestUnexpectedResult;
    }
}
