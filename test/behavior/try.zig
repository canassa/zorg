const std = @import("std");
const builtin = @import("builtin");
const assert = std.debug.assert;
const expect = std.testing.expect;

test "try on error union" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    try tryOnErrorUnionImpl();
    try comptime tryOnErrorUnionImpl();
}

fn tryOnErrorUnionImpl() !void {
    const x = if (returnsTen()) |val| val + 1 else |err| switch (err) {
        error.ItBroke, error.NoMem => 1,
        error.CrappedOut => @as(i32, 2),
        else => unreachable,
    };
    try expect(x == 11);
}

fn returnsTen() anyerror!i32 {
    return 10;
}

test "try without vars" {
    const result1 = if (failIfTrue(true)) 1 else |_| @as(i32, 2);
    try expect(result1 == 2);

    const result2 = if (failIfTrue(false)) 1 else |_| @as(i32, 2);
    try expect(result2 == 1);
}

fn failIfTrue(ok: bool) anyerror!void {
    if (ok) {
        return error.ItBroke;
    } else {
        return;
    }
}

test "try then not executed with assignment" {
    if (failIfTrue(true)) {
        unreachable;
    } else |err| {
        try expect(err == error.ItBroke);
    }
}

test "`try`ing an if/else expression" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        fn getError() !void {
            return error.Test;
        }

        fn getError2() !void {
            var a: u8 = 'c';
            _ = &a;
            try if (a == 'a') getError() else if (a == 'b') getError() else getError();
        }
    };

    try std.testing.expectError(error.Test, S.getError2());
}

test "'return try' of empty error set in function returning non-error" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        fn succeed0() error{}!u32 {
            return 123;
        }
        fn succeed1() !u32 {
            return 456;
        }
        fn tryNoError0() u32 {
            return try succeed0();
        }
        fn tryNoError1() u32 {
            return try succeed1();
        }
        fn tryNoError2() u32 {
            const e: error{}!u32 = 789;
            return try e;
        }
        fn doTheTest() !void {
            const res0 = tryNoError0();
            const res1 = tryNoError1();
            const res2 = tryNoError2();
            try expect(res0 == 123);
            try expect(res1 == 456);
            try expect(res2 == 789);
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "'return try' through conditional" {
    const S = struct {
        fn get(t: bool) !u32 {
            return try if (t) inner() else error.TestFailed;
        }
        fn inner() !u16 {
            return 123;
        }
    };

    {
        const result = try S.get(true);
        try expect(result == 123);
    }

    {
        const result = try comptime S.get(true);
        comptime std.debug.assert(result == 123);
    }
}

test "try ptr propagation const" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        fn foo0() !u32 {
            return 0;
        }

        fn foo1() error{Bad}!u32 {
            return 1;
        }

        fn foo2() anyerror!u32 {
            return 2;
        }

        fn doTheTest() !void {
            const res0: *const u32 = &(try foo0());
            const res1: *const u32 = &(try foo1());
            const res2: *const u32 = &(try foo2());
            try expect(res0.* == 0);
            try expect(res1.* == 1);
            try expect(res2.* == 2);
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "try ptr propagation mutate" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        fn foo0() !u32 {
            return 0;
        }

        fn foo1() error{Bad}!u32 {
            return 1;
        }

        fn foo2() anyerror!u32 {
            return 2;
        }

        fn doTheTest() !void {
            var f0 = foo0();
            var f1 = foo1();
            var f2 = foo2();

            const res0: *u32 = &(try f0);
            const res1: *u32 = &(try f1);
            const res2: *u32 = &(try f2);

            res0.* += 1;
            res1.* += 1;
            res2.* += 1;

            try expect(f0 catch unreachable == 1);
            try expect(f1 catch unreachable == 2);
            try expect(f2 catch unreachable == 3);

            try expect(res0.* == 1);
            try expect(res1.* == 2);
            try expect(res2.* == 3);
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "try pointer expression alignment" {
    const S = struct {
        fn doTheTest(p: *align(1) (anyerror!u32)) !void {
            comptime assert(@TypeOf(&(try p.*)) == *align(1) u32);
            try expect((try p.*) == 10);
        }
    };
    var x: anyerror!u32 = 10;
    try S.doTheTest(&x);
}

const Failure = error{ First, Second };

noinline fn valueOrError(comptime T: type, fail: bool, value: T) Failure!T {
    return if (fail) error.First else value;
}

noinline fn modifyPayload(comptime T: type, value: T, operand: T, results: *[5]T) Failure!T {
    const result = valueOrError(T, false, value);
    results[0] = (try result) +% operand;
    results[1] = ~(try result);
    results[2] = (try result) ^ operand;
    results[3] = (try result) -% operand;
    results[4] = (try result) << 3;
    return result;
}

noinline fn modifyPayloadInLoop(comptime T: type, value: T, operand: T, n: usize) Failure!T {
    const result = valueOrError(T, false, value);
    var sum: T = 0;
    for (0..n) |_| sum +%= (try result) ^ operand;
    return sum;
}

test "modify the payload of an error union that is used again" {
    inline for (.{ u8, u16, u32, u40, u64, i64, u128 }) |T| {
        const value: T = @truncate(0x1234_5678_9abc_def0_1357);
        const operand: T = @truncate(0x7f3f_1f0f_ffff_0f0f);
        var results: [5]T = undefined;
        try expect((try modifyPayload(T, value, operand, &results)) == value);
        try expect(results[0] == value +% operand);
        try expect(results[1] == ~value);
        try expect(results[2] == value ^ operand);
        try expect(results[3] == value -% operand);
        try expect(results[4] == value << 3);
        try expect((try modifyPayloadInLoop(T, value, operand, 3)) == (value ^ operand) *% 3);
    }
}

// `try` on the address of a local that is stored once.

const Payload = struct { a: u64, bytes: [16]u8, b: u32 };

fn payload(seed: u8) Payload {
    var result: Payload = .{ .a = seed, .bytes = undefined, .b = @as(u32, seed) * 1000 };
    for (&result.bytes, 0..) |*byte, i| byte.* = seed +% @as(u8, @intCast(i));
    return result;
}

noinline fn getPayload(seed: u8) Failure!Payload {
    if (seed == 0) return error.First;
    return payload(seed);
}

noinline fn getBytes(seed: u8) Failure![16]u8 {
    if (seed == 0) return error.Second;
    return payload(seed).bytes;
}

noinline fn getSlice(bytes: []const u8, len: usize) Failure![]const u8 {
    return if (len > bytes.len) error.First else bytes[0..len];
}

noinline fn changePayload(ptr: *Payload) void {
    ptr.a += 100;
}

noinline fn sliceOfSlice(bytes: []const u8, len: usize) Failure!u16 {
    const pair = (try getSlice(bytes, len))[0..2];
    return @as(u16, pair[0]) << 8 | pair[1];
}

noinline fn sliceOfArray(seed: u8, start: usize) Failure!u32 {
    // The slice needs an address, so the array stays in the local.
    const part = (try getBytes(seed))[start..][0..3];
    const known = (try getBytes(seed))[1..4];
    return @as(u32, part[0]) + part[2] + known[0] + known[2];
}

noinline fn partsOfPayload(seed: u8, i: usize) Failure!u64 {
    const result = getPayload(seed);
    const fields = (try result).a + (try getPayload(seed)).b;
    return fields + (try result).bytes[i] + (try result).bytes[2] + (try getBytes(seed))[i + 1];
}

test "try on the address of a local reads parts of the payload" {
    try expect(try sliceOfSlice(&.{ 1, 2, 3 }, 3) == 0x102);
    try expect(sliceOfSlice(&.{ 1, 2, 3 }, 4) == error.First);
    try expect(try sliceOfArray(10, 5) == 15 + 17 + 11 + 13);
    try expect(sliceOfArray(0, 5) == error.Second);
    try expect(try partsOfPayload(7, 4) == 7 + 7000 + 11 + 9 + 12);
    try expect(partsOfPayload(0, 4) == error.First);
}

noinline fn storedInLoop(bytes: []const u8, n: usize) Failure!u32 {
    var sum: u32 = 0;
    for (0..n) |i| {
        const pair = (try getSlice(bytes[i..], 2))[0..2];
        sum = sum * 3 + pair[0] + pair[1];
    }
    return sum;
}

noinline fn storedBeforeLoop(seed: u8, n: usize) Failure!u64 {
    const result = getPayload(seed);
    var sum: u64 = 0;
    for (0..n) |i| {
        const changed = ((try result).a +% i) ^ (try result).b;
        sum = sum * 3 + changed + (try result).bytes[i];
    }
    return sum;
}

test "try on the address of a local in a loop" {
    try expect(try storedInLoop(&.{ 1, 2, 4, 8 }, 3) == (3 * 3 + 6) * 3 + 12);
    try expect(storedInLoop(&.{ 1, 2, 4, 8 }, 4) == error.First);
    var sum: u64 = 0;
    for (0..4) |i| sum = sum * 3 + ((5 + i) ^ 5000) + 5 + i;
    try expect(try storedBeforeLoop(5, 4) == sum);
    try expect(storedBeforeLoop(0, 4) == error.First);
}

noinline fn readInErrdefer(seed: u8, seen: *Failure!Payload, runs: *u32) Failure!u64 {
    const result = getPayload(seed);
    errdefer {
        seen.* = result;
        runs.* += 1;
    }
    if ((try result).a == 9) return error.Second;
    return (try result).a + (try result).b;
}

noinline fn setError(result: *Failure!Payload) void {
    result.* = error.Second;
}

noinline fn changeInErrdefer(seed: u8, seen: *Failure!Payload) Failure!u64 {
    var result = getPayload(seed);
    errdefer {
        setError(&result);
        seen.* = result;
    }
    return (try result).a;
}

noinline fn storeInErrdefer(seed: u8, seen: *Failure!Payload) Failure!u64 {
    var result = getPayload(seed);
    errdefer {
        result = error.Second;
        seen.* = result;
    }
    return (try result).a;
}

noinline fn partOfLocal(seed: u8) Failure!u64 {
    const pair: [2]Failure!Payload = .{ getPayload(seed), getPayload(seed + 1) };
    return (try pair[1]).a + (try pair[1]).bytes[1];
}

noinline fn readAgain(seed: u8, other: u8) Failure!Payload {
    const result = getPayload(seed);
    const changed = (try result).a *% 3 +% other;
    var copy = try result;
    copy.b +%= @truncate(changed);
    if ((try result).a != copy.a) return error.Second;
    return copy;
}

test "the local is read by the error path and after the try" {
    var seen: Failure!Payload = undefined;
    var runs: u32 = 0;
    try expect(try readInErrdefer(3, &seen, &runs) == 3003);
    try expect(runs == 0);
    try expect(readInErrdefer(0, &seen, &runs) == error.First);
    try expect(runs == 1);
    try std.testing.expectError(error.First, seen);
    try expect(readInErrdefer(9, &seen, &runs) == error.Second);
    try expect(runs == 2);
    try std.testing.expectEqualDeep(payload(9), try seen);

    try expect(try changeInErrdefer(3, &seen) == 3);
    try expect(changeInErrdefer(0, &seen) == error.First);
    try std.testing.expectError(error.Second, seen);
    seen = payload(1);
    try expect(try storeInErrdefer(3, &seen) == 3);
    try expect(storeInErrdefer(0, &seen) == error.First);
    try std.testing.expectError(error.Second, seen);
    try expect(try partOfLocal(3) == 9);

    var expected = payload(4);
    expected.b += 4 * 3 + 1;
    try std.testing.expectEqualDeep(expected, try readAgain(4, 1));
    try expect(readAgain(0, 1) == error.First);
}

noinline fn storedAgain(seed: u8, other: u8) Failure!u64 {
    var result = getPayload(seed);
    const before = (try result).a;
    result = getPayload(other);
    return before * 1000 + (try result).a;
}

noinline fn storedAgainFromKnownValues(seed: u8, other: u8) Failure!u64 {
    const first = getPayload(seed);
    const second = getPayload(other);
    var result = first;
    const before = (try result).a;
    result = second;
    return before * 1000 + (try result).a;
}

noinline fn storedThroughPayload(seed: u8) Failure!Payload {
    var result = getPayload(seed);
    (try result).a += 1;
    (try result).bytes[3] = 200;
    return result;
}

noinline fn payloadEscapes(seed: u8) Failure!u64 {
    var result = getPayload(seed);
    changePayload(&(try result));
    return (try result).a;
}

noinline fn storedOnOnePath(seed: u8, store: bool) Failure!u64 {
    var result: Failure!Payload = error.Second;
    if (store) result = getPayload(seed);
    return (try result).a + (try result).b;
}

noinline fn sourceChanges(source: *Failure!Payload) Failure!u64 {
    const result = source.*;
    source.* = getPayload(50);
    const a = (try result).a;
    source.* = error.Second;
    return a + (try result).b + (try result).bytes[1];
}

noinline fn sliceSourceChanges(bytes: *[4]u8) Failure!u32 {
    // The bytes are other memory: they are read after the store.
    const pair = (try getSlice(bytes, 4))[0..2];
    bytes[1] = 77;
    return @as(u32, pair[0]) + pair[1];
}

test "try on the address of a local while memory changes" {
    try expect(try storedAgain(2, 6) == 2006);
    try expect(storedAgain(0, 6) == error.First);
    try expect(try storedAgainFromKnownValues(2, 6) == 2006);
    var expected = payload(8);
    expected.a += 1;
    expected.bytes[3] = 200;
    try std.testing.expectEqualDeep(expected, try storedThroughPayload(8));
    try expect(try payloadEscapes(8) == 108);
    try expect(try storedOnOnePath(8, true) == 8008);
    try expect(storedOnOnePath(8, false) == error.Second);
    var source: Failure!Payload = payload(20);
    try expect(try sourceChanges(&source) == 20 + 20000 + 21);
    try std.testing.expectError(error.Second, source);
    var bytes: [4]u8 = .{ 1, 2, 3, 4 };
    try expect(try sliceSourceChanges(&bytes) == 78);
}

test "look at the error of an error union again after try" {
    const S = struct {
        var calls: u32 = 0;

        noinline fn get(comptime T: type, fail: bool, x: T) error{ Fail, Other }!T {
            if (fail) return error.Fail;
            return x;
        }
        noinline fn touch() void {
            calls += 1;
        }
        noinline fn catchAfterCall(comptime T: type, fail: bool, x: T) !T {
            const e = get(T, fail, x);
            const y = try e;
            touch();
            return (e catch return error.Again) +% y;
        }
        noinline fn inBranch(comptime T: type, fail: bool, x: T, c: bool) !T {
            const e = get(T, fail, x);
            errdefer touch();
            const y = try e;
            touch();
            if (c) {
                touch();
                return if (e) |z| z +% 1 else |err| return err;
            }
            return y;
        }
        noinline fn inLoop(comptime T: type, fail: bool, x: T, n: u32) !T {
            const e = get(T, fail, x);
            var sum: T = 0;
            for (0..n) |_| {
                sum +%= try e;
                touch();
                sum +%= e catch return error.Again;
            }
            return sum;
        }
    };
    inline for (.{ u8, u16, u32, u64, u128 }) |T| {
        try expect(try S.catchAfterCall(T, false, 20) == 40);
        try expect(try S.inBranch(T, false, 20, true) == 21);
        try expect(try S.inBranch(T, false, 20, false) == 20);
        try expect(try S.inLoop(T, false, 20, 3) == 120);
        try std.testing.expectError(error.Fail, S.catchAfterCall(T, true, 20));
        try std.testing.expectError(error.Fail, S.inBranch(T, true, 20, true));
        try std.testing.expectError(error.Fail, S.inLoop(T, true, 20, 3));
    }
}

test "a branch without try writes nothing behind the error union" {
    // The result is at offset 2 of the error union, and a C function returns it in two registers. With 14 bytes it ends
    // where the slot ends. What lies behind the slot is another matter in every mode, so there are several functions.
    inline for (.{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 }) |len| {
        const S = struct {
            const Bytes = extern struct { b: [len]u8 };
            const Numbers = [3]u64;

            noinline fn fail(x: u8) error{Fail}!Bytes {
                return if (x == 255) error.Fail else .{ .b = @splat(x) };
            }
            noinline fn call(x: u8) callconv(.c) Bytes {
                return .{ .b = @splat(x) };
            }
            noinline fn numbers(x: u64) Numbers {
                return .{ x, x + 1, x + 2 };
            }

            var sum: u32 = 0;
            noinline fn add(bytes: Bytes) void {
                for (bytes.b) |b| sum += b;
            }
            var last: u32 = 0;
            noinline fn keep(n: u32) void {
                last = n;
            }
            var all: [3]Numbers = undefined;
            noinline fn keepAll(bytes: Bytes, a: *const Numbers, b: *const Numbers, c: *const Numbers) void {
                add(bytes);
                all = .{ a.*, b.*, c.* };
            }

            noinline fn besideParameter(n: u32, x: u8, is_try: bool) error{Fail}!void {
                add(if (is_try) try fail(x) else call(x));
                keep(n);
            }
            noinline fn besideResults(x: u8, is_try: bool) error{Fail}!void {
                const a = numbers(0x1234567);
                const bytes = if (is_try) try fail(x) else call(x);
                const b = numbers(0x2345678);
                const c = numbers(0x3456789);
                keepAll(bytes, &a, &b, &c);
            }
            noinline fn beforeResults(x: u8, is_try: bool) error{Fail}!void {
                const e = fail(x);
                const a = numbers(0x1234567);
                const b = numbers(0x2345678);
                const bytes = if (is_try) try e else call(x);
                const c = numbers(0x3456789);
                keepAll(bytes, &a, &b, &c);
            }
        };
        for ([_]bool{ true, false }) |is_try| {
            S.sum = 0;
            try S.besideParameter(0x12345678, 3, is_try);
            try expect(S.last == 0x12345678);
            for ([_]*const fn (u8, bool) error{Fail}!void{ &S.besideResults, &S.beforeResults }) |function| {
                try function(3, is_try);
                for (S.all, [_]u64{ 0x1234567, 0x2345678, 0x3456789 }) |numbers, x|
                    try expect(numbers[0] == x and numbers[1] == x + 1 and numbers[2] == x + 2);
            }
            try expect(S.sum == 3 * 3 * len);
        }
        try std.testing.expectError(error.Fail, S.besideResults(255, true));
    }
}
