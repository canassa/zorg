const access = @import("access.zig");

export var library_words: [16]u64 = @splat(5);

export fn libraryCheck(index: usize) c_int {
    access.check(index) catch return 1;
    return 0;
}
