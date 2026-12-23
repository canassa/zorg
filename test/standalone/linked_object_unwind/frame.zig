noinline fn callee(values: *[4]u32) void {
    for (values) |*value| value.* *%= 3;
}
export fn object(x: u32) u32 {
    var values: [4]u32 = @splat(x);
    callee(&values);
    return values[x % 4] +% 1;
}
