var bias: i32 = 0;
threadlocal var calls: i32 = 0;
threadlocal var bias_pointer: *const i32 = &bias;

export fn add(a: i32, b: i32) i32 {
    calls += 1;
    return a + b + bias_pointer.*;
}

export fn addCalls() i32 {
    return calls;
}
