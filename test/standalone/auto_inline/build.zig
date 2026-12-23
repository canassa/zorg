const std = @import("std");

/// `-fauto-inline` and `-fno-auto-inline` change which calls the self-hosted backends inline.
pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test the program");
    b.default_step = test_step;

    const target = b.graph.host;
    switch (target.result.cpu.arch) {
        .x86_64, .aarch64 => {},
        else => return,
    }
    if (target.result.ofmt != .elf) return;

    for ([_]struct { std.builtin.Optimize, ?bool, bool }{
        // Only the x86_64 backend writes the debug info that this needs.
        .{ .debug, null, target.result.cpu.arch == .x86_64 },
        .{ .debug, true, true },
        .{ .debug, false, false },
        .{ .safe, null, true },
        .{ .safe, true, true },
        .{ .safe, false, false },
    }) |case| for ([_]bool{ false, true }) |strip| {
        const optimize, const auto_inline, const expect_inlined = case;
        const exe = b.addExecutable(.{
            .name = "main",
            .use_llvm = false,
            .root_module = b.createModule(.{
                .root_source_file = b.path("main.zig"),
                .optimize = optimize,
                .target = target,
                .strip = strip,
            }),
        });
        exe.auto_inline = auto_inline;

        const run = b.addRunArtifact(exe);
        run.addArg(if (expect_inlined) "inlined" else "called");
        run.expectExitCode(0);
        test_step.dependOn(&run.step);
    };

    // Only the x86_64 backend inlines more costly leaves.
    if (target.result.cpu.arch != .x86_64) return;
    const exe = b.addExecutable(.{
        .name = "leaf",
        .use_llvm = false,
        .root_module = b.createModule(.{
            .root_source_file = b.path("leaf.zig"),
            .optimize = .safe,
            .target = target,
        }),
    });
    for ([_]struct { []const u8, []const u8, u8 }{
        .{ "leaf", "0", 0 },
        .{ "leaf", "63", 0 },
        .{ "leaf", "64", 1 },
        .{ "costly", "0", 1 },
        .{ "withCall", "0", 1 },
        .{ "withLoop", "0", 1 },
    }) |case| {
        const callee, const index, const exit_code = case;
        const run = b.addRunArtifact(exe);
        run.addArgs(&.{ callee, index });
        run.expectExitCode(exit_code);
        test_step.dependOn(&run.step);
    }
}
