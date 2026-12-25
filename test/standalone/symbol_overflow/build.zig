const std = @import("std");
const Build = std.Build;

/// A symbol below 2 GiB with an offset that ends above it does not fit in the 32 bits of an instruction. The linker has
/// to say so instead of writing another address.
pub fn build(b: *Build) void {
    const test_step = b.step("test", "Test it");
    b.default_step = test_step;

    const host = b.graph.host.result;
    if (host.cpu.arch != .x86_64 or host.os.tag != .linux) return;

    for ([_]std.builtin.Optimize{ .debug, .safe, .fast }) |optimize| for ([_]bool{ false, true }) |use_new_linker| {
        for ([_]u32{ 1 << 20, (1 << 24) - 256 }, [_]bool{ true, false }) |offset, fits| {
            const options = b.addOptions();
            options.addOption(u32, "offset", offset);
            const exe = b.addExecutable(.{
                .name = b.fmt("symbol-overflow-{t}-{d}{s}", .{ optimize, offset, if (use_new_linker) "-new-linker" else "" }),
                .linkage = .static,
                .root_module = b.createModule(.{
                    .root_source_file = b.path("main.zig"),
                    .target = b.graph.host,
                    .optimize = optimize,
                    // Debug info would keep the address in a register.
                    .strip = true,
                }),
                .use_llvm = false,
                .use_lld = false,
            });
            exe.use_new_linker = use_new_linker;
            exe.pie = false;
            exe.image_base = (1 << 31) - (1 << 24);
            exe.root_module.addOptions("options", options);
            if (fits) {
                const run = b.addRunArtifact(exe);
                run.expectExitCode(0);
                test_step.dependOn(&run.step);
            } else {
                exe.expect_errors = .{ .contains = if (use_new_linker)
                    "relocations: overflow"
                else
                    "does not reach 'main.words'" };
                // Otherwise, this is not linked.
                _ = exe.getEmittedBin();
                test_step.dependOn(&exe.step);
            }
        }
    };
}
