const std = @import("std");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test the program");
    b.default_step = test_step;

    const target = b.graph.host;
    if (target.result.cpu.arch != .x86_64 or target.result.os.tag != .linux) return;

    for ([_]std.builtin.Optimize{ .debug, .safe, .fast }) |optimize| for ([_]bool{ false, true }) |pie| {
        const exe = b.addExecutable(.{
            .name = "main",
            .use_llvm = false,
            .root_module = b.createModule(.{
                .root_source_file = b.path("main.zig"),
                .optimize = optimize,
                .target = target,
                .pic = pie,
            }),
        });
        exe.pie = pie;

        const run = b.addRunArtifact(exe);
        run.expectExitCode(0);
        test_step.dependOn(&run.step);
    };
}
