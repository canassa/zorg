const File = @This();

a: u32,
b: [4]u32 = @splat(0),

const Pair = struct { file: File, value: u32 };

noinline fn init() Pair {
    return .{ .file = .{ .a = 1 }, .value = 2 };
}

test "b" {
    const stdout = &@import("root").stdout_writer.interface;
    var pair: Pair = init();
    var array: [16]u8 = @splat(3);
    _ = .{ &pair, &array };
    try stdout.print("{d} {d} {any}\n", .{ @sizeOf(File), pair.value, array });
}
