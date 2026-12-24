//! The shared library. The variables named `inner` are in an object that is a part of it.

export threadlocal var library_padding: [3]u64 = .{ 1, 2, 3 };
export threadlocal var library_variable: i32 = 21;
export threadlocal var library_array: [4]u64 = .{ 100, 101, 102, 103 };
export threadlocal var library_weak: i32 = 23;

extern threadlocal var inner_variable: i32;
extern threadlocal var inner_array: [4]u64;

export fn libraryGet() i32 {
    return library_variable;
}
export fn libraryGetWeak() i32 {
    return library_weak;
}
export fn libraryGetElement(index: usize) u64 {
    return library_array[index];
}
export fn libraryAddInner(value: i32, index: usize) u64 {
    inner_variable += value;
    inner_array[index] += 1;
    return @as(u32, @intCast(inner_variable)) + inner_array[index] + inner_array[3];
}
