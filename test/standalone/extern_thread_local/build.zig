const std = @import("std");
const Build = std.Build;

pub fn build(b: *Build) void {
    const test_step = b.step("test", "Test it");
    b.default_step = test_step;

    // Other architectures and formats need LLVM, or do not have this in their backend.
    const host = b.graph.host.result;
    if (host.cpu.arch != .x86_64 or host.os.tag != .linux) return;

    for ([_]bool{ false, true }) |use_new_linker| for ([_]bool{ false, true }) |pie| {
        add(b, test_step, .static, use_new_linker, pie);
        add(b, test_step, .dynamic, use_new_linker, pie);
    };
}

fn add(b: *Build, test_step: *Build.Step, link_mode: std.lang.LinkMode, use_new_linker: bool, pie: bool) void {
    const dynamic = link_mode == .dynamic;
    const suffix = b.fmt("{t}{s}{s}", .{
        link_mode,
        if (use_new_linker) "-new-linker" else "",
        if (pie) "-pie" else "",
    });
    const options = b.addOptions();
    options.addOption(bool, "has_library", dynamic);

    const exe = b.addExecutable(.{
        .name = b.fmt("extern-thread-local-{s}", .{suffix}),
        .linkage = link_mode,
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = b.graph.host,
            .optimize = .debug,
            .link_libc = dynamic,
        }),
        .use_llvm = false,
        .use_lld = false,
    });
    exe.use_new_linker = use_new_linker;
    exe.pie = pie;
    exe.root_module.addOptions("options", options);
    exe.root_module.addObject(addObject(b, "object", suffix, pie));

    if (dynamic) {
        const library = b.addLibrary(.{
            .name = b.fmt("extern-thread-local-library-{s}", .{suffix}),
            .linkage = .dynamic,
            .root_module = b.createModule(.{
                .root_source_file = b.path("library.zig"),
                .target = b.graph.host,
                .optimize = .debug,
                .link_libc = true,
            }),
            .use_llvm = false,
            .use_lld = false,
        });
        library.use_new_linker = use_new_linker;
        library.root_module.addObject(addObject(b, "inner", suffix, true));
        exe.root_module.linkLibrary(library);
    }

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    test_step.dependOn(&run.step);
}

fn addObject(b: *Build, name: []const u8, suffix: []const u8, pic: bool) *Build.Step.Compile {
    return b.addObject(.{
        .name = b.fmt("{s}-{s}", .{ name, suffix }),
        .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("{s}.zig", .{name})),
            .target = b.graph.host,
            .optimize = .debug,
            .pic = pic,
        }),
        .use_llvm = false,
        .use_lld = false,
    });
}
