const std = @import("std");

/// The self-hosted x86_64 backend aligns the innermost loops of optimized code.
pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test the program");
    b.default_step = test_step;

    const target = b.graph.host;
    if (target.result.cpu.arch != .x86_64 or target.result.ofmt != .elf) return;

    for ([_]std.builtin.Optimize{ .safe, .fast }) |optimize| for ([_]bool{ false, true }) |strip| {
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
        exe.use_new_linker = false;

        const run = b.addRunArtifact(exe);
        run.expectExitCode(0);
        test_step.dependOn(&run.step);
    };
}
