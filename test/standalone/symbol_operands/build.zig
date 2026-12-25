const std = @import("std");
const Build = std.Build;

/// The address of a variable or constant can be a part of many instructions, with and without an index. What the
/// linker has to write there depends on the output, and on where the symbol is.
pub fn build(b: *Build) void {
    const test_step = b.step("test", "Test it");
    b.default_step = test_step;

    const host = b.graph.host.result;
    if (host.cpu.arch != .x86_64 or host.os.tag != .linux) return;

    for ([_]std.builtin.Optimize{ .debug, .safe, .fast }) |optimize| for ([_]bool{ false, true }) |use_new_linker| {
        for ([_]bool{ false, true }) |pie| add(b, test_step, optimize, use_new_linker, pie, false);
        add(b, test_step, optimize, use_new_linker, true, true);
    };
}

fn add(b: *Build, test_step: *Build.Step, optimize: std.builtin.Optimize, use_new_linker: bool, pie: bool, has_library: bool) void {
    const suffix = b.fmt("{t}{s}{s}{s}", .{
        optimize,
        if (use_new_linker) "-new-linker" else "",
        if (pie) "-pie" else "",
        if (has_library) "-library" else "",
    });
    const options = b.addOptions();
    options.addOption(bool, "has_library", has_library);

    const exe = b.addExecutable(.{
        .name = b.fmt("symbol-operands-{s}", .{suffix}),
        .linkage = if (has_library) .dynamic else .static,
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            .link_libc = has_library,
        }),
        .use_llvm = false,
        .use_lld = false,
    });
    exe.use_new_linker = use_new_linker;
    exe.pie = pie;
    exe.root_module.addOptions("options", options);

    if (has_library) {
        const library = b.addLibrary(.{
            .name = b.fmt("symbol-operands-library-{s}", .{suffix}),
            .linkage = .dynamic,
            .root_module = b.createModule(.{
                .root_source_file = b.path("library.zig"),
                .target = b.graph.host,
                .optimize = optimize,
                .link_libc = true,
            }),
            .use_llvm = false,
            .use_lld = false,
        });
        library.use_new_linker = use_new_linker;
        exe.root_module.linkLibrary(library);
    }

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    test_step.dependOn(&run.step);
}
