//! In a shared library, the address of a thread local variable comes from a call of `__tls_get_addr`.
//! The loops keep other values in registers, and do not touch them close to that call.

const Vec = @Vector(4, f32);

threadlocal var step: f64 = 0.5;
threadlocal var counter: u64 = 3;
extern threadlocal var program_step: f64;

export fn setStep(x: f64) void {
    step = x;
}

/// `rare` changes only in the last round.
export fn floats(n: usize) f64 {
    var sum: f64 = 1;
    var rare: f64 = 100;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (i + 1 == n) rare += 1;
        sum = sum * 1.5 + step;
    }
    return sum + rare;
}

export fn small(n: usize) f32 {
    var a: f32 = 1;
    var b: f32 = 10;
    var c: f32 = 100;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (i + 1 == n) {
            b += 1;
            c += 2;
        }
        a += @floatCast(step);
    }
    return a + b + c;
}

export fn vectors(n: usize) f32 {
    var a: Vec = .{ 1, 2, 3, 4 };
    var b: Vec = .{ 10, 20, 30, 40 };
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (i + 1 == n) b *= @splat(2);
        a += @splat(@floatCast(step));
    }
    return @reduce(.Add, a) + @reduce(.Add, b);
}

export fn integers(n: usize) u64 {
    var a: u64 = 1;
    var b: u64 = 2;
    var c: u64 = 3;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (i + 1 == n) {
            b *= 10;
            c *= 100;
        }
        a += counter;
    }
    return a + b + c;
}

/// The variable is in another module.
export fn external(n: usize) f64 {
    var sum: f64 = 1;
    var rare: f64 = 100;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        if (i + 1 == n) rare += 1;
        sum += program_step;
    }
    return sum + rare;
}

/// Only a cold path uses the variable.
export fn cold(n: usize) f64 {
    var sum: f64 = 1;
    var rare: f64 = 100;
    var i: usize = 0;
    while (i < n) : (i += 1) {
        sum += 1;
        if (i == 2) {
            @branchHint(.unlikely);
            rare += step;
        }
    }
    return sum + rare;
}
