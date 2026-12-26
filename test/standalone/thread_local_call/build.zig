const std = @import("std");
const Build = std.Build;

pub fn build(b: *Build) void {
    const test_step = b.step("test", "Test it");
    b.default_step = test_step;

    // `__tls_get_addr` of glibc is found with `dlsym`, and what it may overwrite depends on the architecture.
    const host = b.graph.host.result;
    if (host.cpu.arch != .x86_64 or host.os.tag != .linux or !host.abi.isGnu()) return;

    for ([_]std.lang.OptimizeMode{ .debug, .safe, .fast }) |optimize| {
        for ([_]bool{ false, true }) |use_new_linker| for ([_]bool{ false, true }) |strip| {
            add(b, test_step, optimize, use_new_linker, strip);
        };
    }
}

fn add(b: *Build, test_step: *Build.Step, optimize: std.lang.OptimizeMode, use_new_linker: bool, strip: bool) void {
    const suffix = b.fmt("{t}{s}{s}", .{
        optimize,
        if (use_new_linker) "-new-linker" else "",
        if (strip) "-strip" else "",
    });
    const library = b.addLibrary(.{
        .name = b.fmt("thread-local-call-library-{s}", .{suffix}),
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("library.zig"),
            .target = b.graph.host,
            .optimize = optimize,
            .strip = strip,
            .link_libc = true,
        }),
        .use_llvm = false,
        .use_lld = false,
    });
    library.use_new_linker = use_new_linker;

    const exe = b.addExecutable(.{
        .name = b.fmt("thread-local-call-{s}", .{suffix}),
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = b.graph.host,
            .optimize = .debug,
            .link_libc = true,
        }),
        .use_llvm = false,
        .use_lld = false,
    });
    // The library must find the `__tls_get_addr` of the program.
    exe.rdynamic = true;
    exe.root_module.linkLibrary(library);

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    test_step.dependOn(&run.step);
}
