const File = @This();

a: u32,
b: [4]u32,

const Pair = struct { file: File, value: u32 };

pub noinline fn sizeOfPair() usize {
    var pair: Pair = undefined;
    _ = &pair;
    return @sizeOf(@TypeOf(pair));
}
