//! Usage: update ZIG ZIG_LIB_DIR WORK_DIR LINKER_FLAG
//!
//! Changes the size of one symbol with incremental updates, for each kind of section, and runs the program after each
//! one. A symbol that grows moves to the end of its section, and has to be able to grow there again.
const std = @import("std");

const Kind = enum { code, data, zeroes, sometimes_zeroes, constant, read_only, custom };

/// Each program looks at every part of the symbol. Behind its section are other sections, or nothing at all.
fn writeProgram(kind: Kind, len: u32, w: *std.Io.Writer) !void {
    switch (kind) {
        .code => {
            try w.writeAll(
                \\var one: u32 = 1;
                \\noinline fn count(start: u32) u32 {
                \\    var n = start;
                \\
            );
            for (0..len) |_| try w.writeAll("    n = n *% 3 +% one;\n");
            var expected: u32 = 5;
            for (0..len) |_| expected = expected *% 3 +% 1;
            try w.print(
                \\    return n;
                \\}}
                \\pub fn main() u8 {{
                \\    return if (count(5) == {d}) 0 else 1;
                \\}}
                \\
            , .{expected});
        },
        .data => try w.print(
            \\var values: [{d}]u32 = @splat(7);
            \\pub fn main() u8 {{
            \\    const p: *volatile [{d}]u32 = &values;
            \\    for (p) |*x| if (x.* != 7) return 1;
            \\    for (p, 0..) |*x, i| x.* = @intCast(i);
            \\    for (p, 0..) |*x, i| if (x.* != i) return 2;
            \\    return 0;
            \\}}
            \\
        , .{ len, len }),
        .zeroes => try w.print(
            \\var values: [{d}]u32 = @splat(0);
            \\pub fn main() u8 {{
            \\    const p: *volatile [{d}]u32 = &values;
            \\    for (p) |*x| if (x.* != 0) return 1;
            \\    for (p, 0..) |*x, i| x.* = @intCast(i);
            \\    for (p, 0..) |*x, i| if (x.* != i) return 2;
            \\    return 0;
            \\}}
            \\
        , .{ len, len }),
        // This changes its section too, and must not write over anything there.
        .sometimes_zeroes => {
            const value: u32 = if (len % 3 == 0) 0 else 7;
            try w.print(
                \\var other: [3000]u32 = @splat(5);
                \\var values: [{d}]u32 = @splat({d});
                \\var other_zeroes: [3000]u32 = @splat(0);
                \\var larger: [{d}]u32 = @splat(0);
                \\pub fn main() u8 {{
                \\    for (@as(*volatile [{d}]u32, &values)) |x| if (x != {d}) return 1;
                \\    for (@as(*volatile [3000]u32, &other)) |x| if (x != 5) return 2;
                \\    @memset(@as(*volatile [{d}]u32, &values), 9);
                \\    for (@as(*volatile [3000]u32, &other)) |x| if (x != 5) return 3;
                \\    for (@as(*volatile [3000]u32, &other_zeroes)) |x| if (x != 0) return 4;
                \\    for (@as(*volatile [{d}]u32, &larger)) |x| if (x != 0) return 5;
                \\    return 0;
                \\}}
                \\
            , .{ len, value, 3 * len, len, value, len, 3 * len });
        },
        .constant, .read_only => try w.print(
            \\const values: [{d}]u32{s} = @splat(7);
            \\pub fn main() u8 {{
            \\    const p: *const volatile [{d}]u32 = &values;
            \\    for (p) |*x| if (x.* != 7) return 1;
            \\    return 0;
            \\}}
            \\
        , .{ len, if (kind == .read_only) " linksection(\".rodata\")" else "", len }),
        // Nothing else can be in there, also after the symbol became smaller.
        .custom => try w.print(
            \\export var entries: [{d}]u32 linksection("entries") = @splat(7);
            \\extern var __start_entries: u32;
            \\extern var __stop_entries: u32;
            \\pub fn main() u8 {{
            \\    const len = (@intFromPtr(&__stop_entries) - @intFromPtr(&__start_entries)) / 4;
            \\    if (len != {d}) return 1;
            \\    const p: [*]volatile u32 = @ptrCast(&__start_entries);
            \\    for (p[0..len]) |*x| if (x.* != 7) return 2;
            \\    return 0;
            \\}}
            \\
        , .{ len, len }),
    }
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const cwd: std.Io.Dir = .cwd();
    const zig = try cwd.realPathFileAlloc(io, args[1], arena);
    const zig_lib = try cwd.realPathFileAlloc(io, args[2], arena);
    const dir = try cwd.createDirPathOpen(io, args[3], .{});
    defer dir.close(io);

    var failures: u32 = 0;
    for (std.enums.values(Kind)) |kind| for ([_][]const []const u8{ &.{"-fno-PIE"}, &.{ "-fPIE", "-fstrip" } }) |flags| {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{
            zig,
            "build-exe",
            "program.zig",
            "--zig-lib-dir",
            zig_lib,
            "--cache-dir",
            ".zig-cache",
            "-target",
            "x86_64-linux-none",
            "-fno-llvm",
            "-fno-lld",
            args[4],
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

        for ([_]u32{ 1, 20, 300, 2000, 9000, 40, 8000 }) |len| {
            var source: std.Io.Writer.Allocating = .init(arena);
            try writeProgram(kind, len, &source.writer);
            try dir.writeFile(io, .{ .sub_path = "program.zig", .data = source.written() });
            try client.serveBodylessMessage(.update);
            const digest = receiveDigest(arena, &client) catch |err| {
                std.debug.print("{t} with length {d} and {s}: {t}\n", .{ kind, len, flags[0], err });
                failures += 1;
                break;
            };
            const program = try std.fmt.allocPrint(arena, "./.zig-cache/o/{s}/program", .{
                &std.Build.Cache.binToHex(digest),
            });
            const result = try std.process.run(arena, io, .{
                .argv = &.{program},
                .cwd = .{ .dir = dir },
            });
            if (std.meta.eql(result.term, .{ .exited = 0 })) continue;
            std.debug.print("{t} with length {d} and {s}: {any}\n", .{ kind, len, flags[0], result.term });
            failures += 1;
            break;
        }
    };
    if (failures > 0) std.process.exit(1);
}

fn receiveDigest(arena: std.mem.Allocator, client: *const std.zig.Client) !std.Build.Cache.BinDigest {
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
                if (errors.errorMessageCount() == 0) return digest orelse error.MissingDigest;
                const message = errors.getErrorMessage(errors.getMessages()[0]);
                std.debug.panic("{s}", .{errors.nullTerminatedString(message.msg)});
            },
            else => {},
        }
    }
}
