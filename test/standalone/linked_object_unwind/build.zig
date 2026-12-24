const std = @import("std");

/// The unwind information of an object must not hide that of the objects after it, whatever its size.
pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test the program");
    b.default_step = test_step;

    const target = b.graph.host;
    if (target.result.cpu.arch != .x86_64 or target.result.ofmt != .elf) return;

    // The size is a multiple of 8 for some objects, but not for all.
    for ([_][]const u8{ "leaf.zig", "frame.zig" }) |source| {
        const obj = b.addObject(.{
            .name = "obj",
            .use_llvm = false,
            .root_module = b.createModule(.{
                .root_source_file = b.path(source),
                .optimize = .fast,
                .target = target,
            }),
        });

        const exe = b.addExecutable(.{
            .name = "main",
            .use_llvm = false,
            .root_module = b.createModule(.{
                .root_source_file = b.path("main.zig"),
                .optimize = .debug,
                .target = target,
            }),
        });
        exe.use_new_linker = true;
        exe.root_module.addObject(obj);

        const run = b.addRunArtifact(exe);
        run.expectExitCode(0);
        test_step.dependOn(&run.step);
    }

    // LLD reads every record in the unwind information of an object of the new linker.
    const obj = b.addObject(.{
        .name = "obj",
        .use_llvm = false,
        .root_module = b.createModule(.{
            .root_source_file = b.path("frame.zig"),
            .optimize = .debug,
            .target = target,
        }),
    });
    obj.use_new_linker = true;

    const exe = b.addExecutable(.{
        .name = "main",
        .use_llvm = true,
        .use_lld = true,
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .optimize = .debug,
            .target = target,
        }),
    });
    exe.root_module.addObject(obj);

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    test_step.dependOn(&run.step);
}
