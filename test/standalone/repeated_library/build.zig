//! Links the same libraries more than once. The linker keeps the name of a library to recognize it the next time.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const test_step = b.step("test", "Test the program");
    b.default_step = test_step;

    const target = b.resolveTargetQuery(.{ .cpu_arch = .x86_64, .os_tag = .linux, .abi = .none });

    // Every function has an old version, for which the linker adds a name to those of the library. Then all of the
    // names go to another place in memory, unless there is room behind them.
    const function_counts = [_]usize{ 8, 11, 16, 22, 32, 45, 64, 90, 128, 181, 256, 362 };
    var libraries: [function_counts.len]*std.Build.Step.Compile = undefined;
    for (&libraries, function_counts, 0..) |*library, function_count, i| {
        var source: std.Io.Writer.Allocating = .init(b.allocator);
        for (0..function_count) |n| source.writer.print(
            \\int library_{d}_old_{d}(void) {{ return 1; }}
            \\int library_{d}_new_{d}(void) {{ return 2; }}
            \\__asm__(".symver library_{d}_old_{d}, library_{d}_function_{d}@OLD");
            \\__asm__(".symver library_{d}_new_{d}, library_{d}_function_{d}@@NEW");
            \\
        , .{ i, n, i, n, i, n, i, n, i, n, i, n }) catch @panic("OOM");

        library.* = b.addLibrary(.{
            .linkage = .dynamic,
            .name = b.fmt("repeated{d}", .{i}),
            .use_llvm = true,
            .use_lld = true,
            .root_module = b.createModule(.{ .target = target, .optimize = .debug }),
        });
        library.*.bundle_compiler_rt = false;
        const files = b.addWriteFiles();
        library.*.root_module.addCSourceFile(.{ .file = files.add("library.c", source.written()) });
        library.*.setVersionScript(files.add("versions", "OLD { global: *_function_*; }; NEW { } OLD;"));
    }

    const check = b.addExecutable(.{
        .name = "check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("check.zig"),
            .target = b.graph.host,
            .optimize = .debug,
        }),
    });
    const main = b.addWriteFiles().add("main.zig", "pub fn main() void {}");
    for ([_][]const u8{ "-fno-new-linker", "-fnew-linker" }) |linker| {
        // The build system leaves out repeated libraries, so this calls the compiler itself.
        const link = std.Build.Step.Run.create(b, b.fmt("link {s}", .{linker}));
        link.addFileArg(.zig_exe);
        link.addArgs(&.{ "build-exe", "-target", "x86_64-linux-none", "-fsingle-threaded" });
        link.addArgs(&.{ "-fno-llvm", "-fno-lld", linker, "--zig-lib-dir" });
        link.addDirectoryArg(.zig_lib);
        link.addArg("--cache-dir");
        _ = link.addOutputDirectoryArg("cache");
        link.addArg("--global-cache-dir");
        _ = link.addOutputDirectoryArg("global-cache");
        const program = link.addPrefixedOutputFileArg("-femit-bin=", "program");
        for (libraries) |library| link.addPrefixedDirectoryArg("-L", library.getEmittedBinDirectory());
        for (0..4) |_| for (libraries) |library| link.addArg(b.fmt("-needed-l{s}", .{library.name}));
        link.addFileArg(main);
        link.expectExitCode(0);

        const run = b.addRunArtifact(check);
        run.addFileArg(program);
        for (libraries) |library| run.addArg(b.fmt("lib{s}.so", .{library.name}));
        run.expectExitCode(0);
        test_step.dependOn(&run.step);
    }
}
