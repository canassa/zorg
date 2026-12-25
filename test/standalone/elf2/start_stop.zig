const std = @import("std");

export var normal_a: u32 linksection("normal") = 1;
export var normal_b: u32 linksection("normal") = 2;
export threadlocal var local_a: u32 linksection("local") = 3;
export threadlocal var local_b: u32 linksection("local") = 4;

/// The constant comes last, so that the compiler looks at it first. Its address needs a runtime relocation in a PIE.
const Pointer = *const fn () callconv(.c) u32;
export var pointer_b: Pointer linksection("pointers") = &seven;
export const pointer_a: Pointer linksection("pointers") = &seven;
fn seven() callconv(.c) u32 {
    return 7;
}

extern const __start_pointers: Pointer;
extern const __stop_pointers: Pointer;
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
    const start: [*]const Pointer = @ptrCast(&__start_pointers);
    const pointers = start[0 .. @as([*]const Pointer, @ptrCast(&__stop_pointers)) - start];
    if (pointers.len != 2) std.debug.panic("{d} pointers", .{pointers.len});
    for (pointers) |pointer| if (pointer() != 7) @panic("wrong pointer");
    if (local_a + local_b != 17) @panic("wrong thread-local variables");
}
