pub fn build(b: *Build) void {
    const test_step = b.step("test", "Test the new ELF linker");
    b.default_step = test_step;

    if (b.graph.host.result.cpu.arch == .x86_64 and b.graph.host.result.os.tag == .linux) {
        addOne(b, test_step, b.graph.host, false, .static, false, false, "elf2-hello-native-selfhosted-static");
        addOne(b, test_step, b.graph.host, false, .dynamic, false, false, "elf2-hello-native-selfhosted-dynamic");
        addOne(b, test_step, b.graph.host, false, .static, true, false, "elf2-hello-native-selfhosted-static-pie");
        addOne(b, test_step, b.graph.host, false, .dynamic, true, false, "elf2-hello-native-selfhosted-dynamic-pie");
        addOne(b, test_step, b.graph.host, true, .static, false, false, "elf2-hello-native-llvm-static");
        addOne(b, test_step, b.graph.host, true, .dynamic, false, false, "elf2-hello-native-llvm-dynamic");
        addShared(b, test_step, b.graph.host, false);
        addShared(b, test_step, b.graph.host, true);
        addThreadLocalPointer(b, test_step, b.graph.host, .dynamic, false);
        addThreadLocalPointer(b, test_step, b.graph.host, .dynamic, true);
        addExportedVariable(b, test_step, b.graph.host);
        addCopiedVariable(b, test_step, b.graph.host);
    }

    const x86_64_linux_target: Build.ResolvedTarget = b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
    });
    addOne(b, test_step, x86_64_linux_target, false, .static, false, false, "elf2-hello-selfhosted-static");
    addOne(b, test_step, x86_64_linux_target, false, .static, true, false, "elf2-hello-selfhosted-static-pie");
    addOne(b, test_step, x86_64_linux_target, true, .static, false, false, "elf2-hello-llvm-static");
    addOne(b, test_step, x86_64_linux_target, false, .static, false, true, "elf2-hello-selfhosted-static-libc");
    addOne(b, test_step, x86_64_linux_target, false, .static, true, true, "elf2-hello-selfhosted-static-libc-pie");
    addOne(b, test_step, x86_64_linux_target, true, .static, false, true, "elf2-hello-llvm-static-libc");
    addImageBase(b, test_step, x86_64_linux_target);
    addSymbolSize(b, test_step, x86_64_linux_target);
    addSectionSize(b, test_step, x86_64_linux_target);
    for ([_]bool{ false, true }) |pie| addStartStop(b, test_step, x86_64_linux_target, pie);
    addInitArray(b, test_step, x86_64_linux_target);
    addThreadLocalPointer(b, test_step, x86_64_linux_target, .static, false);
    addThreadLocalPointer(b, test_step, x86_64_linux_target, .static, true);
}

/// Without libc, the library has no dependency and no symbol versions.
fn addShared(b: *Build, test_step: *Build.Step, target: Build.ResolvedTarget, lib_link_libc: bool) void {
    const lib = b.addLibrary(.{
        .name = if (lib_link_libc) "elf2-add-libc" else "elf2-add",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("add.zig"),
            .target = target,
            .optimize = .debug,
            .link_libc = lib_link_libc,
        }),
    });
    lib.use_new_linker = true;
    lib.use_llvm = false;

    const exe = b.addExecutable(.{
        .name = if (lib_link_libc) "elf2-use-shared-libc" else "elf2-use-shared",
        .root_module = b.createModule(.{
            .root_source_file = b.path("use_shared.zig"),
            .target = target,
            .optimize = .debug,
            .link_libc = true,
        }),
    });
    exe.use_new_linker = true;
    exe.use_llvm = false;
    exe.root_module.linkLibrary(lib);

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    run.skip_foreign_checks = true;
    test_step.dependOn(&run.step);
}

/// The code of a Zig library does not use the GOT for the variables which it exports, so a program
/// with a copy of such a variable sees another value. A C library would use the copy.
fn addExportedVariable(b: *Build, test_step: *Build.Step, target: Build.ResolvedTarget) void {
    for ([_]enum { zig, c }{ .zig, .c }) |language| {
        const lib_module = b.createModule(.{
            .root_source_file = if (language == .zig) b.path("exported_variable.zig") else null,
            .target = target,
            .optimize = .debug,
            .single_threaded = true,
        });
        if (language == .c) lib_module.addCSourceFile(.{ .file = b.path("exported_variable.c") });
        const lib = b.addLibrary(.{
            .name = b.fmt("elf2-exported-variable-{t}", .{language}),
            .linkage = .dynamic,
            .root_module = lib_module,
        });
        if (language == .zig) {
            lib.use_new_linker = true;
            lib.use_llvm = false;
        }

        for ([_][]const u8{ "use_exported_variable", "point_to_exported_variable" }) |name| {
            for ([_]bool{ false, true }) |strip| for ([_]bool{ false, true }) |pie| {
                const exe = b.addExecutable(.{
                    .name = b.fmt("elf2-{s}-{t}{s}{s}", .{
                        name,
                        language,
                        if (strip) "-strip" else "",
                        if (pie) "-pie" else "",
                    }),
                    .root_module = b.createModule(.{
                        .root_source_file = b.path(b.fmt("{s}.zig", .{name})),
                        .target = target,
                        .optimize = .debug,
                        .strip = strip,
                        .link_libc = true,
                    }),
                });
                exe.use_new_linker = true;
                exe.use_llvm = false;
                if (pie) exe.pie = true;
                exe.root_module.linkLibrary(lib);

                const run = b.addRunArtifact(exe);
                run.expectExitCode(0);
                run.skip_foreign_checks = true;
                test_step.dependOn(&run.step);
            };
        }

        addExportedVariableUpdates(b, test_step, target, lib, false);
    }
}

fn addExportedVariableUpdates(
    b: *Build,
    test_step: *Build.Step,
    target: Build.ResolvedTarget,
    lib: *Build.Step.Compile,
    protected: bool,
) void {
    const update = b.addExecutable(.{
        .name = "update_exported_variable",
        .root_module = b.createModule(.{
            .root_source_file = b.path("update_exported_variable.zig"),
            .target = target,
            .optimize = .debug,
        }),
    });
    const run = b.addRunArtifact(update);
    run.addFileArg(.zig_exe);
    run.addDirectoryArg(.zig_lib);
    run.addFileArg(lib.getEmittedBin());
    run.addArg(target.result.dynamic_linker.get() orelse return);
    _ = run.addOutputDirectoryArg("update");
    if (protected) run.addArg("--protected");
    run.expectExitCode(0);
    test_step.dependOn(&run.step);
}

/// A copy of a variable works if its library uses the copy, which it never does if it is protected.
fn addCopiedVariable(b: *Build, test_step: *Build.Step, target: Build.ResolvedTarget) void {
    for ([_]bool{ false, true }) |protected| {
        const lib_module = b.createModule(.{
            .root_source_file = if (protected) b.path("protected_variable.zig") else null,
            .target = target,
            .optimize = .debug,
            .single_threaded = true,
        });
        if (!protected) lib_module.addCSourceFile(.{ .file = b.path("exported_variable.c") });
        const lib = b.addLibrary(.{
            .name = if (protected) "elf2-protected-variable" else "elf2-copied-variable",
            .linkage = .dynamic,
            .root_module = lib_module,
        });
        if (protected) {
            lib.use_new_linker = true;
            lib.use_llvm = false;
        }

        const exe = b.addExecutable(.{
            .name = if (protected) "elf2-copy-protected-variable" else "elf2-copy-variable",
            .root_module = b.createModule(.{
                .root_source_file = b.path("copy_exported_variable.zig"),
                .target = target,
                .optimize = .debug,
                .link_libc = true,
            }),
        });
        exe.use_new_linker = true;
        exe.use_llvm = false;
        exe.pie = false;
        exe.root_module.linkLibrary(lib);

        if (protected) {
            exe.expect_errors = .{
                .contains = "error: cannot copy 'variable' into the executable: the symbol is protected in shared library '/?/'",
            };
            exe.getEmittedBin().addStepDependencies(test_step);
            addExportedVariableUpdates(b, test_step, target, lib, true);
        } else {
            const run = b.addRunArtifact(exe);
            run.expectExitCode(0);
            run.skip_foreign_checks = true;
            test_step.dependOn(&run.step);
        }
    }
}

/// An object with only definitions, then one which makes the linker create `.init_array`. That used
/// one more place in the list of nodes with global symbols than was reserved, which failed only if
/// the list was full, as it was with 29 functions.
fn addInitArray(b: *Build, test_step: *Build.Step, target: Build.ResolvedTarget) void {
    const start = addInitArrayObject(b, target, b.path("init_array.c"), &.{"-DSTART"});
    const constructor = addInitArrayObject(b, target, b.path("init_array.c"), &.{"-DCONSTRUCTOR"});
    for (25..33) |functions_len| {
        var source: std.Io.Writer.Allocating = .init(b.allocator);
        for (0..functions_len) |i| source.writer.print("void f{d}(void) {{}}\n", .{i}) catch @panic("OOM");
        const functions = addInitArrayObject(
            b,
            target,
            b.addWriteFiles().add("functions.c", source.written()),
            &.{"-ffunction-sections"},
        );

        const exe = b.addExecutable(.{
            .name = b.fmt("elf2-init-array-{d}", .{functions_len}),
            .root_module = b.createModule(.{ .target = target, .optimize = .debug }),
        });
        exe.use_new_linker = true;
        exe.use_llvm = false;
        exe.bundle_compiler_rt = false;
        exe.bundle_ubsan_rt = false;
        exe.root_module.addObject(start);
        exe.root_module.addObject(functions);
        exe.root_module.addObject(constructor);

        const run = b.addRunArtifact(exe);
        run.expectExitCode(7);
        run.skip_foreign_checks = true;
        test_step.dependOn(&run.step);
    }
}
fn addInitArrayObject(
    b: *Build,
    target: Build.ResolvedTarget,
    file: Build.LazyPath,
    flags: []const []const u8,
) *Build.Step.Compile {
    const obj = b.addObject(.{
        .name = "init_array",
        .root_module = b.createModule(.{ .target = target, .optimize = .fast }),
    });
    obj.root_module.addCSourceFile(.{ .file = file, .flags = flags });
    return obj;
}

fn addImageBase(b: *Build, test_step: *Build.Step, target: Build.ResolvedTarget) void {
    const exe = b.addExecutable(.{
        .name = "elf2-image-base",
        .root_module = b.createModule(.{
            .root_source_file = b.path("image_base.zig"),
            .target = target,
            .optimize = .debug,
        }),
    });
    exe.use_new_linker = true;
    exe.use_llvm = false;
    exe.image_base = 0x10000000;

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    run.skip_foreign_checks = true;
    test_step.dependOn(&run.step);
}

/// Assembly can ask the linker for the size of a symbol.
fn addSymbolSize(b: *Build, test_step: *Build.Step, target: Build.ResolvedTarget) void {
    const assembly = b.addObject(.{
        .name = "symbol_size_x86_64",
        .root_module = b.createModule(.{ .target = target, .optimize = .debug }),
    });
    assembly.root_module.addAssemblyFile(b.path("symbol_size_x86_64.s"));

    const exe = b.addExecutable(.{
        .name = "elf2-symbol-size",
        .root_module = b.createModule(.{
            .root_source_file = b.path("symbol_size.zig"),
            .target = target,
            .optimize = .debug,
        }),
    });
    exe.use_new_linker = true;
    exe.use_llvm = false;
    exe.root_module.addObject(assembly);

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    run.skip_foreign_checks = true;
    test_step.dependOn(&run.step);
}

/// `__start_x` and `__stop_x` are addresses, also if the section has thread-local variables.
fn addStartStop(b: *Build, test_step: *Build.Step, target: Build.ResolvedTarget, pie: bool) void {
    const exe = b.addExecutable(.{
        .name = if (pie) "elf2-start-stop-pie" else "elf2-start-stop",
        .root_module = b.createModule(.{
            .root_source_file = b.path("start_stop.zig"),
            .target = target,
            .optimize = .debug,
        }),
    });
    exe.use_new_linker = true;
    exe.use_llvm = false;
    if (pie) exe.pie = true;

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    run.skip_foreign_checks = true;
    test_step.dependOn(&run.step);
}

/// The size of a custom section does not include room for more input sections.
fn addSectionSize(b: *Build, test_step: *Build.Step, target: Build.ResolvedTarget) void {
    const assembly = b.addObject(.{
        .name = "section_size_x86_64",
        .root_module = b.createModule(.{ .target = target, .optimize = .debug }),
    });
    assembly.root_module.addAssemblyFile(b.path("section_size_x86_64.s"));

    const exe = b.addExecutable(.{
        .name = "elf2-section-size",
        .root_module = b.createModule(.{
            .root_source_file = b.path("section_size.zig"),
            .target = target,
            .optimize = .debug,
        }),
    });
    exe.use_new_linker = true;
    exe.use_llvm = false;
    exe.root_module.addObject(assembly);

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    run.skip_foreign_checks = true;
    test_step.dependOn(&run.step);
}

/// A pointer in the initial value of a thread local needs a runtime relocation in a PIE, and in
/// every dynamic executable if it points to an extern symbol.
fn addThreadLocalPointer(
    b: *Build,
    test_step: *Build.Step,
    target: Build.ResolvedTarget,
    link_mode: std.lang.LinkMode,
    pie: bool,
) void {
    const exe = b.addExecutable(.{
        .name = b.fmt("elf2-thread-local-pointer-{t}{s}", .{ link_mode, if (pie) "-pie" else "" }),
        .root_module = b.createModule(.{
            .root_source_file = b.path("thread_local_pointer.zig"),
            .target = target,
            .optimize = .debug,
            .link_libc = link_mode == .dynamic,
        }),
        .linkage = link_mode,
    });
    exe.use_new_linker = true;
    exe.use_llvm = false;
    if (pie) exe.pie = true;

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    run.skip_foreign_checks = true;
    test_step.dependOn(&run.step);
}

fn addOne(
    b: *Build,
    test_step: *Build.Step,
    target: Build.ResolvedTarget,
    use_llvm: bool,
    link_mode: std.lang.LinkMode,
    pie: bool,
    force_link_libc: bool,
    name: []const u8,
) void {
    const mod = b.createModule(.{
        .root_source_file = b.path("hello.zig"),
        .target = target,
        .optimize = .debug,
        .link_libc = link_mode == .dynamic or force_link_libc,
    });
    const exe = b.addExecutable(.{
        .name = name,
        .root_module = mod,
        .linkage = link_mode,
    });
    exe.use_new_linker = true;
    exe.use_llvm = use_llvm;
    if (pie) exe.pie = true;

    const run = b.addRunArtifact(exe);
    run.expectExitCode(0);
    run.expectStdOutEqual("Hello, World!\n");
    run.skip_foreign_checks = true;

    test_step.dependOn(&run.step);
}

const std = @import("std");
const Build = std.Build;
