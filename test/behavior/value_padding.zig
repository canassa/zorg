const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;

const Reply = struct { task: i16, facial: i16, group: bool };
const Fat = extern struct { a: u8, b: u32, c: u8, d: u64, e: u16 };

/// Leaves bytes that are not zero in the stack that later calls use.
noinline fn dirtyStack() void {
    var words: [128]u64 = undefined;
    for (&words, 1..) |*word, i| word.* = 0x7f7f_7f7f_7f7f_7f7f ^ i;
    std.mem.doNotOptimizeAway(&words);
}

fn Mover(comptime T: type) type {
    return struct {
        inline fn readInline(p: *const T) T {
            const value = p.*;
            return value;
        }
        noinline fn read(p: *const T) T {
            const value = p.*;
            return value;
        }
        noinline fn write(p: *T, value: T) void {
            p.* = value;
        }
        noinline fn moveInline(dst: *T, src: *const T) void {
            var value = readInline(src);
            std.mem.doNotOptimizeAway(&value);
            const other = value;
            dst.* = other;
        }
        noinline fn move(dst: *T, src: *const T) void {
            var value = read(src);
            std.mem.doNotOptimizeAway(&value);
            write(dst, value);
        }

        /// Every byte of a copy equals the original, also those of the padding.
        fn check(value: T) !void {
            const size = @sizeOf(T);
            for ([_]u8{ 0, 0x5a }) |fill| {
                var src: [size]u8 align(@alignOf(T)) = @splat(fill);
                const typed: *T = @ptrCast(&src);
                switch (@typeInfo(T)) {
                    .@"struct" => |info| inline for (info.field_names) |name| {
                        @field(typed, name) = @field(value, name);
                    },
                    else => typed.* = value,
                }
                std.mem.doNotOptimizeAway(&src);
                var dst: [size]u8 align(@alignOf(T)) = @splat(~fill);
                dirtyStack();
                moveInline(@ptrCast(&dst), typed);
                try expectEqualSlices(u8, &src, &dst);
                dst = @splat(~fill);
                dirtyStack();
                move(@ptrCast(&dst), typed);
                try expectEqualSlices(u8, &src, &dst);
            }
        }
    };
}

test "copies of values keep their padding" {
    // The language does not promise this. Programs that hash or compare the raw
    // bytes of zeroed memory with typed values in it depend on it all the same.
    if (builtin.zig_backend != .stage2_x86_64) return error.SkipZigTest;

    try Mover(Reply).check(.{ .task = 508, .facial = -1, .group = true });
    try Mover(Fat).check(.{ .a = 1, .b = 2, .c = 3, .d = 4, .e = 5 });
    try Mover(struct { a: u64, b: bool }).check(.{ .a = 1, .b = true });
    try Mover(struct { a: u64, b: u32, c: u16 }).check(.{ .a = 1, .b = 2, .c = 3 });
    try Mover(struct { a: u32, b: u32, c: u32, d: u8 }).check(.{ .a = 1, .b = 2, .c = 3, .d = 4 });
    try Mover(struct { a: Reply, b: u32, c: Reply }).check(.{
        .a = .{ .task = 1, .facial = 2, .group = true },
        .b = 3,
        .c = .{ .task = 4, .facial = 5, .group = false },
    });
    try Mover(struct { v: ?u64, n: u8 }).check(.{ .v = 7, .n = 9 });
    try Mover(struct { v: anyerror!u32, w: ?u32, n: u8 }).check(.{ .v = 7, .w = 8, .n = 9 });
    try Mover(struct { v: union(enum) { a: u64, b: u8, c: [3]u32 }, n: u16 }).check(.{ .v = .{ .c = .{ 1, 2, 3 } }, .n = 9 });
    try Mover(?u64).check(7);
    try Mover([3]Reply).check(@splat(.{ .task = 1, .facial = 2, .group = true }));
}

/// The case in which a program first depended on it.
noinline fn edit(words: *align(4) [16]u8, task: i16) void {
    const Body = struct { id: u32, gait: u8, reply: Reply };
    const body: *Body = @ptrCast(words);
    var reply = body.reply;
    if (reply.task == 200) reply.task = task;
    setReply(&body.reply, reply);
}
inline fn setReply(dst: *Reply, reply: Reply) void {
    dst.* = reply;
}

test "editing a value in zeroed memory leaves the padding zero" {
    if (builtin.zig_backend != .stage2_x86_64) return error.SkipZigTest;

    const Body = struct { id: u32, gait: u8, reply: Reply };
    comptime std.debug.assert(@sizeOf(Body) <= 16);
    var words: [16]u8 align(4) = @splat(0);
    const body: *Body = @ptrCast(&words);
    body.id = 9;
    body.gait = 6;
    body.reply.task = 200;
    body.reply.facial = -1;
    body.reply.group = true;
    dirtyStack();
    edit(&words, 508);
    try expectEqual(508, body.reply.task);
    try expectEqual(-1, body.reply.facial);
    try expect(body.reply.group);
    const pad = @offsetOf(Body, "reply") + @offsetOf(Reply, "group") + 1;
    try expectEqual(0, words[pad]);
}
