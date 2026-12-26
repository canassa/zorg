const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;

const supports_128_bit_atomics = switch (builtin.cpu.arch) {
    // TODO: Ideally this could be sync'd with the logic in Sema.
    .aarch64 => true,
    .aarch64_be => false, // Fails due to LLVM issues.
    .x86_64 => builtin.cpu.has(.x86, .cx16),
    else => false,
};

test "cmpxchg" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    try testCmpxchg();
    try comptime testCmpxchg();
}

fn testCmpxchg() !void {
    var x: i32 = 1234;
    if (@cmpxchgWeak(i32, &x, 99, 5678, .seq_cst, .seq_cst)) |x1| {
        try expect(x1 == 1234);
    } else {
        @panic("cmpxchg should have failed");
    }

    while (@cmpxchgWeak(i32, &x, 1234, 5678, .seq_cst, .seq_cst)) |x1| {
        try expect(x1 == 1234);
    }
    try expect(x == 5678);

    try expect(@cmpxchgStrong(i32, &x, 5678, 42, .seq_cst, .seq_cst) == null);
    try expect(x == 42);
}

test "atomicrmw and atomicload" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    var data: u8 = 200;
    try testAtomicRmw(&data);
    try expect(data == 42);
    try testAtomicLoad(&data);
}

fn testAtomicRmw(ptr: *u8) !void {
    const prev_value = @atomicRmw(u8, ptr, .Xchg, 42, .seq_cst);
    try expect(prev_value == 200);
    comptime {
        var x: i32 = 1234;
        const y: i32 = 12345;
        try expect(@atomicLoad(i32, &x, .seq_cst) == 1234);
        try expect(@atomicLoad(i32, &y, .seq_cst) == 12345);
    }
}

fn testAtomicLoad(ptr: *u8) !void {
    const x = @atomicLoad(u8, ptr, .seq_cst);
    try expect(x == 42);
}

test "cmpxchg with ptr" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    var data1: i32 = 1234;
    var data2: i32 = 5678;
    var data3: i32 = 9101;
    var x: *i32 = &data1;
    if (@cmpxchgWeak(*i32, &x, &data2, &data3, .seq_cst, .seq_cst)) |x1| {
        try expect(x1 == &data1);
    } else {
        @panic("cmpxchg should have failed");
    }

    while (@cmpxchgWeak(*i32, &x, &data1, &data3, .seq_cst, .seq_cst)) |x1| {
        try expect(x1 == &data1);
    }
    try expect(x == &data3);

    try expect(@cmpxchgStrong(*i32, &x, &data3, &data2, .seq_cst, .seq_cst) == null);
    try expect(x == &data2);
}

test "cmpxchg with ignored result" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    var x: i32 = 1234;

    _ = @cmpxchgStrong(i32, &x, 1234, 5678, .monotonic, .monotonic);

    try expect(5678 == x);
}

test "128-bit cmpxchg" {
    // TODO: this must appear first
    if (!supports_128_bit_atomics) return error.SkipZigTest;

    if (builtin.zig_backend == .stage2_wasm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO

    try test_u128_cmpxchg();
    try comptime test_u128_cmpxchg();
}

fn test_u128_cmpxchg() !void {
    var x: u128 align(16) = 1234;
    if (@cmpxchgWeak(u128, &x, 99, 5678, .seq_cst, .seq_cst)) |x1| {
        try expect(x1 == 1234);
    } else {
        @panic("cmpxchg should have failed");
    }

    while (@cmpxchgWeak(u128, &x, 1234, 5678, .seq_cst, .seq_cst)) |x1| {
        try expect(x1 == 1234);
    }
    try expect(x == 5678);

    try expect(@cmpxchgStrong(u128, &x, 5678, 42, .seq_cst, .seq_cst) == null);
    try expect(x == 42);

    var a: u128 align(16) = 40;
    var b: u128 align(16) = 2;
    _ = &a;
    _ = &b;
    try expect(@cmpxchgStrong(u128, &x, a | b, a & b, .seq_cst, .seq_cst) == null);
    try expect(x == 0);
}

test "128-bit atomic load" {
    if (!supports_128_bit_atomics) return error.SkipZigTest;

    if (builtin.zig_backend == .stage2_wasm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest; // TODO: no atomic loads of 16 bytes, as in Zig 0.17.1
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO

    const S = struct {
        noinline fn touch(x: *u64) void {
            x.* += 1;
        }
        noinline fn load(ptr: *const u128) u128 {
            return @atomicLoad(u128, ptr, .seq_cst);
        }
        // The call and the many values put the pointer on the stack.
        noinline fn loadAfterCall(ptrs: *const [2]*const u128, words: *[8]u64) u128 {
            const ptr = ptrs[0];
            const a = words[0];
            const b = words[1];
            const c = words[2];
            const d = words[3];
            const e = words[4];
            const f = words[5];
            const g = words[6];
            touch(&words[7]);
            const x = @atomicLoad(u128, ptr, .seq_cst);
            touch(&words[7]);
            return x + a + 2 * b + 3 * c + 4 * d + 5 * e + 6 * f + 7 * g + words[7];
        }
        noinline fn ignore(ptr: *const u128) void {
            _ = @atomicLoad(u128, ptr, .seq_cst);
        }
    };
    var x: u128 align(16) = 0x11112222333344445555666677778000;
    _ = &x;
    var words: [8]u64 = .{ 1, 2, 3, 4, 5, 6, 7, 8 };
    try expect(S.load(&x) == x);
    try expect(S.loadAfterCall(&.{ &x, &x }, &words) == x + 140 + 10);
    S.ignore(&x);
}

var a_global_variable = @as(u32, 1234);

test "cmpxchg on a global variable" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    _ = @cmpxchgStrong(u32, &a_global_variable, 1234, 42, .acquire, .monotonic);
    try expect(a_global_variable == 42);
}

test "atomic load and rmw with enum" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest; // TODO

    const Value = enum(u8) { a, b, c };
    var x = Value.a;

    try expect(@atomicLoad(Value, &x, .seq_cst) != .b);

    _ = @atomicRmw(Value, &x, .Xchg, .c, .seq_cst);
    try expect(@atomicLoad(Value, &x, .seq_cst) == .c);
    try expect(@atomicLoad(Value, &x, .seq_cst) != .a);
    try expect(@atomicLoad(Value, &x, .seq_cst) != .b);
}

test "atomic store" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    try comptime testAtomicStore();
    try testAtomicStore();
}

fn testAtomicStore() !void {
    var x: u32 = 0;
    @atomicStore(u32, &x, 1, .seq_cst);
    try expect(@atomicLoad(u32, &x, .seq_cst) == 1);
    @atomicStore(u32, &x, 12345678, .seq_cst);
    try expect(@atomicLoad(u32, &x, .seq_cst) == 12345678);
}

test "atomicrmw with floats" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest; // TODO

    try testAtomicRmwFloat();
    try comptime testAtomicRmwFloat();
}

fn testAtomicRmwFloat() !void {
    var x: f32 = 0;
    try expect(x == 0);
    _ = @atomicRmw(f32, &x, .Xchg, 1, .seq_cst);
    try expect(x == 1);
    _ = @atomicRmw(f32, &x, .Add, 5, .seq_cst);
    try expect(x == 6);
    _ = @atomicRmw(f32, &x, .Sub, 2, .seq_cst);
    try expect(x == 4);
    _ = @atomicRmw(f32, &x, .Max, 13, .seq_cst);
    try expect(x == 13);
    _ = @atomicRmw(f32, &x, .Min, 42, .seq_cst);
    try expect(x == 13);
}

test "atomicrmw min and max of floats ignore NaN" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest; // TODO

    try testAtomicRmwNan(f32);
    try comptime testAtomicRmwNan(f32);
    // Not every 32-bit target has atomics of 64 bits.
    if (@bitSizeOf(usize) < 64) return;
    try testAtomicRmwNan(f64);
    try comptime testAtomicRmwNan(f64);
}

fn testAtomicRmwNan(comptime Float: type) !void {
    var nan = std.math.nan(Float);
    _ = &nan;
    inline for (.{ .Max, .Min }) |op| {
        var x: Float = 2;
        try expect(@atomicRmw(Float, &x, op, nan, .seq_cst) == 2);
        try expect(x == 2);
        x = nan;
        try expect(@atomicRmw(Float, &x, op, 2, .seq_cst) != 2);
        try expect(x == 2);
        x = nan;
        _ = @atomicRmw(Float, &x, op, nan, .seq_cst);
        try expect(x != x);
    }
}

test "atomicrmw with ints" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    try testAtomicRmwInts();
    try comptime testAtomicRmwInts();
}

fn testAtomicRmwInts() !void {
    // TODO: Use the max atomic bit size for the target, maybe builtin?
    try testAtomicRmwInt(.unsigned, 8);

    if (builtin.cpu.arch == .x86_64) {
        try testAtomicRmwInt(.unsigned, 16);
        try testAtomicRmwInt(.unsigned, 32);
        try testAtomicRmwInt(.unsigned, 64);
    }
}

fn testAtomicRmwInt(comptime signedness: std.builtin.Signedness, comptime N: usize) !void {
    const int = @Int(signedness, N);

    var x: int = 1;
    var res = @atomicRmw(int, &x, .Xchg, 3, .seq_cst);
    try expect(x == 3 and res == 1);

    res = @atomicRmw(int, &x, .Add, 3, .seq_cst);
    var y: int = 3;
    try expect(res == y);
    y = y + 3;
    try expect(x == y);

    res = @atomicRmw(int, &x, .Sub, 1, .seq_cst);
    try expect(res == y);
    y = y - 1;
    try expect(x == y);

    res = @atomicRmw(int, &x, .And, 4, .seq_cst);
    try expect(res == y);
    y = y & 4;
    try expect(x == y);

    res = @atomicRmw(int, &x, .Nand, 4, .seq_cst);
    try expect(res == y);
    y = ~(y & 4);
    try expect(x == y);

    res = @atomicRmw(int, &x, .Or, 6, .seq_cst);
    try expect(res == y);
    y = y | 6;
    try expect(x == y);

    res = @atomicRmw(int, &x, .Xor, 2, .seq_cst);
    try expect(res == y);
    y = y ^ 2;
    try expect(x == y);

    res = @atomicRmw(int, &x, .Max, 1, .seq_cst);
    try expect(res == y);
    y = @max(y, 1);
    try expect(x == y);

    res = @atomicRmw(int, &x, .Min, 1, .seq_cst);
    try expect(res == y);
    y = @min(y, 1);
    try expect(x == y);
}

test "atomicrmw with 128-bit ints" {
    // TODO: this must appear first
    if (!supports_128_bit_atomics) return error.SkipZigTest;

    try testAtomicRmwInt128(.signed);
    try testAtomicRmwInt128(.unsigned);
    try comptime testAtomicRmwInt128(.signed);
    try comptime testAtomicRmwInt128(.unsigned);
}

fn testAtomicRmwInt128(comptime signedness: std.builtin.Signedness) !void {
    const uint = @Int(.unsigned, 128);
    const int = @Int(signedness, 128);

    const initial: int = @as(int, @bitCast(@as(uint, 0xaaaaaaaa_bbbbbbbb_cccccccc_dddddddd)));
    const replacement: int = 0x00000000_00000005_00000000_00000003;

    var x: int align(16) = initial;
    var res = @atomicRmw(int, &x, .Xchg, replacement, .seq_cst);
    try expect(x == replacement and res == initial);

    var operator: int = 0x00000001_00000000_20000000_00000000;
    res = @atomicRmw(int, &x, .Add, operator, .seq_cst);
    var y: int = replacement;
    try expect(res == y);
    y = y + operator;
    try expect(x == y);

    operator = 0x00000000_10000000_00000000_20000000;
    res = @atomicRmw(int, &x, .Sub, operator, .seq_cst);
    try expect(res == y);
    y = y - operator;
    try expect(x == y);

    operator = 0x12345678_87654321_12345678_87654321;
    res = @atomicRmw(int, &x, .And, operator, .seq_cst);
    try expect(res == y);
    y = y & operator;
    try expect(x == y);

    operator = 0x00000000_10000000_00000000_20000000;
    res = @atomicRmw(int, &x, .Nand, operator, .seq_cst);
    try expect(res == y);
    y = ~(y & operator);
    try expect(x == y);

    operator = 0x12340000_56780000_67890000_98760000;
    res = @atomicRmw(int, &x, .Or, operator, .seq_cst);
    try expect(res == y);
    y = y | operator;
    try expect(x == y);

    operator = 0x0a0b0c0d_0e0f0102_03040506_0708090a;
    res = @atomicRmw(int, &x, .Xor, operator, .seq_cst);
    try expect(res == y);
    y = y ^ operator;
    try expect(x == y);

    operator = 0x00000000_10000000_00000000_20000000;
    res = @atomicRmw(int, &x, .Max, operator, .seq_cst);
    try expect(res == y);
    y = @max(y, operator);
    try expect(x == y);

    res = @atomicRmw(int, &x, .Min, operator, .seq_cst);
    try expect(res == y);
    y = @min(y, operator);
    try expect(x == y);
}

test "atomics with different types" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    try testAtomicsWithType(bool, true, false);

    try testAtomicsWithType(u1, 0, 1);
    try testAtomicsWithType(i4, 2, 1);
    try testAtomicsWithType(u5, 2, 1);
    try testAtomicsWithType(i15, 2, 1);
    try testAtomicsWithType(u24, 2, 1);

    try testAtomicsWithType(u0, 0, 0);

    try testAtomicsWithType(enum(u32) { x = 1234, y = 5678 }, .x, .y);
    try testAtomicsWithType(enum(u19) { x = 1234, y = 5678 }, .x, .y);

    try testAtomicsWithPackedStruct(
        packed struct { x: u7, y: u24, z: bool },
        .{ .x = 1, .y = 2, .z = true },
        .{ .x = 3, .y = 4, .z = false },
    );
    try testAtomicsWithPackedStruct(
        packed struct { x: u19, y: bool },
        .{ .x = 1, .y = true },
        .{ .x = 3, .y = false },
    );
}

fn testAtomicsWithType(comptime T: type, a: T, b: T) !void {
    var x: T = b;
    @atomicStore(T, &x, a, .seq_cst);
    try expect(x == a);
    try expect(@atomicLoad(T, &x, .seq_cst) == a);
    try expect(@atomicRmw(T, &x, .Xchg, b, .seq_cst) == a);
    try expect(@cmpxchgStrong(T, &x, b, a, .seq_cst, .seq_cst) == null);
    if (@sizeOf(T) != 0)
        try expect(@cmpxchgStrong(T, &x, b, a, .seq_cst, .seq_cst).? == a);
}

fn testAtomicsWithPackedStruct(comptime T: type, a: T, b: T) !void {
    const BackingInt = @typeInfo(T).@"struct".backing_integer.?;
    var x: T = b;
    @atomicStore(T, &x, a, .seq_cst);
    try expect(@as(BackingInt, @bitCast(x)) == @as(BackingInt, @bitCast(a)));
    try expect(@as(BackingInt, @bitCast(@atomicLoad(T, &x, .seq_cst))) == @as(BackingInt, @bitCast(a)));
    try expect(@as(BackingInt, @bitCast(@atomicRmw(T, &x, .Xchg, b, .seq_cst))) == @as(BackingInt, @bitCast(a)));
    try expect(@cmpxchgStrong(T, &x, b, a, .seq_cst, .seq_cst) == null);
    if (@sizeOf(T) != 0)
        try expect(@as(BackingInt, @bitCast(@cmpxchgStrong(T, &x, b, a, .seq_cst, .seq_cst).?)) == @as(BackingInt, @bitCast(a)));
}

test "return @atomicStore, using it as a void value" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        const A = struct {
            value: usize,

            pub fn store(self: *A, value: usize) void {
                return @atomicStore(usize, &self.value, value, .unordered);
            }

            pub fn store2(self: *A, value: usize) void {
                return switch (value) {
                    else => @atomicStore(usize, &self.value, value, .unordered),
                };
            }
        };

        fn doTheTest() !void {
            var x: A = .{ .value = 5 };
            x.store(10);
            try expect(x.value == 10);
            x.store(100);
            try expect(x.value == 100);
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "atomic load and store of floats" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    try testAtomicLoadStoreFloat(f16);
    try testAtomicLoadStoreFloat(f32);
    // Not every 32-bit target has atomics of 64 bits.
    if (@bitSizeOf(usize) < 64) return;
    try testAtomicLoadStoreFloat(f64);
}

fn testAtomicLoadStoreFloat(comptime T: type) !void {
    var x: T = 1.5;
    try expect(@atomicLoad(T, &x, .unordered) == 1.5);
    @atomicStore(T, &x, -2.25, .monotonic);
    try expect(@atomicLoad(T, &x, .monotonic) == -2.25);
    @atomicStore(T, &x, 3.5, .release);
    try expect(@atomicLoad(T, &x, .acquire) == 3.5);
    @atomicStore(T, &x, 0.125, .seq_cst);
    try expect(@atomicLoad(T, &x, .seq_cst) == 0.125);
    try expect(x == 0.125);
}

test "128-bit atomic store and rmw of a value in registers" {
    if (!supports_128_bit_atomics) return error.SkipZigTest;

    if (builtin.zig_backend == .stage2_wasm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest; // TODO: no atomics of 16 bytes, as in Zig 0.17.1
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO

    const S = struct {
        noinline fn store(ptr: *u128, x: u128, y: u128) void {
            @atomicStore(u128, ptr, x +% y, .seq_cst);
        }
        noinline fn rmw(comptime op: std.lang.AtomicRmwOp, ptr: *u128, x: u128, y: u128) u128 {
            return @atomicRmw(u128, ptr, op, x +% y, .seq_cst);
        }
        // The store needs four fixed registers. The words must survive that.
        noinline fn storeAmongWords(ptr: *u128, y: u128, x: u64, words: *const [8]u64) u64 {
            const a = words[0] +% x;
            const b = words[1] +% x;
            const c = words[2] +% x;
            const d = words[3] +% x;
            const e = words[4] +% x;
            const f = words[5] +% x;
            const g = words[6] +% x;
            const i = words[7] +% x;
            @atomicStore(u128, ptr, y, .seq_cst);
            return a ^ (b << 4) ^ (c << 8) ^ (d << 12) ^ (e << 16) ^ (f << 20) ^ (g << 24) ^ (i << 28);
        }
    };
    const high = 7 << 64;
    var value: u128 align(16) = 1;
    S.store(&value, high | 5, 1);
    try expect(value == high | 6);
    try expect(S.rmw(.Xchg, &value, high | 1, 2) == high | 6);
    try expect(S.rmw(.Add, &value, high | 1, 2) == high | 3);
    try expect(S.rmw(.Sub, &value, high, 6) == 2 * high | 6);
    try expect(S.rmw(.Max, &value, high, 9) == high);
    try expect(S.rmw(.Min, &value, high, 8) == high | 9);
    try expect(value == high | 8);
    var signed: i128 align(16) = -5;
    _ = @atomicRmw(i128, &signed, .Min, -6, .seq_cst);
    try expect(signed == -6);
    _ = @atomicRmw(i128, &signed, .Max, -3, .seq_cst);
    try expect(signed == -3);
    try expect(S.storeAmongWords(&value, high, 1, &.{ 0, 1, 2, 3, 4, 5, 6, 7 }) == 0x87654321);
    try expect(value == high);
}

test "atomic rmw loops do not overwrite other values when they run again" {
    if (builtin.single_threaded) return error.SkipZigTest;
    // Not every 32-bit target has atomics of 64 bits.
    if (@bitSizeOf(usize) < 64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO

    const S = struct {
        var shared: u64 = 0;
        var small: i32 = 0;
        var wrong: u32 = 0;

        /// Many values are in use around the loops, more than there are registers.
        noinline fn work(p: *const [12]u64, out: *[12]u64) void {
            const a = p[0] *% 3;
            const b = p[1] *% 3;
            const c = p[2] *% 3;
            const d = p[3] *% 3;
            const e = p[4] *% 3;
            const f = p[5] *% 3;
            const g = p[6] *% 3;
            const i = p[7] *% 3;
            const j = p[8] *% 3;
            const k = p[9] *% 3;
            const l = p[10] *% 3;
            const m = p[11] *% 3;
            _ = @atomicRmw(u64, &shared, .Max, 0x1234567, .monotonic);
            _ = @atomicRmw(u64, &shared, .Xor, 0x123456789abcdef, .monotonic);
            _ = @atomicRmw(u64, &shared, .Nand, 0x123456789abcdef, .monotonic);
            _ = @atomicRmw(i32, &small, .Min, -7, .monotonic);
            _ = @atomicRmw(i32, &small, .Add, 1, .monotonic);
            out.* = .{ a, b, c, d, e, f, g, i, j, k, l, m };
        }
        fn run(thread: u64) void {
            var in: [12]u64 = undefined;
            var out: [12]u64 = undefined;
            for (0..20_000) |round| {
                for (&in, 0..) |*x, i| x.* = i + round + thread * 1000;
                work(&in, &out);
                for (in, out) |x, y| if (x *% 3 != y) {
                    _ = @atomicRmw(u32, &wrong, .Add, 1, .monotonic);
                };
            }
        }
    };
    var threads: [4]std.Thread = undefined;
    for (&threads, 0..) |*thread, i| thread.* = try std.Thread.spawn(.{}, S.run, .{i});
    for (&threads) |*thread| thread.join();
    try expect(S.wrong == 0);
}
