const std = @import("std");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test the program");
    b.default_step = test_step;

    const target = b.graph.host;
    if (target.result.cpu.arch != .x86_64 or target.result.os.tag != .linux) return;

    const update = b.addExecutable(.{
        .name = "update",
        .root_module = b.createModule(.{
            .root_source_file = b.path("update.zig"),
            .target = target,
            .optimize = .debug,
        }),
    });
    for ([_][]const u8{ "-fno-new-linker", "-fnew-linker" }) |linker| {
        const run = b.addRunArtifact(update);
        run.addFileArg(.zig_exe);
        run.addDirectoryArg(.zig_lib);
        _ = run.addOutputDirectoryArg("update");
        run.addArg(linker);
        run.expectExitCode(0);
        test_step.dependOn(&run.step);
    }
}
