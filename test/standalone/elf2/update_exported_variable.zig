//! Usage: update_exported_variable ZIG ZIG_LIB_DIR LIBRARY DYNAMIC_LINKER WORK_DIR [--protected]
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

/// For a library which protects the variable.
const protected_sources = [_][]const u8{
    // Works without a copy.
    \\extern var variable: u32;
    \\extern fn increment() void;
    \\extern fn address() *u32;
    \\pub fn main() u8 {
    \\    increment();
    \\    return if (variable == 2 and address() == &variable) 0 else 1;
    \\}
    ,
    // Needs a copy.
    \\extern var variable: u32;
    \\const pointer: *u32 linksection(".rodata") = &variable;
    \\pub fn main() u8 {
    \\    return @intCast(@as(*const volatile *u32, &pointer).*.*);
    \\}
    ,
    // The same as at first. The error has to go away.
    \\extern var variable: u32;
    \\extern fn increment() void;
    \\extern fn address() *u32;
    \\pub fn main() u8 {
    \\    increment();
    \\    return if (variable == 2 and address() == &variable) 0 else 1;
    \\}
    ,
};
const protected_error = "cannot copy 'variable' into the executable: the symbol is protected in shared library";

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
    const protected = args.len > 6;
    const sources: []const []const u8 = if (protected) &protected_sources else &update_sources;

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

        for (sources, 0..) |source, update_index| {
            try dir.writeFile(io, .{ .sub_path = "program.zig", .data = source });
            try client.serveBodylessMessage(.update);
            const digest = switch (try receiveResult(arena, &client)) {
                .digest => |digest| digest,
                .@"error" => |message| {
                    if (protected and update_index == 1 and
                        std.mem.startsWith(u8, message, protected_error)) continue;
                    std.debug.panic("update {d}: {s}", .{ update_index, message });
                },
            };
            if (protected and update_index == 1) @panic("missing error for the protected variable");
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

const Result = union(enum) { digest: std.Build.Cache.BinDigest, @"error": []const u8 };

fn receiveResult(arena: std.mem.Allocator, client: *const std.zig.Client) !Result {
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
                if (errors.errorMessageCount() > 0) {
                    const message = errors.getErrorMessage(errors.getMessages()[0]);
                    return .{ .@"error" = errors.nullTerminatedString(message.msg) };
                }
                return .{ .digest = digest orelse return error.MissingDigest };
            },
            else => {},
        }
    }
}
