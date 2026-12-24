export threadlocal var object_padding: [2]u64 = .{ 1, 2 };
export threadlocal var object_variable: i32 = 31;
export threadlocal var object_weak: i32 = 33;

export fn objectGet() i32 {
    return object_variable;
}
export fn objectGetWeak() i32 {
    return object_weak;
}
