var variable: u32 = 1;

comptime {
    @export(&variable, .{ .name = "variable", .visibility = .protected });
}

export fn increment() void {
    variable += 1;
}

export fn address() *u32 {
    return &variable;
}
