threadlocal var calls: i32 = 0;

export fn add(a: i32, b: i32) i32 {
    calls += 1;
    return a + b;
}

export fn addCalls() i32 {
    return calls;
}
