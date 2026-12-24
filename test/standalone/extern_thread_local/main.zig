//! An `extern threadlocal var` can be in another object of the program or in a shared library.

const std = @import("std");
const has_library = @import("options").has_library;

threadlocal var before: u64 = 0x1111;
threadlocal var own: i32 = 11;
threadlocal var after: u64 = 0x2222;
export threadlocal var exported: i32 = 12;

extern threadlocal var object_variable: i32;
extern fn objectGet() i32;
extern fn objectGetWeak() i32;

const library = struct {
    extern threadlocal var library_variable: i32;
    extern threadlocal var library_array: [4]u64;
    extern fn libraryGet() i32;
    extern fn libraryGetWeak() i32;
    extern fn libraryGetElement(index: usize) u64;
    extern fn libraryAddInner(value: i32, index: usize) u64;
};

/// Weak references. The address is only known at run time.
inline fn weak(comptime name: []const u8) *i32 {
    return @extern(?*i32, .{ .name = name, .linkage = .weak, .is_thread_local = true }).?;
}

/// Another declaration of a variable of this file.
const again = struct {
    extern threadlocal var exported: i32;
};

pub fn main() !void {
    check(1);
    const thread = try std.Thread.spawn(.{}, check, .{2});
    thread.join();
    // The other thread has its own variables.
    expect(own == 12);
    expect(object_variable == 32 and weak("object_weak").* == 34);
    if (has_library) expect(library.library_variable == 22 and weak("library_weak").* == 24);
}

noinline fn check(step: i32) void {
    expect(own == 11);
    own += step;
    expect(own == 11 + step);

    expect(again.exported == 12);
    again.exported += step;
    expect(exported == 12 + step);
    expect(&again.exported == &exported);

    expect(object_variable == 31 and weak("object_weak").* == 33);
    object_variable += step;
    weak("object_weak").* += step;
    expect(objectGet() == 31 + step and objectGetWeak() == 33 + step);

    if (has_library) checkLibrary(step);

    expect(own == 11 + step);
    expect(before == 0x1111 and after == 0x2222);
}

noinline fn checkLibrary(step: i32) void {
    const index: usize = @intCast(step);
    expect(library.library_variable == 21 and weak("library_weak").* == 23);
    library.library_variable += step;
    weak("library_weak").* += step;
    expect(library.libraryGet() == 21 + step and library.libraryGetWeak() == 23 + step);

    const pointer = &library.library_array;
    expect(pointer[index] == 100 + index and library.library_array[3] == 103);
    pointer[index] = 5;
    library.library_array[3] = 6;
    expect(library.libraryGetElement(index) == 5 and library.libraryGetElement(3) == 6);

    expect(library.libraryAddInner(step, 0) == 41 + index + 201 + 203);
}

fn expect(ok: bool) void {
    if (!ok) @panic("wrong thread local variable");
}
