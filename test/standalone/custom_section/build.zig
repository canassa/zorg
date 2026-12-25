const std = @import("std");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test the program");
    b.default_step = test_step;

    const target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .none });

    for ([_]std.lang.OptimizeMode{ .debug, .safe }) |optimize| for ([_]bool{ false, true }) |use_lld| {
        const exe = b.addExecutable(.{
            .name = b.fmt("custom-section-{t}{s}", .{ optimize, if (use_lld) "-lld" else "" }),
            .use_llvm = use_lld,
            .use_lld = use_lld,
            .root_module = b.createModule(.{
                .root_source_file = b.path("main.zig"),
                .optimize = optimize,
                .target = target,
                .strip = optimize == .safe,
            }),
        });
        if (use_lld) {
            // The garbage collection of LLD removes the entries, because only `__start_name` refers to them.
            exe.link_gc_sections = false;
        } else exe.use_new_linker = false;
        for ([_][]const u8{ "-DID=1", "-DID=2" }) |flag| {
            const object = b.addObject(.{
                .name = "entries",
                .root_module = b.createModule(.{ .target = target, .optimize = .fast }),
            });
            object.root_module.addCSourceFile(.{ .file = b.path("entries.c"), .flags = &.{flag} });
            exe.root_module.addObject(object);
        }

        const run = b.addRunArtifact(exe);
        run.expectExitCode(0);
        run.skip_foreign_checks = true;
        test_step.dependOn(&run.step);
    };
}
