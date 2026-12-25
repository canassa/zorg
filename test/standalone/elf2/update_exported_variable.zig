//! Usage: update_exported_variable ZIG ZIG_LIB_DIR LIBRARY DYNAMIC_LINKER WORK_DIR
//!
//! Builds a program with incremental updates which start and stop to use a variable of the shared
//! library, and runs it after each one.
const std = @import("std");

const update_sources = [_][]const u8{
    // Nothing uses the variable.
    \\extern fn increment() void;
    \\extern fn address() *u32;
    \\var pointer: usize = 0;
    \\pub fn main() u8 {
    \\    increment();
    \\    if (address().* != 2) return 1;
    \\    return if (@as(*volatile usize, &pointer).* == 0) 0 else 2;
    \\}
    ,
    // Code, debug info and data use it.
    \\extern var variable: u32;
    \\extern fn increment() void;
    \\extern fn address() *u32;
    \\var pointer: *u32 = &variable;
    \\pub fn main() u8 {
    \\    increment();
    \\    if (variable != 2) return 1;
    \\    if (address() != &variable) return 2;
    \\    return if (@as(*volatile *u32, &pointer).* == address()) 0 else 3;
    \\}
    ,
    // Only code and debug info use it. A runtime relocation which is left over would write to `pointer`.
    \\extern var variable: u32;
    \\extern fn increment() void;
    \\extern fn address() *u32;
    \\var pointer: usize = 0;
    \\pub fn main() u8 {
    \\    increment();
    \\    if (variable != 2) return 1;
    \\    if (address() != &variable) return 2;
    \\    return if (@as(*volatile usize, &pointer).* == 0) 0 else 3;
    \\}
    ,
};

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const cwd: std.Io.Dir = .cwd();
    const zig = try cwd.realPathFileAlloc(io, args[1], arena);
    const zig_lib = try cwd.realPathFileAlloc(io, args[2], arena);
    const library = try cwd.realPathFileAlloc(io, args[3], arena);
    const dynamic_linker = args[4];
    const dir = try cwd.createDirPathOpen(io, args[5], .{});
    defer dir.close(io);

    for ([_][]const []const u8{ &.{}, &.{"-fstrip"}, &.{"-fPIE"} }) |flags| {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{
            zig,
            "build-exe",
            "program.zig",
            library,
            "-rpath",
            std.Io.Dir.path.dirname(library).?,
            "--dynamic-linker",
            dynamic_linker,
            "--zig-lib-dir",
            zig_lib,
            "--cache-dir",
            ".zig-cache",
            "-target",
            "x86_64-linux",
            "-fno-llvm",
            "-fnew-linker",
            "-fsingle-threaded",
            "-fincremental",
            "--listen=-",
        });
        try argv.appendSlice(arena, flags);
        var compiler = try std.process.spawn(io, .{
            .argv = argv.items,
            .cwd = .{ .dir = dir },
            .stdin = .pipe,
            .stdout = .pipe,
        });
        defer compiler.kill(io);
        var writer = compiler.stdin.?.writerStreaming(io, &.{});
        var buffer: [4096]u8 = undefined;
        var reader = compiler.stdout.?.readerStreaming(io, &buffer);
        const client: std.zig.Client = .{ .in = &reader.interface, .out = &writer.interface };

        for (update_sources, 0..) |source, update_index| {
            try dir.writeFile(io, .{ .sub_path = "program.zig", .data = source });
            try client.serveBodylessMessage(.update);
            const digest = try receiveResult(arena, &client);
            const program = try std.fmt.allocPrint(arena, "./.zig-cache/o/{s}/program", .{
                &std.Build.Cache.binToHex(digest),
            });
            const result = try std.process.run(arena, io, .{
                .argv = &.{program},
                .cwd = .{ .dir = dir },
            });
            if (!std.meta.eql(result.term, .{ .exited = 0 })) {
                std.debug.panic("update {d} with {any}: {any}", .{ update_index, flags, result.term });
            }
        }
    }
}

fn receiveResult(arena: std.mem.Allocator, client: *const std.zig.Client) !std.Build.Cache.BinDigest {
    var digest: ?std.Build.Cache.BinDigest = null;
    while (true) {
        const header = try client.receiveMessage();
        const body = try client.in.readAlloc(arena, header.bytes_len);
        switch (header.tag) {
            .emit_digest => {
                digest = body[@sizeOf(std.zig.Server.Message.EmitDigest)..][0..std.Build.Cache.bin_digest_len].*;
            },
            .error_bundle => {
                const errors = try std.zig.Server.allocErrorBundle(arena, body);
                if (errors.errorMessageCount() > 0) return error.CompileErrors;
                return digest orelse error.MissingDigest;
            },
            else => {},
        }
    }
}
