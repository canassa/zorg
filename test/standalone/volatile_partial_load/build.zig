const std = @import("std");

/// A volatile load of a struct reads all of it, also if only one field is used.
pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test the program");
    b.default_step = test_step;

    const target = b.graph.host;
    if (target.result.cpu.arch != .x86_64 or target.result.os.tag != .linux) return;

    for ([_]std.builtin.Optimize{ .debug, .safe, .fast }) |optimize| {
        const exe = b.addExecutable(.{
            .name = "main",
            .use_llvm = false,
            .root_module = b.createModule(.{
                .root_source_file = b.path("main.zig"),
                .optimize = optimize,
                .target = target,
                .strip = true,
            }),
        });

        const run = b.addRunArtifact(exe);
        run.expectExitCode(0);
        test_step.dependOn(&run.step);
    }
}
