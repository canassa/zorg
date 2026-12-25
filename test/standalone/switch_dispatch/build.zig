const std = @import("std");

/// The self-hosted x86_64 backend jumps through a table of addresses if those do not change when the program
/// is loaded, and through one of distances if they do.
pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test the programs");
    b.default_step = test_step;

    const target = b.graph.host;
    if (target.result.cpu.arch != .x86_64 or target.result.ofmt != .elf) return;

    for ([_]std.builtin.Optimize{ .debug, .safe, .fast }) |optimize| for ([_]bool{ false, true }) |new_linker| {
        const context: Context = .{ .b = b, .test_step = test_step, .optimize = optimize, .new_linker = new_linker };
        for ([_]bool{ false, true }) |libc| {
            context.addProgram(.{ .libc = libc, .is_absolute = true });
            context.addProgram(.{ .libc = libc, .pie = true, .is_absolute = false });
        }
        // Whoever compiles an object or a library with PIC does not know what it becomes a part of.
        for ([_]Library.Kind{ .object, .static, .dynamic }) |kind| for ([_]bool{ false, true }) |pie| {
            context.addProgram(.{
                .libc = kind == .dynamic,
                .pie = pie,
                .is_absolute = !pie,
                .library = .{ .kind = kind, .pic = true, .is_absolute = false },
            });
        };
        for ([_]Library.Kind{ .object, .static }) |kind| context.addProgram(.{
            .is_absolute = true,
            .library = .{ .kind = kind, .pic = false, .is_absolute = true },
        });
    };
}

const Library = struct {
    kind: Kind,
    pic: bool,
    is_absolute: bool,

    const Kind = enum { object, static, dynamic };
};

const Program = struct {
    libc: bool = false,
    pie: bool = false,
    is_absolute: bool,
    library: ?Library = null,
};

const Context = struct {
    b: *std.Build,
    test_step: *std.Build.Step,
    optimize: std.builtin.Optimize,
    new_linker: bool,

    fn addProgram(context: Context, program: Program) void {
        const b = context.b;
        const options = b.addOptions();
        options.addOption(bool, "is_absolute", program.is_absolute);
        options.addOption(bool, "has_library", program.library != null);
        options.addOption(bool, "is_library_absolute", if (program.library) |library| library.is_absolute else false);

        const module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .optimize = context.optimize,
            .target = b.graph.host,
            .link_libc = program.libc,
        });
        module.addOptions("options", options);
        if (program.library) |library| {
            const library_module = b.createModule(.{
                .root_source_file = b.path("library.zig"),
                .optimize = context.optimize,
                .target = b.graph.host,
                .pic = library.pic,
            });
            switch (library.kind) {
                .object => module.addObject(b.addObject(.{ .name = "switches", .root_module = library_module, .use_llvm = false })),
                .static, .dynamic => {
                    const compile = b.addLibrary(.{
                        .name = "switches",
                        .linkage = if (library.kind == .static) .static else .dynamic,
                        .root_module = library_module,
                        .use_llvm = false,
                    });
                    if (library.kind == .dynamic) compile.use_new_linker = context.new_linker;
                    module.linkLibrary(compile);
                },
            }
        }
        const exe = b.addExecutable(.{ .name = "main", .root_module = module, .use_llvm = false });
        exe.pie = program.pie;
        exe.use_new_linker = context.new_linker;

        const run = b.addRunArtifact(exe);
        run.expectExitCode(0);
        context.test_step.dependOn(&run.step);
    }
};
