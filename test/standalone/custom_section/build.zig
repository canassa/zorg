const std = @import("std");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test the program");
    b.default_step = test_step;

    const target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .none });

    const Linker = enum { old, new, lld };
    const linkers = [_]Linker{ .old, .new, .lld };
    for ([_]std.lang.OptimizeMode{ .debug, .safe }) |optimize| for (linkers) |linker| for ([_]bool{ false, true }) |pie| {
        const use_lld = linker == .lld;
        const exe = b.addExecutable(.{
            .name = b.fmt("custom-section-{t}-{t}{s}", .{ optimize, linker, if (pie) "-pie" else "" }),
            .use_llvm = use_lld,
            .use_lld = use_lld,
            .root_module = b.createModule(.{
                .root_source_file = b.path("main.zig"),
                .optimize = optimize,
                .target = target,
                .strip = optimize == .safe,
            }),
        });
        if (pie) exe.pie = true;
        if (use_lld) {
            // The garbage collection of LLD removes the entries, because only `__start_name` refers to them.
            exe.link_gc_sections = false;
        } else exe.use_new_linker = linker == .new;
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

    for ([_]bool{ false, true }) |tls_first| for ([_]bool{ false, true }) |new_linker| {
        const options = b.addOptions();
        options.addOption(bool, "tls_first", tls_first);
        const exe = b.addExecutable(.{
            .name = "mixed-tls",
            .use_llvm = false,
            .use_lld = false,
            .root_module = b.createModule(.{
                .root_source_file = b.path("mixed_tls.zig"),
                .optimize = .debug,
                .target = target,
            }),
        });
        exe.use_new_linker = new_linker;
        exe.root_module.addOptions("options", options);
        exe.expect_errors = .{
            .contains = "error: section 'sec' cannot contain both thread-local and other variables",
        };
        exe.getEmittedBin().addStepDependencies(test_step);
    };
}
