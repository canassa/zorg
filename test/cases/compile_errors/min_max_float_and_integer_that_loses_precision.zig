export fn entry1(x: f32) f32 {
    return @min(x, 16777217);
}
export fn entry2(x: f16) f16 {
    return @max(x, 30001);
}
export fn entry3(x: @Vector(2, f32)) @Vector(2, f32) {
    return @min(x, @Vector(2, u32){ 1, 16777217 });
}
comptime {
    _ = @max(@as(f32, 1), 16777217);
}
export fn exact(x: f32) f32 {
    // Only the smallest operand has to be a value of the type.
    return @min(x, 16777216, 16777217);
}

// error
//
// :2:12: error: type 'f32' cannot represent integer value '16777217'
// :5:12: error: type 'f16' cannot represent integer value '30001'
// :8:12: error: type 'f32' cannot represent integer value '16777217'
// :11:9: error: type 'f32' cannot represent integer value '16777217'
