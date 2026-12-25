const std = @import("std");

/// Calls that do not return, with arguments that come from values which are otherwise not used any more.
pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test the program");
    b.default_step = test_step;

    const target = b.graph.host;

    for ([_]std.builtin.Optimize{ .debug, .safe, .fast }) |optimize| for ([_]bool{ false, true }) |strip| {
        const exe = b.addExecutable(.{
            .name = "main",
            .root_module = b.createModule(.{
                .root_source_file = b.path("main.zig"),
                .optimize = optimize,
                .target = target,
                .strip = strip,
            }),
        });

        const run = b.addRunArtifact(exe);
        run.expectExitCode(0);
        test_step.dependOn(&run.step);
    };
}
