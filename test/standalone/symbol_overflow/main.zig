const std = @import("std");

/// `value` is this far behind the variable, which the build puts just below 2 GiB.
const offset = @import("options").offset;
const Far = extern struct { gap: [offset]u8, value: u64 };

var words: [4]u64 = undefined;

noinline fn load(index: usize) u64 {
    const far: *const Far = @ptrCast(&words[index]);
    return far.value;
}

noinline fn add(index: usize, value: u64) void {
    const far: *Far = @ptrCast(&words[index]);
    far.value += value;
}

pub fn main() !void {
    // There is no memory at this address, so this only gets as far as the linker.
    var index: usize = 9;
    _ = &index;
    if (index < 4) {
        add(index, 1);
        words[1] = load(index);
        std.mem.doNotOptimizeAway(&words);
    }
}
