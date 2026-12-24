const std = @import("std");

pub var stdout_writer = std.Io.File.stdout().writerStreaming(std.Io.Threaded.global_single_threaded.io(), &.{});

pub fn main() !void {
    for (@import("builtin").test_functions) |test_fn| {
        try stdout_writer.interface.print("{s}\n", .{test_fn.name});
        try test_fn.func();
    }
}
