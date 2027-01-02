const builtin = @import("builtin");
const std = @import("std");
const expect = std.testing.expect;

fn add(args: anytype) i32 {
    var sum = @as(i32, 0);
    {
        comptime var i: usize = 0;
        inline while (i < args.len) : (i += 1) {
            sum += args[i];
        }
    }
    return sum;
}

test "add arbitrary args" {
    try expect(add(.{ @as(i32, 1), @as(i32, 2), @as(i32, 3), @as(i32, 4) }) == 10);
    try expect(add(.{@as(i32, 1234)}) == 1234);
    try expect(add(.{}) == 0);
}

fn readFirstVarArg(args: anytype) void {
    _ = args[0];
}

test "send void arg to var args" {
    readFirstVarArg(.{{}});
}

test "pass args directly" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    try expect(addSomeStuff(.{ @as(i32, 1), @as(i32, 2), @as(i32, 3), @as(i32, 4) }) == 10);
    try expect(addSomeStuff(.{@as(i32, 1234)}) == 1234);
    try expect(addSomeStuff(.{}) == 0);
}

fn addSomeStuff(args: anytype) i32 {
    return add(args);
}

test "runtime parameter before var args" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    try expect((try extraFn(10, .{})) == 0);
    try expect((try extraFn(10, .{false})) == 1);
    try expect((try extraFn(10, .{ false, true })) == 2);

    comptime {
        try expect((try extraFn(10, .{})) == 0);
        try expect((try extraFn(10, .{false})) == 1);
        try expect((try extraFn(10, .{ false, true })) == 2);
    }
}

fn extraFn(extra: u32, args: anytype) !usize {
    _ = extra;
    if (args.len >= 1) {
        try expect(args[0] == false);
    }
    if (args.len >= 2) {
        try expect(args[1] == true);
    }
    return args.len;
}

const foos = [_]fn (anytype) bool{
    foo1,
    foo2,
};

fn foo1(args: anytype) bool {
    _ = args;
    return true;
}
fn foo2(args: anytype) bool {
    _ = args;
    return false;
}

test "array of var args functions" {
    try expect(foos[0](.{}));
    try expect(!foos[1](.{}));
}

test "pass zero length array to var args param" {
    doNothingWithFirstArg(.{""});
}

fn doNothingWithFirstArg(args: anytype) void {
    _ = args[0];
}

test "simple variadic function" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_llvm and !builtin.os.tag.isDarwin() and builtin.cpu.arch.isAARCH64()) {
        // https://github.com/ziglang/zig/issues/14096
        return error.SkipZigTest;
    }
    if (builtin.cpu.arch == .x86_64 and builtin.os.tag == .windows and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // TODO
    if (builtin.cpu.arch == .s390x and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/21350
    if (builtin.cpu.arch.isSPARC() and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/23718
    if (builtin.cpu.arch.isRISCV() and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/25064

    const S = struct {
        fn simple(...) callconv(.c) c_int {
            var ap = @cVaStart();
            defer @cVaEnd(&ap);
            return @cVaArg(&ap, c_int);
        }

        fn compatible(_: c_int, ...) callconv(.c) c_int {
            var ap = @cVaStart();
            defer @cVaEnd(&ap);
            return @cVaArg(&ap, c_int);
        }

        fn add(count: c_int, ...) callconv(.c) c_int {
            var ap = @cVaStart();
            defer @cVaEnd(&ap);
            var i: usize = 0;
            var sum: c_int = 0;
            while (i < count) : (i += 1) {
                sum += @cVaArg(&ap, c_int);
            }
            return sum;
        }
    };

    if (builtin.zig_backend != .stage2_c) {
        // pre C23 doesn't support varargs without a preceding runtime arg.
        try std.testing.expectEqual(@as(c_int, 0), S.simple(@as(c_int, 0)));
        try std.testing.expectEqual(@as(c_int, 1024), S.simple(@as(c_int, 1024)));
    }
    try std.testing.expectEqual(@as(c_int, 0), S.compatible(undefined, @as(c_int, 0)));
    try std.testing.expectEqual(@as(c_int, 1024), S.compatible(undefined, @as(c_int, 1024)));
    try std.testing.expectEqual(@as(c_int, 0), S.add(0));
    try std.testing.expectEqual(@as(c_int, 1), S.add(1, @as(c_int, 1)));
    try std.testing.expectEqual(@as(c_int, 3), S.add(2, @as(c_int, 1), @as(c_int, 2)));

    {
        // Test type coercion of a var args argument.
        // Originally reported at https://github.com/ziglang/zig/issues/16197
        var runtime: bool = true;
        var a: i32 = 1;
        var b: i32 = 2;
        _ = .{ &runtime, &a, &b };
        try expect(1 == S.add(1, if (runtime) a else b));
    }
}

test "coerce reference to var arg" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_llvm and !builtin.os.tag.isDarwin() and builtin.cpu.arch.isAARCH64()) {
        // https://github.com/ziglang/zig/issues/14096
        return error.SkipZigTest;
    }
    if (builtin.cpu.arch == .x86_64 and builtin.os.tag == .windows and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // TODO
    if (builtin.cpu.arch == .s390x and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/21350

    const S = struct {
        fn addPtr(count: c_int, ...) callconv(.c) c_int {
            var ap = @cVaStart();
            defer @cVaEnd(&ap);
            var i: usize = 0;
            var sum: c_int = 0;
            while (i < count) : (i += 1) {
                sum += @cVaArg(&ap, *c_int).*;
            }
            return sum;
        }
    };

    // Originally reported at https://github.com/ziglang/zig/issues/17494
    var a: i32 = 12;
    var b: i32 = 34;
    try expect(46 == S.addPtr(2, &a, &b));
}

test "variadic functions" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_llvm and !builtin.os.tag.isDarwin() and builtin.cpu.arch.isAARCH64()) {
        // https://github.com/ziglang/zig/issues/14096
        return error.SkipZigTest;
    }
    if (builtin.cpu.arch == .x86_64 and builtin.os.tag == .windows and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // TODO
    if (builtin.cpu.arch == .s390x and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/21350
    if (builtin.cpu.arch.isSPARC() and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/23718
    if (builtin.cpu.arch.isRISCV() and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/25064

    const S = struct {
        fn printf(buffer: [*]u8, format: [*:0]const u8, ...) callconv(.c) void {
            var ap = @cVaStart();
            defer @cVaEnd(&ap);
            vprintf(buffer, format, &ap);
        }

        fn vprintf(buffer: [*]u8, format: [*:0]const u8, ap: *std.builtin.VaList) callconv(.c) void {
            var i: usize = 0;
            for (format[0..3]) |byte| switch (byte) {
                's' => {
                    const arg = @cVaArg(ap, [*:0]const u8);
                    buffer[i..][0..5].* = arg[0..5].*;
                    i += 5;
                },
                'd' => {
                    const arg = @cVaArg(ap, c_int);
                    switch (arg) {
                        1 => {
                            buffer[i] = '1';
                            i += 1;
                        },
                        5 => {
                            buffer[i] = '5';
                            i += 1;
                        },
                        else => unreachable,
                    }
                },
                else => unreachable,
            };
        }
    };

    var buffer: [7]u8 = undefined;
    S.printf(&buffer, "dsd", @as(c_int, 1), @as([*:0]const u8, "hello"), @as(c_int, 5));
    try expect(std.mem.eql(u8, &buffer, "1hello5"));
}

test "copy VaList" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_llvm and !builtin.os.tag.isDarwin() and builtin.cpu.arch.isAARCH64()) {
        // https://github.com/ziglang/zig/issues/14096
        return error.SkipZigTest;
    }
    if (builtin.cpu.arch == .x86_64 and builtin.os.tag == .windows and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // TODO
    if (builtin.cpu.arch == .s390x and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/21350
    if (builtin.cpu.arch.isSPARC() and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/23718
    if (builtin.cpu.arch.isRISCV() and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/25064

    const S = struct {
        fn add(count: c_int, ...) callconv(.c) c_int {
            var ap = @cVaStart();
            defer @cVaEnd(&ap);
            var copy = @cVaCopy(&ap);
            defer @cVaEnd(&copy);
            var i: usize = 0;
            var sum: c_int = 0;
            while (i < count) : (i += 1) {
                sum += @cVaArg(&ap, c_int);
                sum += @cVaArg(&copy, c_int) * 2;
            }
            return sum;
        }
    };

    try std.testing.expectEqual(@as(c_int, 0), S.add(0));
    try std.testing.expectEqual(@as(c_int, 3), S.add(1, @as(c_int, 1)));
    try std.testing.expectEqual(@as(c_int, 9), S.add(2, @as(c_int, 1), @as(c_int, 2)));
}

test "unused VaList arg" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_llvm and !builtin.os.tag.isDarwin() and builtin.cpu.arch.isAARCH64()) {
        // https://github.com/ziglang/zig/issues/14096
        return error.SkipZigTest;
    }
    if (builtin.cpu.arch == .x86_64 and builtin.os.tag == .windows and builtin.zig_backend == .stage2_llvm) {
        // https://github.com/ziglang/zig/issues/16961
        return error.SkipZigTest; // TODO
    }
    if (builtin.cpu.arch == .s390x and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/21350
    if (builtin.cpu.arch.isSPARC() and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/23718
    if (builtin.cpu.arch.isRISCV() and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/25064

    const S = struct {
        fn thirdArg(dummy: c_int, ...) callconv(.c) c_int {
            _ = dummy;

            var ap = @cVaStart();
            defer @cVaEnd(&ap);

            _ = @cVaArg(&ap, c_int);
            return @cVaArg(&ap, c_int);
        }
    };
    const x = S.thirdArg(0, @as(c_int, 1), @as(c_int, 2));
    try std.testing.expectEqual(@as(c_int, 2), x);
}

test "floating point VaList args" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/16961

    // Float register arguments are handled specially on cc == .x86_64_win, so it's important that we test all 4 slots,
    // and pre-C23 doesn't allow a variadic function without at least one non-variadic argument.
    if (builtin.zig_backend == .stage2_c) return error.SkipZigTest;

    const S = struct {
        fn proxy(...) callconv(.c) void {
            var ap = @cVaStart();
            defer @cVaEnd(&ap);

            var out_f32: [3]f32 = undefined;
            var out_f64: [3]f64 = undefined;
            out_f32[0] = @cVaArg(&ap, f32);
            out_f64[0] = @cVaArg(&ap, f64);
            out_f32[1] = @cVaArg(&ap, f32);
            out_f64[1] = @cVaArg(&ap, f64);
            out_f32[2] = @cVaArg(&ap, f32);
            out_f64[2] = @cVaArg(&ap, f64);
            @cVaArg(&ap, *[3]f32).* = out_f32;
            @cVaArg(&ap, *[3]f64).* = out_f64;
        }
    };

    const expected_f32: []const f32 = &.{ 1000, std.math.floatMax(f32), std.math.floatMin(f32) };
    const expected_f64: []const f64 = &.{ 2000, std.math.floatMax(f64), std.math.floatMin(f64) };
    var actual_f32: [3]f32 = undefined;
    var actual_f64: [3]f64 = undefined;
    S.proxy(
        expected_f32[0],
        expected_f64[0],
        expected_f32[1],
        expected_f64[1],
        expected_f32[2],
        expected_f64[2],
        &actual_f32,
        &actual_f64,
    );

    try std.testing.expectEqualSlices(f32, expected_f32, &actual_f32);
    try std.testing.expectEqualSlices(f64, expected_f64, &actual_f64);
}

test "overflowed frame varargs" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_llvm and !builtin.os.tag.isDarwin() and builtin.cpu.arch.isAARCH64()) {
        // https://github.com/ziglang/zig/issues/14096
        return error.SkipZigTest;
    }
    if (builtin.cpu.arch == .x86_64 and builtin.os.tag == .windows and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // TODO
    if (builtin.cpu.arch == .x86 and builtin.os.tag == .windows and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://codeberg.org/ziglang/zig/issues/37448
    if (builtin.cpu.arch == .s390x and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/21350
    if (builtin.cpu.arch.isSPARC() and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/23718
    if (builtin.cpu.arch.isRISCV() and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/25064
    if (builtin.cpu.arch.isPowerpc() and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://codeberg.org/ziglang/zig/issues/37431

    const S = struct {
        fn foo(out: *[3]u64, _: u64, _: u64, _: u64, _: u64, _: u64, _: u64, ...) callconv(.c) void {
            var va = @cVaStart();
            defer @cVaEnd(&va);
            for (out) |*value| value.* = @cVaArg(&va, u64);
        }
    };

    var actual: [3]u64 = undefined;
    S.foo(&actual, 2, 3, 4, 5, 6, 7, @as(u64, 100), @as(u64, 200), @as(u64, 300));
    try std.testing.expectEqualSlices(u64, &.{ 100, 200, 300 }, &actual);
}

test "vector register count of variadic functions on x86_64" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;
    if (builtin.zig_backend != .stage2_x86_64 and builtin.zig_backend != .stage2_llvm) return error.SkipZigTest;

    const S = struct {
        const Big = extern struct { sum: f64, a: f64, b: f64, c: f64 };

        inline fn sumList(ap: *std.lang.VaList, n: c_int) f64 {
            var total: f64 = 0;
            for (0..@intCast(n)) |_| total += @cVaArg(ap, f64);
            return total;
        }
        // The low byte of the address is 0, which al must not be.
        fn sum(n: c_int, ...) align(256) callconv(.c) f64 {
            var ap = @cVaStart();
            defer @cVaEnd(&ap);
            return sumList(&ap, n);
        }
        fn sumBig(n: c_int, ...) align(256) callconv(.c) Big {
            var ap = @cVaStart();
            defer @cVaEnd(&ap);
            return .{ .sum = sumList(&ap, n), .a = 1, .b = 2, .c = 3 };
        }
        fn LargeFrame(comptime size: usize) type {
            return struct {
                fn sum(n: c_int, ...) callconv(.c) f64 {
                    var buf: [size]u8 = undefined;
                    const ptr: *volatile [size]u8 = &buf;
                    ptr[0] = 1;
                    var ap = @cVaStart();
                    defer @cVaEnd(&ap);
                    return sumList(&ap, n) * @as(f64, @floatFromInt(ptr[0]));
                }
            };
        }
        noinline fn throughPointer(f: *const fn (c_int, ...) callconv(.c) f64) f64 {
            return f(3, @as(f64, 1.5), @as(f64, 2.5), @as(f64, 3.0));
        }
        noinline fn resultInMemory(f: *const fn (c_int, ...) callconv(.c) Big, depth: u32) bool {
            // Other low bytes of the address of the result.
            var pad: [16]u8 align(16) = undefined;
            const ptr: *volatile [16]u8 = &pad;
            ptr[0] = @truncate(depth);
            const direct = sumBig(3, @as(f64, 1.5), @as(f64, 2.5), @as(f64, 3.0));
            const indirect = f(3, @as(f64, 1.5), @as(f64, 2.5), @as(f64, 3.0));
            if (direct.sum != 7 or indirect.sum != 7 or indirect.c != 3) return false;
            return depth == 0 or (resultInMemory(f, depth - 1) and ptr[0] == @as(u8, @truncate(depth)));
        }
    };
    try expect(S.throughPointer(&S.sum) == 7);
    try expect(S.resultInMemory(&S.sumBig, 20));
    inline for (0..16) |i| try expect(S.throughPointer(&S.LargeFrame(200000 + 16 * i).sum) == 7);
}

test "large variable arguments on x86_64" {
    if (builtin.cpu.arch != .x86_64 or builtin.os.tag == .windows) return error.SkipZigTest;

    const S = struct {
        // Variable arguments that are vectors of more than 16 bytes go in memory, like this struct.
        const Memory = extern struct { a: [8]f32 };
        fn memory(_: c_int, x: Memory, y: Memory, z: Memory) callconv(.c) f32 {
            return x.a[0] + y.a[1] * 10 + z.a[7] * 100;
        }
        fn quad(_: c_int, x: f128, y: f128) callconv(.c) f128 {
            return x * 10 + y;
        }
    };
    var memory: *const fn (c_int, ...) callconv(.c) f32 = @ptrCast(&S.memory);
    _ = &memory;
    var vector: @Vector(8, f32) = .{ 1, 2, 3, 4, 5, 6, 7, 8 };
    _ = &vector;
    // TODO: without AVX, the LLVM backend passes the vector in two registers.
    if (builtin.zig_backend != .stage2_llvm or builtin.cpu.has(.x86, .avx))
        try expect(memory(0, vector, -vector, vector + vector) == 1581);
    var quad: *const fn (c_int, ...) callconv(.c) f128 = @ptrCast(&S.quad);
    _ = &quad;
    var float: f128 = 1;
    _ = &float;
    try expect(quad(0, float, float + 1) == 12);
}

test "vectors and structs as variadic arguments" {
    switch (builtin.zig_backend) {
        .stage2_x86_64 => {},
        else => return error.SkipZigTest, // TODO
    }

    const S = struct {
        fn Reader(comptime T: type) type {
            return struct {
                // The integers show if the size of an argument is wrong. There are more arguments than registers.
                fn read(expected: *const [10]T, ...) callconv(.c) c_int {
                    var ap = @cVaStart();
                    defer @cVaEnd(&ap);
                    for (expected, 0..) |x, i| {
                        if (@cVaArg(&ap, c_int) != i) return @intCast(i);
                        const arg = @cVaArg(&ap, T);
                        if (!std.meta.eql(asArray(arg), asArray(x))) return @intCast(100 + i);
                    }
                    return @cVaArg(&ap, c_int);
                }
                fn ignore(_: c_int, ...) callconv(.c) c_int {
                    var ap = @cVaStart();
                    defer @cVaEnd(&ap);
                    _ = @cVaArg(&ap, T);
                    _ = @cVaArg(&ap, T);
                    return @cVaArg(&ap, c_int);
                }
            };
        }

        fn asArray(x: anytype) switch (@typeInfo(@TypeOf(x))) {
            .vector => |v| [v.len]v.child,
            else => @TypeOf(x),
        } {
            return x;
        }

        fn check(v: anytype) !void {
            const R = Reader(@TypeOf(v[0]));
            try std.testing.expectEqual(1000, R.read(
                &v,
                @as(c_int, 0),
                v[0],
                @as(c_int, 1),
                v[1],
                @as(c_int, 2),
                v[2],
                @as(c_int, 3),
                v[3],
                @as(c_int, 4),
                v[4],
                @as(c_int, 5),
                v[5],
                @as(c_int, 6),
                v[6],
                @as(c_int, 7),
                v[7],
                @as(c_int, 8),
                v[8],
                @as(c_int, 9),
                v[9],
                @as(c_int, 1000),
            ));
            try std.testing.expectEqual(77, R.ignore(0, v[0], v[1], @as(c_int, 77)));
        }

        fn checkVector(comptime len: comptime_int, comptime T: type) !void {
            var v: [10]@Vector(len, T) = undefined;
            for (&v, 0..) |*x, i| {
                var array: [len]T = undefined;
                for (&array, 1..) |*elem, j| elem.* = if (@typeInfo(T) == .float) @floatFromInt(i * len + j) else @intCast(i * len + j);
                x.* = array;
            }
            try check(v);
        }

        fn checkStruct(comptime T: type) !void {
            var v: [10]T = undefined;
            for (&v, 0..) |*x, i| inline for (@typeInfo(T).@"struct".field_names, 1..) |name, j| {
                @field(x, name) = if (@typeInfo(@FieldType(T, name)) == .float) @floatFromInt(i * 10 + j) else @intCast(i * 10 + j);
            };
            try check(v);
        }
    };

    try S.checkVector(16, u8);
    try S.checkVector(4, i32);
    try S.checkVector(4, f32);
    try S.checkVector(2, f64);
    if (builtin.os.tag != .windows) {
        try S.checkVector(1, u8);
        try S.checkVector(4, u8);
        try S.checkVector(2, i32);
        try S.checkVector(3, u32);
        try S.checkVector(8, f32);
        try S.checkVector(8, u64);
    }
    try S.checkStruct(extern struct { a: i32, b: i32 });
    try S.checkStruct(extern struct { a: f32 });
    try S.checkStruct(extern struct { a: f32, b: f32, c: f32 });
    try S.checkStruct(extern struct { a: f64, b: f64 });
    try S.checkStruct(extern struct { a: i32, b: f64 });
    try S.checkStruct(extern struct { a: f64, b: i32 });
    try S.checkStruct(extern struct { a: u64, b: u64 });
    try S.checkStruct(extern struct { a: u64, b: f64, c: u64 });
    try S.checkStruct(extern struct { a: f64, b: f64, c: f64, d: f64 });
    try S.checkStruct(extern struct { a: u128 });
    const Large = extern struct { a: [1024]u8, b: u64 };
    try S.check(@as([10]Large, @splat(.{ .a = @splat(5), .b = 6 })));
    try S.check(@as([10]i128, .{ -1, 2, -3, 4, 5, 6, 7, 8, 9, std.math.minInt(i128) }));
    if (!builtin.os.tag.isDarwin()) try S.check(@as([10]f128, .{ -1, 2, -3, 4, 5, 6, 7, 8, 9, 0.5 }));
}

test "list of variable arguments read by another function" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_llvm and !builtin.os.tag.isDarwin() and builtin.cpu.arch.isAARCH64()) {
        // https://github.com/ziglang/zig/issues/14096
        return error.SkipZigTest;
    }
    if (builtin.cpu.arch == .x86_64 and builtin.os.tag == .windows and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // TODO
    if (builtin.cpu.arch == .s390x and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/21350
    if (builtin.cpu.arch.isSPARC() and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/23718
    if (builtin.cpu.arch.isRISCV() and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/ziglang/zig/issues/25064

    const S = struct {
        // Both functions read arguments from registers, and then from the stack.
        noinline fn readMore(ap: *std.lang.VaList, count: usize) f64 {
            var sum: f64 = 0;
            for (0..count) |i| {
                const factor: f64 = @floatFromInt(i + 1);
                sum += factor * @as(f64, @floatFromInt(@cVaArg(ap, c_int)));
                sum += factor * 1000 * @cVaArg(ap, f64);
            }
            return sum;
        }
        fn read(count: c_int, ...) callconv(.c) f64 {
            var ap = @cVaStart();
            defer @cVaEnd(&ap);
            const first = readMore(&ap, 2);
            const middle = @cVaArg(&ap, c_int);
            const rest = readMore(&ap, @intCast(count - 2));
            return first + @as(f64, @floatFromInt(middle)) * 1000000 + rest;
        }
    };
    const int: c_int = 1;
    const float: f64 = 0.5;
    try std.testing.expectEqual(3 * (1 + 500) + 7 * 1000000 + 55 * (1 + 500), S.read(
        12,
        int,
        float,
        int,
        float,
        @as(c_int, 7),
        int,
        float,
        int,
        float,
        int,
        float,
        int,
        float,
        int,
        float,
        int,
        float,
        int,
        float,
        int,
        float,
        int,
        float,
        int,
        float,
    ));
}

test "list of vectors and structs read by another function" {
    switch (builtin.zig_backend) {
        .stage2_x86_64 => {},
        else => return error.SkipZigTest, // TODO
    }

    const S = struct {
        const Mixed = extern struct { a: i32, b: f64 };
        noinline fn sum(ap: *std.lang.VaList, count: usize) f64 {
            var total: f64 = 0;
            for (0..count) |_| {
                const mixed = @cVaArg(ap, Mixed);
                const vector = @cVaArg(ap, @Vector(4, f32));
                total = total * 2 + @as(f64, @floatFromInt(mixed.a)) + mixed.b + vector[0] * vector[3];
            }
            return total;
        }
        fn read(count: c_int, ...) callconv(.c) f64 {
            var ap = @cVaStart();
            defer @cVaEnd(&ap);
            return sum(&ap, 1) * 1000 + sum(&ap, @intCast(count - 1));
        }
    };
    const mixed: S.Mixed = .{ .a = 3, .b = 0.5 };
    const vector: @Vector(4, f32) = .{ 2, 0, 0, 5 };
    // There are four arguments of each type in registers.
    try std.testing.expectEqual(13.5 * 1000 + 13.5 * 127, S.read(
        8,
        mixed,
        vector,
        mixed,
        vector,
        mixed,
        vector,
        mixed,
        vector,
        mixed,
        vector,
        mixed,
        vector,
        mixed,
        vector,
        mixed,
        vector,
    ));
}
