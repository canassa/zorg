export var variable: u32 = 1;

export fn increment() void {
    variable += 1;
}

export fn address() *u32 {
    return &variable;
}
