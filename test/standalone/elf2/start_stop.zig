const std = @import("std");

export var normal_a: u32 linksection("normal") = 1;
export var normal_b: u32 linksection("normal") = 2;
export threadlocal var local_a: u32 linksection("local") = 3;
export threadlocal var local_b: u32 linksection("local") = 4;

extern const __start_normal: u32;
extern const __stop_normal: u32;
extern const __start_local: u32;
extern const __stop_local: u32;
/// Addresses in the initial value of a variable need a runtime relocation in a PIE.
var limits = [_][2]*const u32{
    .{ &__start_normal, &__stop_normal },
    .{ &__start_local, &__stop_local },
};

pub fn main() void {
    // The section `local` has the initial values, which this does not change.
    local_a += 10;
    for (&limits, [_]u32{ 3, 7 }) |limit, expected| {
        const start: [*]const u32 = @ptrCast(limit[0]);
        const stop: [*]const u32 = @ptrCast(limit[1]);
        var sum: u32 = 0;
        for (start[0 .. stop - start]) |value| sum += value;
        if (stop - start != 2 or sum != expected) std.debug.panic("{any}", .{start[0 .. stop - start]});
    }
    if (local_a + local_b != 17) @panic("wrong thread-local variables");
}
