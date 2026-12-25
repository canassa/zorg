const builtin = @import("builtin");
const std = @import("std");
const assert = std.debug.assert;
const expect = std.testing.expect;
const expectError = std.testing.expectError;
const expectEqual = std.testing.expectEqual;
const minInt = std.math.minInt;
const maxInt = std.math.maxInt;

test "switch with numbers" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    try testSwitchWithNumbers(13);
}

fn testSwitchWithNumbers(x: u32) !void {
    const result = switch (x) {
        1, 2, 3, 4...8 => false,
        13 => true,
        else => false,
    };
    try expect(result);
}

test "switch with all ranges" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    try expect(testSwitchWithAllRanges(50, 3) == 1);
    try expect(testSwitchWithAllRanges(101, 0) == 2);
    try expect(testSwitchWithAllRanges(300, 5) == 3);
    try expect(testSwitchWithAllRanges(301, 6) == 6);
}

fn testSwitchWithAllRanges(x: u32, y: u32) u32 {
    return switch (x) {
        0...100 => 1,
        101...200 => 2,
        201...300 => 3,
        else => y,
    };
}

test "switch arbitrary int size" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest; // TODO

    try expect(testSwitchArbInt(u64, 0) == 0);
    try expect(testSwitchArbInt(u64, 12) == 1);
    try expect(testSwitchArbInt(u64, maxInt(u64)) == 2);
    try expect(testSwitchArbInt(u64, 5555) == 3);

    try expect(testSwitchArbInt(i64, minInt(i64)) == 0);
    try expect(testSwitchArbInt(i64, 12) == 1);
    try expect(testSwitchArbInt(i64, maxInt(i64)) == 2);
    try expect(testSwitchArbInt(i64, -1000) == 3);

    try expect(testSwitchArbInt(u128, 0) == 0);
    try expect(testSwitchArbInt(u128, 12) == 1);
    try expect(testSwitchArbInt(u128, maxInt(u128)) == 2);
    try expect(testSwitchArbInt(u128, 5555) == 3);

    try expect(testSwitchArbInt(i128, minInt(i128)) == 0);
    try expect(testSwitchArbInt(i128, 12) == 1);
    try expect(testSwitchArbInt(i128, maxInt(i128)) == 2);
    try expect(testSwitchArbInt(i128, -1000) == 3);
}

fn testSwitchArbInt(comptime T: type, x: T) u32 {
    return switch (x) {
        minInt(T) => 0,
        10...15 => 1,
        maxInt(T) => 2,
        else => 3,
    };
}

test "implicit comptime switch" {
    const x = 3 + 4;
    const result = switch (x) {
        3 => 10,
        4 => 11,
        5, 6 => 12,
        7, 8 => 13,
        else => 14,
    };

    comptime {
        try expect(result + 1 == 14);
    }
}

test "switch on enum" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const fruit = Fruit.Orange;
    try expect(nonConstSwitchOnEnum(fruit));
}
const Fruit = enum {
    Apple,
    Orange,
    Banana,
};
fn nonConstSwitchOnEnum(fruit: Fruit) bool {
    return switch (fruit) {
        Fruit.Apple => false,
        Fruit.Orange => true,
        Fruit.Banana => false,
    };
}

test "switch statement" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    try nonConstSwitch(SwitchStatementFoo.C);
}
fn nonConstSwitch(foo: SwitchStatementFoo) !void {
    const val = switch (foo) {
        SwitchStatementFoo.A => @as(i32, 1),
        SwitchStatementFoo.B => 2,
        SwitchStatementFoo.C => 3,
        SwitchStatementFoo.D => 4,
    };
    try expect(val == 3);
}
const SwitchStatementFoo = enum { A, B, C, D };

test "switch with multiple expressions" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const x = switch (returnsFive()) {
        1, 2, 3 => 1,
        4, 5, 6 => 2,
        else => @as(i32, 3),
    };
    try expect(x == 2);
}
fn returnsFive() i32 {
    return 5;
}

test "switch on type" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    try expect(trueIfBoolFalseOtherwise(bool));
    try expect(!trueIfBoolFalseOtherwise(i32));
}

fn trueIfBoolFalseOtherwise(comptime T: type) bool {
    return switch (T) {
        bool => true,
        else => false,
    };
}

test "switching on booleans" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    try testSwitchOnBools();
    try comptime testSwitchOnBools();
}

fn testSwitchOnBools() !void {
    try expect(testSwitchOnBoolsTrueAndFalse(true) == false);
    try expect(testSwitchOnBoolsTrueAndFalse(false) == true);

    try expect(testSwitchOnBoolsTrueWithElse(true) == false);
    try expect(testSwitchOnBoolsTrueWithElse(false) == true);

    try expect(testSwitchOnBoolsFalseWithElse(true) == false);
    try expect(testSwitchOnBoolsFalseWithElse(false) == true);
}

fn testSwitchOnBoolsTrueAndFalse(x: bool) bool {
    return switch (x) {
        true => false,
        false => true,
    };
}

fn testSwitchOnBoolsTrueWithElse(x: bool) bool {
    return switch (x) {
        true => false,
        else => true,
    };
}

fn testSwitchOnBoolsFalseWithElse(x: bool) bool {
    return switch (x) {
        false => true,
        else => false,
    };
}

test "u0" {
    var val: u0 = 0;
    _ = &val;
    switch (val) {
        0 => try expect(val == 0),
    }
}

test "undefined.u0" {
    var val: u0 = undefined;
    _ = &val;
    switch (val) {
        0 => try expect(val == 0),
    }
}

test "switch with disjoint range" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    var q: u8 = 0;
    _ = &q;
    switch (q) {
        0...125 => {},
        127...255 => {},
        126...126 => {},
    }
}

test "switch variable for range and multiple prongs" {
    const S = struct {
        fn doTheTest() !void {
            try doTheSwitch(16);
            try doTheSwitch(42);
        }
        fn doTheSwitch(q: u8) !void {
            switch (q) {
                0...40 => |x| try expect(x == 16),
                41, 42, 43 => |x| try expect(x == 42),
                else => try expect(false),
            }
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

var state: u32 = 0;
fn poll() void {
    switch (state) {
        0 => {
            state = 1;
        },
        else => {
            state += 1;
        },
    }
}

test "switch on global mutable var isn't constant-folded" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    while (state < 2) {
        poll();
    }
}

const SwitchProngWithVarEnum = union(enum) {
    One: i32,
    Two: f32,
    Meh: void,
};

test "switch prong with variable" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    try switchProngWithVarFn(SwitchProngWithVarEnum{ .One = 13 });
    try switchProngWithVarFn(SwitchProngWithVarEnum{ .Two = 13.0 });
    try switchProngWithVarFn(SwitchProngWithVarEnum{ .Meh = {} });
}
fn switchProngWithVarFn(a: SwitchProngWithVarEnum) !void {
    switch (a) {
        SwitchProngWithVarEnum.One => |x| {
            try expect(x == 13);
        },
        SwitchProngWithVarEnum.Two => |x| {
            try expect(x == 13.0);
        },
        SwitchProngWithVarEnum.Meh => |x| {
            const v: void = x;
            _ = v;
        },
    }
}

test "switch on enum using pointer capture" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    try testSwitchEnumPtrCapture();
    try comptime testSwitchEnumPtrCapture();
}

fn testSwitchEnumPtrCapture() !void {
    var value = SwitchProngWithVarEnum{ .One = 1234 };
    switch (value) {
        SwitchProngWithVarEnum.One => |*x| x.* += 1,
        else => unreachable,
    }
    switch (value) {
        SwitchProngWithVarEnum.One => |x| try expect(x == 1235),
        else => unreachable,
    }
}

test "switch handles all cases of number" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    try testSwitchHandleAllCases();
    try comptime testSwitchHandleAllCases();
}

fn testSwitchHandleAllCases() !void {
    try expect(testSwitchHandleAllCasesExhaustive(0) == 3);
    try expect(testSwitchHandleAllCasesExhaustive(1) == 2);
    try expect(testSwitchHandleAllCasesExhaustive(2) == 1);
    try expect(testSwitchHandleAllCasesExhaustive(3) == 0);

    try expect(testSwitchHandleAllCasesRange(100) == 0);
    try expect(testSwitchHandleAllCasesRange(200) == 1);
    try expect(testSwitchHandleAllCasesRange(201) == 2);
    try expect(testSwitchHandleAllCasesRange(202) == 4);
    try expect(testSwitchHandleAllCasesRange(230) == 3);
}

fn testSwitchHandleAllCasesExhaustive(x: u2) u2 {
    return switch (x) {
        0 => @as(u2, 3),
        1 => 2,
        2 => 1,
        3 => 0,
    };
}

fn testSwitchHandleAllCasesRange(x: u8) u8 {
    return switch (x) {
        0...100 => @as(u8, 0),
        101...200 => 1,
        201, 203 => 2,
        202 => 4,
        204...255 => 3,
    };
}

test "switch on union with some prongs capturing" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const X = union(enum) {
        a,
        b: i32,
    };

    var x: X = X{ .b = 10 };
    _ = &x;
    const y: i32 = switch (x) {
        .a => unreachable,
        .b => |b| b + 1,
    };
    try expect(y == 11);
}

const Number = union(enum) {
    One: u64,
    Two: u8,
    Three: f32,
};

const number = Number{ .Three = 1.23 };

fn returnsFalse() bool {
    switch (number) {
        Number.One => |x| return x > 1234,
        Number.Two => |x| return x == 'a',
        Number.Three => |x| return x > 12.34,
    }
}
test "switch on const enum with var" {
    try expect(!returnsFalse());
}

test "anon enum literal used in switch on union enum" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const Foo = union(enum) {
        a: i32,
    };

    var foo = Foo{ .a = 1234 };
    _ = &foo;
    switch (foo) {
        .a => |x| {
            try expect(x == 1234);
        },
    }
}

test "switch all prongs unreachable" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    try testAllProngsUnreachable();
    try comptime testAllProngsUnreachable();
}

fn testAllProngsUnreachable() !void {
    try expect(switchWithUnreachable(1) == 2);
    try expect(switchWithUnreachable(2) == 10);
}

fn switchWithUnreachable(x: i32) i32 {
    while (true) {
        switch (x) {
            1 => return 2,
            2 => break,
            else => continue,
        }
    }
    return 10;
}

test "capture value of switch with all unreachable prongs" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const x = return_a_number() catch |err| switch (err) {
        else => unreachable,
    };
    try expect(x == 1);
}

fn return_a_number() anyerror!i32 {
    return 1;
}

test "switch on integer with else capturing expr" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const S = struct {
        fn doTheTest() !void {
            var x: i32 = 5;
            _ = &x;
            switch (x + 10) {
                14 => return error.TestFailed,
                16 => return error.TestFailed,
                else => |e| try expect(e == 15),
            }
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "else prong of switch on error set excludes other cases" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        fn doTheTest() !void {
            try expectError(error.C, bar());
        }
        const E = error{
            A,
            B,
        } || E2;

        const E2 = error{
            C,
            D,
        };

        fn foo() E!void {
            return error.C;
        }

        fn bar() E2!void {
            foo() catch |err| switch (err) {
                error.A, error.B => {},
                else => |e| return e,
            };
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "switch prongs with error set cases make a new error set type for capture value" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        fn doTheTest() !void {
            try expectError(error.B, bar());
        }
        const E = E1 || E2;

        const E1 = error{
            A,
            B,
        };

        const E2 = error{
            C,
            D,
        };

        fn foo() E!void {
            return error.B;
        }

        fn bar() E1!void {
            foo() catch |err| switch (err) {
                error.A, error.B => |e| return e,
                else => {},
            };
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "return result loc and then switch with range implicit casted to error union" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const S = struct {
        fn doTheTest() !void {
            try expect((func(0xb) catch unreachable) == 0xb);
        }
        fn func(d: u8) anyerror!u8 {
            return switch (d) {
                0xa...0xf => d,
                else => unreachable,
            };
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "switch with null and T peer types and inferred result location type" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const S = struct {
        fn doTheTest(c: u8) !void {
            if (switch (c) {
                0 => true,
                else => null,
            }) |v| {
                _ = v;
                return error.TestFailed;
            }
        }
    };
    try S.doTheTest(1);
    try comptime S.doTheTest(1);
}

test "switch prongs with cases with identical payload types" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const Union = union(enum) {
        A: usize,
        B: isize,
        C: usize,
    };
    const S = struct {
        fn doTheTest() !void {
            try doTheSwitch1(Union{ .A = 8 });
            try doTheSwitch2(Union{ .B = -8 });
        }
        fn doTheSwitch1(u: Union) !void {
            switch (u) {
                .A, .C => |e| {
                    comptime assert(@TypeOf(e) == usize);
                    try expect(e == 8);
                },
                .B => |e| {
                    _ = e;
                    return error.TestFailed;
                },
            }
        }
        fn doTheSwitch2(u: Union) !void {
            switch (u) {
                .A, .C => |e| {
                    _ = e;
                    return error.TestFailed;
                },
                .B => |e| {
                    comptime assert(@TypeOf(e) == isize);
                    try expect(e == -8);
                },
            }
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "switch prong pointer capture alignment" {
    const U = union(enum) {
        a: u8 align(8),
        b: u8 align(4),
        c: u8,
    };

    const S = struct {
        fn doTheTest() !void {
            const u = U{ .a = 1 };
            switch (u) {
                .a => |*a| comptime assert(@TypeOf(a) == *align(8) const u8),
                .b, .c => |*p| {
                    _ = p;
                    return error.TestFailed;
                },
            }

            switch (u) {
                .a, .b => |*p| comptime assert(@TypeOf(p) == *align(4) const u8),
                .c => |*p| {
                    _ = p;
                    return error.TestFailed;
                },
            }

            switch (u) {
                .a, .c => |*p| comptime assert(@TypeOf(p) == *align(1) const u8),
                .b => |*p| {
                    _ = p;
                    return error.TestFailed;
                },
            }
        }

        fn doTheTest2() !void {
            const un1 = U{ .b = 1 };
            switch (un1) {
                .b => |*b| comptime assert(@TypeOf(b) == *align(4) const u8),
                .a, .c => |*p| {
                    _ = p;
                    return error.TestFailed;
                },
            }

            const un2 = U{ .c = 1 };
            switch (un2) {
                .c => |*c| comptime assert(@TypeOf(c) == *const u8),
                .a, .b => |*p| {
                    _ = p;
                    return error.TestFailed;
                },
            }
        }
    };

    try S.doTheTest();
    try comptime S.doTheTest();

    try S.doTheTest2();
    try comptime S.doTheTest2();
}

test "switch on pointer type" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_llvm) return error.SkipZigTest; // https://github.com/llvm/llvm-project/issues/176634

    const S = struct {
        const X = struct {
            field: u32,
        };

        const P1 = @as(*X, @ptrFromInt(0x400));
        const P2 = @as(*X, @ptrFromInt(0x800));
        const P3 = @as(*X, @ptrFromInt(0xC00));

        fn doTheTest(arg: *X) i32 {
            switch (arg) {
                P1 => return 1,
                P2 => return 2,
                else => return 3,
            }
        }
    };

    try expect(1 == S.doTheTest(S.P1));
    try expect(2 == S.doTheTest(S.P2));
    try expect(3 == S.doTheTest(S.P3));
    comptime assert(1 == S.doTheTest(S.P1));
    comptime assert(2 == S.doTheTest(S.P2));
    comptime assert(3 == S.doTheTest(S.P3));
}

test "switch on error set with single else" {
    const S = struct {
        fn doTheTest() !void {
            var some: error{Foo} = error.Foo;
            _ = &some;
            try expect(switch (some) {
                else => blk: {
                    break :blk true;
                },
            });
        }
    };

    try S.doTheTest();
    try comptime S.doTheTest();
}

test "switch capture copies its payload" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const S = struct {
        fn doTheTest() !void {
            var tmp: union(enum) {
                A: u8,
                B: u32,
            } = .{ .A = 42 };
            switch (tmp) {
                .A => |value| {
                    // Modify the original union
                    tmp = .{ .B = 0x10101010 };
                    try expectEqual(@as(u8, 42), value);
                },
                else => unreachable,
            }
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "capture of integer forwards the switch condition directly" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const S = struct {
        fn foo(x: u8) !void {
            switch (x) {
                40...45 => |capture| {
                    try expect(capture == 42);
                },
                else => |capture| {
                    try expect(capture == 100);
                },
            }
        }
    };
    try S.foo(42);
    try S.foo(100);
    try comptime S.foo(42);
    try comptime S.foo(100);
}

test "enum value without tag name used as switch item" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const E = enum(u32) {
        a = 1,
        b = 2,
        _,
    };
    var e: E = @fromBackingInt(@intCast(0));
    _ = &e;
    switch (e) {
        @as(E, @fromBackingInt(@intCast(0))) => {},
        .a => return error.TestFailed,
        .b => return error.TestFailed,
        _ => return error.TestFailed,
    }
}

test "switch item sizeof" {
    const S = struct {
        fn doTheTest() !void {
            var a: usize = 0;
            _ = &a;
            switch (a) {
                @sizeOf(struct {}) => {},
                else => return error.TestFailed,
            }
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "comptime inline switch" {
    const U = union(enum) { a: type, b: type };
    const value = comptime blk: {
        var u: U = .{ .a = u32 };
        _ = &u;
        break :blk switch (u) {
            inline .a, .b => |v| v,
        };
    };

    try expectEqual(u32, value);
}

test "switch capture peer type resolution" {
    const U = union(enum) {
        a: u32,
        b: u64,
        fn innerVal(u: @This()) u64 {
            switch (u) {
                .a, .b => |x| return x,
            }
        }
    };

    try expectEqual(@as(u64, 100), U.innerVal(.{ .a = 100 }));
    try expectEqual(@as(u64, 200), U.innerVal(.{ .b = 200 }));
}

test "switch capture peer type resolution for in-memory coercible payloads" {
    const T1 = c_int;
    const t1_info = @typeInfo(T1).int;
    const T2 = @Int(t1_info.signedness, t1_info.bits);

    comptime assert(T1 != T2);

    const U = union(enum) {
        a: T1,
        b: T2,
        fn innerVal(u: @This()) c_int {
            switch (u) {
                .a, .b => |x| return x,
            }
        }
    };

    try expectEqual(@as(c_int, 100), U.innerVal(.{ .a = 100 }));
    try expectEqual(@as(c_int, 200), U.innerVal(.{ .b = 200 }));
}

test "switch pointer capture peer type resolution" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const T1 = c_int;
    const t1_info = @typeInfo(T1).int;
    const T2 = @Int(t1_info.signedness, t1_info.bits);

    comptime assert(T1 != T2);

    const U = union(enum) {
        a: T1,
        b: T2,
        fn innerVal(u: *@This()) *c_int {
            switch (u.*) {
                .a, .b => |*ptr| return ptr,
            }
        }
    };

    var ua: U = .{ .a = 100 };
    var ub: U = .{ .b = 200 };

    ua.innerVal().* = 111;
    ub.innerVal().* = 222;

    try expectEqual(U{ .a = 111 }, ua);
    try expectEqual(U{ .b = 222 }, ub);
}

test "inline switch range that includes the maximum value of the switched type" {
    const inputs: [3]u8 = .{ 0, 254, 255 };
    for (inputs) |input| {
        switch (input) {
            inline 254...255 => |val| try expectEqual(input, val),
            else => |val| try expectEqual(input, val),
        }
    }
}

test "nested break ignores switch conditions and breaks instead" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        fn register_to_address(ident: []const u8) !u8 {
            const reg: u8 = if (std.mem.eql(u8, ident, "zero")) 0x00 else blk: {
                break :blk switch (ident[0]) {
                    0x61 => (try std.fmt.parseInt(u8, ident[1..], 0)) + 1,
                    0x66 => (try std.fmt.parseInt(u8, ident[1..], 0)) + 1,
                    else => {
                        break :blk 0xFF;
                    },
                };
            };
            return reg;
        }
    };
    // Originally reported at https://github.com/ziglang/zig/issues/10196
    try expect(0x01 == try S.register_to_address("a0"));
}

test "peer type resolution on switch captures ignores unused payload bits" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const Foo = union(enum) {
        a: u32,
        b: u64,
    };

    var val: Foo = undefined;
    @memset(std.mem.asBytes(&val), 0xFF);

    // This is runtime-known so the following store isn't comptime-known.
    var rt: u32 = 123;
    _ = &rt;
    val = .{ .a = rt }; // will not necessarily zero remaning payload memory

    // Fields intentionally backwards here
    const x = switch (val) {
        .b, .a => |x| x,
    };

    try expect(x == 123);
}

test "switch prong captures range" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest; // TODO

    const S = struct {
        fn a(b: []u3, c: u3) void {
            switch (c) {
                0...1 => b[c] = c,
                2...3 => b[c] = c,
                4...7 => |d| b[d] = c,
            }
        }
    };

    var arr: [8]u3 = undefined;
    S.a(&arr, 5);
    try expect(arr[5] == 5);
}

test "prong with inline call to unreachable" {
    const U = union(enum) {
        void: void,
        bool: bool,

        inline fn unreach() noreturn {
            unreachable;
        }
    };
    var u: U = undefined;
    u = .{ .bool = true };
    switch (u) {
        .void => U.unreach(),
        .bool => |ok| try expect(ok),
    }
}

test "block error return trace index is reset between prongs" {
    const S = struct {
        fn returnError() error{TestFailed} {
            return error.TestFailed;
        }
    };

    var x: u1 = 0;
    _ = &x;

    const result = switch (x) {
        0 => {
            const result: anyerror!i32 = blk: {
                break :blk 1;
            };
            _ = &result;
        },
        1 => blk: {
            const err = switch (x) {
                0 => {},
                1 => S.returnError(),
            };
            break :blk err;
        },
    };
    try result;
}

test "labeled switch with break" {
    var six: u32 = undefined;
    six = 6;

    const val = s: switch (six) {
        0...4 => break :s false,
        5 => break :s false,
        6...7 => break :s true,
        else => break :s false,
    };

    try expect(val);

    // Make sure the switch is implicitly comptime!
    const comptime_val = s: switch (@as(u32, 6)) {
        0...4 => break :s false,
        5 => break :s false,
        6...7 => break :s true,
        else => break :s false,
    };

    comptime assert(comptime_val);
}

test "unlabeled break ignores switch" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const result = while (true) {
        _ = s: switch (@as(u32, 1)) {
            1 => continue :s 123,
            else => |x| break x,
        };
        comptime unreachable; // control flow never breaks from the switch
    };
    try expect(result == 123);
}

test "switch on a signed value smaller than the smallest prong value" {
    var v: i32 = undefined;
    v = -1;
    switch (v) {
        inline 0...10 => return error.TestFailed,
        else => {},
    }
}

test "switch on 8-bit mod result" {
    var x: u8 = undefined;
    x = 16;
    switch (x % 4) {
        0 => {},
        1, 2, 3 => return error.TestFailed,
        else => unreachable,
    }
}

test "switch on non-exhaustive enum" {
    const E = enum(u4) {
        a,
        b,
        c,
        _,

        fn doTheTest(e: @This()) !void {
            switch (e) {
                .a, .b => {},
                else => return error.TestFailed,
            }
            switch (e) {
                .a, .b => {},
                .c => return error.TestFailed,
                _ => return error.TestFailed,
            }
            switch (e) {
                .a, .b => {},
                .c, _ => return error.TestFailed,
            }
            switch (e) {
                .a => {},
                .b, .c, _ => return error.TestFailed,
            }
            switch (e) {
                .b => return error.TestFailed,
                else => {},
                _ => return error.TestFailed,
            }
            switch (e) {
                else => {},
                _ => return error.TestFailed,
            }
            switch (e) {
                inline else => {},
                _ => return error.TestFailed,
            }
        }
    };

    try E.doTheTest(.a);
    try comptime E.doTheTest(.a);
}

test "decl literals as switch cases" {
    const E = enum(u8) {
        bar = 3,
        _,

        const foo: @This() = @fromBackingInt(@intCast(0xa));

        fn doTheTest(e: @This()) !void {
            switch (e) {
                .bar => return error.TestFailed,
                .foo => {},
                else => return error.TestFailed,
            }
        }
    };

    try E.doTheTest(.foo);
    try comptime E.doTheTest(.foo);
}

// TODO audit after https://github.com/ziglang/zig/issues/15909 is fully decided.
// When we do that, consider adding an 'error{}' case if possible.
test "switch with uninstantiable union fields" {
    const U = union(enum) {
        ok: void,
        a: noreturn,
        b: enum {},

        fn doTheTest(u: @This()) void {
            switch (u) {
                .ok => {},
                .a => comptime unreachable,
                .b => comptime unreachable,
            }
            switch (u) {
                .ok => {},
                .a, .b => comptime unreachable,
            }
            switch (u) {
                .ok => {},
                else => comptime unreachable,
            }
            switch (u) {
                .a => comptime unreachable,
                .ok, .b => {},
            }
        }
    };

    U.doTheTest(.ok);
    comptime U.doTheTest(.ok);
}

test "switch with tag capture" {
    const U = union(enum) {
        a,
        b: i32,
        c: u8,
        d: i32,
        e: noreturn,

        fn doTheTest() !void {
            try doTheSwitch(.a);
            try doTheSwitch(.{ .b = 123 });
            try doTheSwitch(.{ .c = 0xFF });
        }
        fn doTheSwitch(u: @This()) !void {
            switch (u) {
                .a => |nothing, tag| {
                    comptime assert(nothing == {});
                    comptime assert(tag == .a);
                    try expect(@backingInt(tag) == @backingInt(@This().a));
                },
                .b, .d => |_, tag| {
                    try expect(tag == .b or tag == .d);
                },
                .e => |payload, tag| {
                    _ = &payload;
                    _ = &tag;
                    comptime unreachable;
                },
                else => |un, tag| {
                    try expect(tag == .c);
                    try expect(un == .c);
                    try expect(un.c == 0xFF);
                },
            }
            switch (u) {
                inline .a, .b, .c => |payload, tag| {
                    if (@TypeOf(payload) == void) comptime assert(tag == .a);
                    if (@TypeOf(payload) == i32) comptime assert(tag == .b);
                    if (@TypeOf(payload) == u8) comptime assert(tag == .c);
                },
                inline else => |payload, tag| {
                    if (@TypeOf(payload) == i32) comptime assert(tag == .d);
                    comptime assert(tag != .e);
                },
            }
        }
    };

    try U.doTheTest();
    try comptime U.doTheTest();
}

test "switch with complex item expressions" {
    const S = struct {
        fn doTheTest() !void {
            try doTheSwitch(2000, 20);
            try doTheSwitch(2000, 10);
            try doTheSwitch(2000, 5);

            try doTheOtherSwitch(@fromBackingInt(@intCast(123)));
            try doTheOtherSwitch(@fromBackingInt(@intCast(456)));
        }
        fn doTheSwitch(x: u32, comptime factor: u32) !void {
            const ok = switch (x) {
                num(factor) => true,
                typedNum(u32, factor) => true,
                blk: {
                    var val = 400;
                    val *= factor;
                    break :blk val;
                } => true,
                else => false,
            };
            try expect(ok);
        }
        fn num(factor: u32) u32 {
            return 100 * factor;
        }
        fn typedNum(comptime T: type, factor: T) T {
            return 200 * factor;
        }

        const E = enum(u32) { _ };
        fn doTheOtherSwitch(e: E) !void {
            const ok = switch (e) {
                @fromBackingInt(@intCast(123)) => true,
                @fromBackingInt(@intCast(456)) => true,
                else => false,
            };
            try expect(ok);
        }
    };

    try S.doTheTest();
    try comptime S.doTheTest();
}

test "switch evaluation order" {
    const eu: anyerror!u32 = 0;
    _ = eu catch |err| switch (err) {
        if (true) comptime unreachable => unreachable,
        else => unreachable,
    };
}

test "switch resolves lazy values correctly" {
    const S = extern struct {
        a: u16,
        b: i16,
    };
    switch (@sizeOf(S)) {
        4 => {},
        else => comptime unreachable,
    }
}

test "single-item prong in switch on enum has comptime-known capture" {
    const E = enum {
        a,
        b,
        c,
        fn doTheTest(e: @This()) !void {
            switch (e) {
                .a => |tag| comptime assert(tag == .a),
                .b => return error.TestFailed,
                .c => return error.TestFailed,
            }
        }
    };
    try E.doTheTest(.a);
    try comptime E.doTheTest(.a);
}

test "single range switch prong capture" {
    const S = struct {
        fn doTheTest(x: u8) !void {
            switch (x) {
                1...5 => |val| {
                    try expect(val == 2);
                },
                else => return error.TestFailed,
            }
            switch (x) {
                1...5, 6 => |val| {
                    try expect(val == 2);
                },
                else => return error.TestFailed,
            }
        }
    };
    try S.doTheTest(2);
    try comptime S.doTheTest(2);
}

test "switch on packed struct" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const P = packed struct {
        a: u1,
        b: u1,

        fn doTheTest(p: @This()) !void {
            switch (p) {
                .{ .a = 0, .b = 1 } => {},
                else => return error.TestFailed,
            }

            switch (p) {
                .{ .a = 0, .b = 1 } => {},
                .{ .a = 0, .b = 0 },
                .{ .a = 1, .b = 0 },
                .{ .a = 1, .b = 1 },
                => return error.TestFailed,
            }

            switch (p) {
                inline else => |val| {
                    if (val != @This(){ .a = 0, .b = 1 }) return error.TestFailed;
                },
            }
        }
    };
    try P.doTheTest(.{ .a = 0, .b = 1 });
    try comptime P.doTheTest(.{ .a = 0, .b = 1 });
}

test "switch on packed union" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const P = packed union(u2) {
        a: u2,
        b: i2,
        c: packed struct(u2) { x: u1, y: i1 },

        fn doTheTest(p: @This()) !void {
            switch (p) {
                .{ .a = 1 } => {},
                else => return error.TestFailed,
            }

            switch (p) {
                .{ .a = 1 } => {},
                .{ .a = 0 },
                .{ .a = 2 },
                .{ .a = 3 },
                => return error.TestFailed,
            }

            switch (p) {
                .{ .a = 1 } => {},
                .{ .a = 0 },
                .{ .b = -2 },
                .{ .b = -1 },
                => return error.TestFailed,
            }

            switch (p) {
                .{ .c = .{ .x = 1, .y = 0 } } => {},
                .{ .b = 0 },
                .{ .a = 2 },
                .{ .c = .{ .x = 1, .y = -1 } },
                => return error.TestFailed,
            }

            switch (p) {
                inline else => |val| {
                    if (val != @This(){ .c = .{ .x = 1, .y = 0 } }) return error.TestFailed;
                },
            }
        }
    };
    try P.doTheTest(.{ .a = 1 });
    try comptime P.doTheTest(.{ .a = 1 });
}

test "switch on nested packed containers" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const P = packed struct {
        iu: u17,
        is: i31,
        b: bool,
        e: enum(u5) { a = 5, b = 3, c = 12 },
        un: packed union {
            a: i9,
            b: u9,
            c: packed struct(u9) { a: i5, b: u4 },
        },
        p: packed struct(u9) { a: u3, b: u6 },

        fn doTheTest(p: @This()) !void {
            switch (p) {
                .{
                    .iu = 72,
                    .is = 124,
                    .b = false,
                    .e = .c,
                    .un = .{ .b = 13 },
                    .p = .{ .a = 0, .b = 12 },
                } => return error.TestFailed,
                .{
                    .iu = 129,
                    .is = -162784612,
                    .b = true,
                    .e = .a,
                    .un = .{ .c = .{ .a = -3, .b = 9 } },
                    .p = .{ .a = 2, .b = 17 },
                } => {},
                else => return error.TestFailed,
            }
        }
    };
    try P.doTheTest(.{
        .iu = 129,
        .is = -162784612,
        .b = true,
        .e = .a,
        .un = .{ .c = .{ .a = -3, .b = 9 } },
        .p = .{ .a = 2, .b = 17 },
    });
    try comptime P.doTheTest(.{
        .iu = 129,
        .is = -162784612,
        .b = true,
        .e = .a,
        .un = .{ .c = .{ .a = -3, .b = 9 } },
        .p = .{ .a = 2, .b = 17 },
    });
}

test "switch on large types" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        fn doTheTest(a: u128, b: i500) !void {
            switch (a) {
                0x0,
                0x3...0xFFFF_FFFF_FFFF_FFFF_FFFF_ABCD,
                0xFFFF_FFFF_FFFF_FFFF_FFFF_EF00,
                => return error.TestFailed,
                0xFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_0000...0xFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFF0,
                => |val| {
                    try expect(val == 0xFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_1234);
                },
                else => return error.TestFailed,
            }
            switch (b) {
                0xFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_0000...0xFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_1234,
                => return error.TestFailed,
                0xFFFF_1234,
                0xFFFF_FFFF_FFFF_FFFF_FFFF_0123...0xFFFF_FFFF_FFFF_FFFF_FFFF_4567,
                => |val| {
                    try expect(val == 0xFFFF_1234);
                },
                else => return error.TestFailed,
            }
        }
    };
    try S.doTheTest(0xFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_1234, 0xFFFF_1234);
    try comptime S.doTheTest(0xFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_1234, 0xFFFF_1234);
}

test "error captures narrow error sets" {
    const S = struct {
        fn doTheTest(err: error{ A, B, C, D }) !void {
            switch (err) {
                error.A, error.B => |e| comptime assert(@TypeOf(e) == error{ A, B }),
                else => |e| comptime assert(@TypeOf(e) == error{ C, D }),
            }
            switch (err) {
                inline error.A, error.B => |e| comptime {
                    if (e == error.A)
                        assert(@TypeOf(e) == error{A})
                    else if (e == error.B)
                        assert(@TypeOf(e) == error{B})
                    else
                        unreachable;
                },
                inline else => |e| comptime {
                    if (e == error.C)
                        assert(@TypeOf(e) == error{C})
                    else if (e == error.D)
                        assert(@TypeOf(e) == error{D})
                    else
                        unreachable;
                },
            }
        }
    };

    try S.doTheTest(error.B);
    try comptime S.doTheTest(error.B);
    try comptime S.doTheTest(error.C);
}

test "repeated switch analysis overrides previous analysis results" {
    // This tests an implementation detail where semantic analysis of switch
    // statements uses the switch inst itself to store capture values and result
    // type information while analyzing (parts of) that switch inst.
    // If that inst has already been assigned a result by a previous analysis
    // that result needs to be overwritten.

    comptime {
        const x: u32 = 123;
        for (0..2) |_| _ = switch (x) {
            123 => |capture| capture,
            else => unreachable,
        };
    }
    comptime {
        const x: union(enum) { a, b, c } = .a;
        for (0..2) |_| _ = switch (x) {
            .a => |_, tag| tag,
            else => unreachable,
        };
    }
    comptime {
        const x: enum { a, b, c } = .a;
        for (0..2) |_| _ = label: switch (x) {
            .a => continue :label .b,
            else => 123,
        };
    }
    comptime {
        const x: anyerror!void = error.MyError;
        for (0..2) |_| _ = x catch |err| switch (err) {
            error.MyError => {},
            else => unreachable,
        };
    }
}

test "union field pointer capture preserves alignment in inline prong" {
    const U = union(enum) {
        a: u32,
        b: u32,
        fn doTheTest(u: *align(1) const @This()) !void {
            switch (u.*) {
                inline .a, .b => |*a_ptr| {
                    comptime assert(@TypeOf(a_ptr) == *align(1) const u32);
                    try expect(a_ptr.* == 123);
                },
            }
        }
    };
    try U.doTheTest(&.{ .a = 123 });
    try U.doTheTest(&.{ .b = 123 });
    try comptime U.doTheTest(&.{ .a = 123 });
    try comptime U.doTheTest(&.{ .b = 123 });
}

test "switch on runtime values with many ranges" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        noinline fn classify(value: u8) u8 {
            return switch (value) {
                0...0x1f => 0,
                0x20...('"' - 1), ('"' + 1)...('\\' - 1), ('\\' + 1)...0x7f => 1,
                '"' => 2,
                '\\' => 3,
                0x80...0xff => 4,
            };
        }
        noinline fn signedRange(value: i64) u8 {
            return switch (value) {
                -900...-800, -400...-350, 1000...1100 => 1,
                else => 0,
            };
        }
    };
    var input: u8 = 0;
    const ptr: *volatile u8 = &input;
    for (0..256) |index| {
        ptr.* = @intCast(index);
        const value = ptr.*;
        const expected: u8 = if (value < 0x20) 0 else if (value == '"') 2 else if (value == '\\') 3 else if (value < 0x80) 1 else 4;
        try expect(S.classify(value) == expected);
    }
    var signed: i64 = 0;
    const signed_ptr: *volatile i64 = &signed;
    for ([_]i64{ -901, -900, -850, -800, -799, -401, -400, -375, -350, -349, 999, 1000, 1050, 1100, 1101 }) |value| {
        signed_ptr.* = value;
        const expected: u8 = @intFromBool((value >= -900 and value <= -800) or
            (value >= -400 and value <= -350) or (value >= 1000 and value <= 1100));
        try expect(S.signedRange(signed_ptr.*) == expected);
    }
}

fn denseSwitch(comptime T: type, comptime base: comptime_int, value: T) u8 {
    return switch (value) {
        base + 0 => 1,
        base + 1, base + 3 => 2,
        base + 2 => 3,
        base + 5...base + 9 => 4,
        base + 4, base + 11 => 5,
        base + 13...base + 15, base + 17 => 6,
        base + 20 => 7,
        else => 0,
    };
}

fn denseReference(offset: i128) u8 {
    return switch (offset) {
        0 => 1,
        1, 3 => 2,
        2 => 3,
        5...9 => 4,
        4, 11 => 5,
        13...15, 17 => 6,
        20 => 7,
        else => 0,
    };
}

fn expectDenseSwitch(comptime T: type, comptime base: comptime_int) !void {
    const S = struct {
        noinline fn classify(value: T) u8 {
            return denseSwitch(T, base, value);
        }
    };
    var offset: i128 = -40;
    while (offset <= 40) : (offset += 1) {
        const wide = base + offset;
        if (wide < minInt(T) or wide > maxInt(T)) continue;
        var value: T = @intCast(wide);
        _ = &value;
        try expect(S.classify(value) == denseReference(offset));
    }
    for ([_]i128{ minInt(T), maxInt(T), 0 }) |wide| {
        var value: T = @intCast(wide);
        _ = &value;
        try expect(S.classify(value) == denseReference(wide - base));
    }
}

test "switch on runtime values with dense cases of various integer types" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    try expectDenseSwitch(u8, 0);
    try expectDenseSwitch(u8, 235);
    try expectDenseSwitch(i8, -10);
    try expectDenseSwitch(i8, -128);
    try expectDenseSwitch(i8, 107);
    try expectDenseSwitch(u7, 3);
    try expectDenseSwitch(u16, 1000);
    try expectDenseSwitch(i16, -20000);
    try expectDenseSwitch(u32, 0xffff_ff00);
    try expectDenseSwitch(i32, -5);
    try expectDenseSwitch(i32, 0x7fff_f000);
    try expectDenseSwitch(u33, 0x1_0000_0000);
    try expectDenseSwitch(u64, 1 << 40);
    try expectDenseSwitch(u64, maxInt(u64) - 20);
    try expectDenseSwitch(i64, minInt(i64));
    try expectDenseSwitch(i64, -10);
    try expectDenseSwitch(u100, 5);
    try expectDenseSwitch(i100, -3);
}

test "switch on runtime values with sparse cases" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        noinline fn sparse(value: u32) u8 {
            return switch (value) {
                0 => 1,
                1000 => 2,
                70000, 70002 => 3,
                1 << 30 => 4,
                0xffff_fffe...0xffff_ffff => 5,
                else => 0,
            };
        }
        noinline fn signedSparse(value: i64) u8 {
            return switch (value) {
                minInt(i64) => 1,
                -1_000_000 => 2,
                -1 => 3,
                0...3 => 4,
                1 << 50 => 5,
                maxInt(i64) => 6,
                else => 0,
            };
        }
    };
    for ([_]u32{ 0, 1, 999, 1000, 1001, 69999, 70000, 70001, 70002, 1 << 30, (1 << 30) + 1, 0xffff_fffd, 0xffff_fffe, 0xffff_ffff }) |value| {
        var v = value;
        _ = &v;
        const expected: u8 = switch (value) {
            0 => 1,
            1000 => 2,
            70000, 70002 => 3,
            1 << 30 => 4,
            0xffff_fffe, 0xffff_ffff => 5,
            else => 0,
        };
        try expect(S.sparse(v) == expected);
    }
    for ([_]i64{ minInt(i64), minInt(i64) + 1, -1_000_001, -1_000_000, -2, -1, 0, 3, 4, 1 << 50, maxInt(i64) - 1, maxInt(i64) }) |value| {
        var v = value;
        _ = &v;
        const expected: u8 = if (value == minInt(i64)) 1 else if (value == -1_000_000) 2 else if (value == -1) 3 else if (value >= 0 and value <= 3) 4 else if (value == 1 << 50) 5 else if (value == maxInt(i64)) 6 else 0;
        try expect(S.signedSparse(v) == expected);
    }
}

test "switch without else prong covering every value" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const E = enum { a, b, c, d, e, f, g, h, i, j };
    const S = struct {
        noinline fn small(value: u3) u8 {
            return switch (value) {
                0 => 10,
                1, 2 => 20,
                3 => 30,
                4...6 => 40,
                7 => 50,
            };
        }
        noinline fn full(value: u8) u8 {
            return switch (value) {
                0...9 => 1,
                10, 12, 14 => 2,
                11, 13 => 3,
                15...200 => 4,
                201...254 => 5,
                255 => 6,
            };
        }
        noinline fn onEnum(value: E) u8 {
            return switch (value) {
                .a, .j => 1,
                .b => 2,
                .c, .d => 3,
                .e => 4,
                .f, .g, .h => 5,
                .i => 6,
            };
        }
        noinline fn onEnumElse(value: E) u8 {
            return switch (value) {
                .b => 2,
                .c, .d => 3,
                .e => 4,
                .h => 5,
                else => 9,
            };
        }
    };
    for (0..8) |index| {
        var value: u3 = @intCast(index);
        _ = &value;
        try expect(S.small(value) == ([_]u8{ 10, 20, 20, 30, 40, 40, 40, 50 })[index]);
    }
    for (0..256) |index| {
        var value: u8 = @intCast(index);
        _ = &value;
        const expected: u8 = if (index <= 9) 1 else if (index == 10 or index == 12 or index == 14) 2 else if (index == 11 or index == 13) 3 else if (index <= 200) 4 else if (index <= 254) 5 else 6;
        try expect(S.full(value) == expected);
    }
    const expected_enum = [_]u8{ 1, 2, 3, 3, 4, 5, 5, 5, 6, 1 };
    const expected_enum_else = [_]u8{ 9, 2, 3, 3, 4, 9, 9, 5, 9, 9 };
    for (0..10) |index| {
        var value: E = @fromBackingInt(@as(u4, @intCast(index)));
        _ = &value;
        try expect(S.onEnum(value) == expected_enum[index]);
        try expect(S.onEnumElse(value) == expected_enum_else[index]);
    }
}

test "switch on runtime values with many inline cases" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        noinline fn many(value: u16) u32 {
            return switch (value) {
                inline 0...299 => |c| c * 3 + 1,
                inline 1000...1099 => |c| c ^ 0x55,
                else => 0,
            };
        }
    };
    var value: u16 = 0;
    while (value < 1200) : (value += 1) {
        const expected: u32 = if (value < 300) @as(u32, value) * 3 + 1 else if (value >= 1000 and value < 1100) value ^ 0x55 else 0;
        try expect(S.many(value) == expected);
    }
}

test "dense switch with values live across the prongs" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        noinline fn mix(selector: u8, a: u64, b: u64, c: u32, d: u16) u64 {
            var x = a *% 3;
            var y = b +% c;
            const z = d;
            switch (selector) {
                'a' => x +%= y,
                'b' => y = x ^ z,
                'c', 'e' => {
                    x = y;
                    y = z;
                },
                'd' => x = @as(u64, c) << 3,
                'f'...'h' => |s| y +%= s,
                'k' => return x -% y,
                else => {},
            }
            return x *% 7 +% y *% 11 +% z;
        }
        fn reference(selector: u8, a: u64, b: u64, c: u32, d: u16) u64 {
            var x = a *% 3;
            var y = b +% c;
            const z = d;
            if (selector == 'a') {
                x +%= y;
            } else if (selector == 'b') {
                y = x ^ z;
            } else if (selector == 'c' or selector == 'e') {
                x = y;
                y = z;
            } else if (selector == 'd') {
                x = @as(u64, c) << 3;
            } else if (selector >= 'f' and selector <= 'h') {
                y +%= selector;
            } else if (selector == 'k') {
                return x -% y;
            }
            return x *% 7 +% y *% 11 +% z;
        }
    };
    var selector: u8 = 'Z';
    while (selector <= 'm') : (selector += 1) {
        try expect(S.mix(selector, 0x1234_5678_9abc, 77, 0xdead_beef, 0x4321) ==
            S.reference(selector, 0x1234_5678_9abc, 77, 0xdead_beef, 0x4321));
    }
}

test "dense switch else prong" {
    const S = struct {
        const E = enum {
            e1,
            e7,
            e9,
            e11,
            e13,
        };

        const R = struct {
            odd: bool,
            slices: [11][]const u32,
        };

        noinline fn make(e: E, x: []const u32) R {
            const s0 = x[0..1];
            const s1 = x[0..1];
            const s2 = x[0..1];
            const s3 = x[0..1];
            const s4 = x[0..1];
            const s5 = x[0..1];
            const s6 = x[0..1];
            const s7 = x[0..1];
            const s8 = x[0..1];
            const s9 = x[0..1];
            const s10 = x[0..1];
            return .{
                .odd = switch (e) {
                    .e7, .e9, .e11, .e13 => true,
                    else => false,
                },
                .slices = .{ s0, s1, s2, s3, s4, s5, s6, s7, s8, s9, s10 },
            };
        }
    };

    const x: [1]u32 = undefined;
    _ = S.make(.e1, &x);
}

test "dense switch" {
    if (builtin.zig_backend == .stage2_aarch64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        fn unsigned(comptime T: type, x: T) u8 {
            return switch (x) {
                0 => 0,
                1 => 1,
                2 => 2,
                3 => 3,
                else => 4,
            };
        }

        fn signed(comptime T: type, x: T) u8 {
            return switch (x) {
                -2 => 0,
                -1 => 1,
                0 => 2,
                1 => 3,
                else => 4,
            };
        }

        fn doTheTest() !void {
            try expect(unsigned(u32, 0) == 0);
            try expect(unsigned(u32, 1) == 1);
            try expect(unsigned(u32, 2) == 2);
            try expect(unsigned(u32, 3) == 3);
            try expect(unsigned(u32, maxInt(u32)) == 4);
            try expect(unsigned(u32, (1 << 16) + 1) == 4);

            try expect(signed(i32, -2) == 0);
            try expect(signed(i32, -1) == 1);
            try expect(signed(i32, 0) == 2);
            try expect(signed(i32, 1) == 3);
            try expect(signed(i32, minInt(i32)) == 4);
            try expect(signed(i32, -(1 << 16) - 2) == 4);
            try expect(signed(i32, (1 << 16) + 1) == 4);

            try expect(unsigned(u64, 0) == 0);
            try expect(unsigned(u64, 1) == 1);
            try expect(unsigned(u64, 2) == 2);
            try expect(unsigned(u64, 3) == 3);
            try expect(unsigned(u64, maxInt(u64)) == 4);
            try expect(unsigned(u64, (1 << 32) + 1) == 4);

            try expect(signed(i64, -2) == 0);
            try expect(signed(i64, -1) == 1);
            try expect(signed(i64, 0) == 2);
            try expect(signed(i64, 1) == 3);
            try expect(signed(i64, minInt(i64)) == 4);
            try expect(signed(i64, -(1 << 32) - 2) == 4);
            try expect(signed(i64, (1 << 32) + 1) == 4);

            inline for (.{ u65, u129 }) |T| {
                try expect(unsigned(T, 0) == 0);
                try expect(unsigned(T, 1) == 1);
                try expect(unsigned(T, 2) == 2);
                try expect(unsigned(T, 3) == 3);
                try expect(unsigned(T, 4) == 4);
                try expect(unsigned(T, maxInt(T)) == 4);
                try expect(unsigned(T, (1 << 64) + 1) == 4);
            }

            inline for (.{ i65, i129 }) |T| {
                try expect(signed(T, -2) == 0);
                try expect(signed(T, -1) == 1);
                try expect(signed(T, 0) == 2);
                try expect(signed(T, 1) == 3);
                try expect(signed(T, 2) == 4);
                try expect(signed(T, minInt(T)) == 4);
                try expect(signed(T, -(1 << 63) - 2) == 4);
                try expect(signed(T, (1 << 63) + 1) == 4);
            }

            try expect(unsigned(u128, 0) == 0);
            try expect(unsigned(u128, 1) == 1);
            try expect(unsigned(u128, 2) == 2);
            try expect(unsigned(u128, 3) == 3);
            try expect(unsigned(u128, maxInt(u128)) == 4);
            try expect(unsigned(u128, (1 << 64) + 1) == 4);

            try expect(signed(i128, -2) == 0);
            try expect(signed(i128, -1) == 1);
            try expect(signed(i128, 0) == 2);
            try expect(signed(i128, 1) == 3);
            try expect(signed(i128, minInt(i128)) == 4);
            try expect(signed(i128, -(1 << 64) - 2) == 4);
            try expect(signed(i128, (1 << 64) + 1) == 4);

            try expect(unsigned(u999, 0) == 0);
            try expect(unsigned(u999, 1) == 1);
            try expect(unsigned(u999, 2) == 2);
            try expect(unsigned(u999, 3) == 3);
            try expect(unsigned(u999, maxInt(u999)) == 4);
            try expect(unsigned(u999, (1 << 499) + 1) == 4);

            try expect(signed(i999, -2) == 0);
            try expect(signed(i999, -1) == 1);
            try expect(signed(i999, 0) == 2);
            try expect(signed(i999, 1) == 3);
            try expect(signed(i999, minInt(i999)) == 4);
            try expect(signed(i999, -(1 << 499) - 2) == 4);
            try expect(signed(i999, (1 << 499) + 1) == 4);
        }
    };

    try S.doTheTest();
    try comptime S.doTheTest();
}

test "dense switch on 8-bit mod result with else" {
    if (builtin.cpu.arch.isSpirv() and builtin.zig_backend == .stage2_llvm) return error.SkipZigTest;

    const S = struct {
        noinline fn f(x: u8) u32 {
            return switch (x % 6) {
                0 => 10,
                1 => 20,
                2 => 30,
                3 => 40,
                4 => 50,
                else => 60,
            };
        }
    };

    for (0..256) |x| {
        try expectEqual(@as(u32, @intCast((x % 6 + 1) * 10)), S.f(@intCast(x)));
    }
}

fn expectRangeSwitch(comptime T: type) !void {
    const S = struct {
        const min = minInt(T);
        const max = maxInt(T);
        /// Ranges at both limits of the type, and single items between them.
        noinline fn limits(value: T) u8 {
            return switch (value) {
                min...min + 1 => 1,
                min + 2 => 2,
                max - 2 => 3,
                max - 1...max => 4,
                else => 5,
            };
        }
        noinline fn onlyRange(value: T) u8 {
            return switch (value) {
                min + 1...max - 1 => 1,
                else => 2,
            };
        }
        noinline fn wholeRange(value: T) u8 {
            return switch (value) {
                min...max => 1,
            };
        }
        /// Each value goes on with the next one, up to the last.
        noinline fn steps(first: T) u32 {
            var count: u32 = 0;
            return state: switch (first) {
                min => {
                    count += 1000;
                    continue :state min + 1;
                },
                min + 1...min + 2 => |value| {
                    count += 100;
                    continue :state value + 1;
                },
                max - 3...max - 1 => |value| {
                    count += 10;
                    continue :state value + 1;
                },
                max => count,
                else => |value| {
                    count += 1;
                    continue :state value + 1;
                },
            };
        }
    };
    const bits = @typeInfo(T).int.bits;
    const count = if (bits <= 10) 1 << bits else 1024;
    var i: i128 = 0;
    while (i < count) : (i += 1) {
        // All values, or those next to the limits.
        const wide: i128 = if (i < count / 2) @as(i128, S.min) + i else @as(i128, S.max) - (count - 1 - i);
        var value: T = @intCast(wide);
        _ = &value;
        const from_min = wide - S.min;
        const to_max = S.max - wide;
        try expect(S.limits(value) == @as(u8, if (from_min < 2) 1 else if (from_min == 2) 2 else if (to_max == 2) 3 else if (to_max < 2) 4 else 5));
        try expect(S.onlyRange(value) == @as(u8, if (from_min >= 1 and to_max >= 1) 1 else 2));
        try expect(S.wholeRange(value) == 1);
        if (bits > 10 and to_max > 1000) continue;
        var expected: u32 = 0;
        var step = wide;
        while (step != S.max) : (step += 1) {
            expected += if (step == S.min) 1000 else if (step - S.min <= 2) 100 else if (S.max - step <= 3) 10 else 1;
        }
        try expect(S.steps(value) == expected);
    }
}

test "switch with ranges at the limits of the type" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    try expectRangeSwitch(u3);
    try expectRangeSwitch(i3);
    try expectRangeSwitch(u4);
    try expectRangeSwitch(i5);
    try expectRangeSwitch(u6);
    try expectRangeSwitch(u7);
    try expectRangeSwitch(i7);
    try expectRangeSwitch(u8);
    try expectRangeSwitch(i8);
    try expectRangeSwitch(u9);
    try expectRangeSwitch(i10);
    try expectRangeSwitch(u11);
    try expectRangeSwitch(i16);
    try expectRangeSwitch(u33);
    try expectRangeSwitch(i64);
    try expectRangeSwitch(u64);
    try expectRangeSwitch(i65);
}

test "switch with a range on one and two bits" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        noinline fn one(value: u1) u8 {
            return switch (value) {
                0...1 => |v| 3 + @as(u8, v),
            };
        }
        noinline fn two(value: i2) u8 {
            return switch (value) {
                -2 => 1,
                -1...0 => 2,
                1 => 3,
            };
        }
    };
    for (0..2) |index| {
        var value: u1 = @intCast(index);
        _ = &value;
        try expect(S.one(value) == 3 + index);
    }
    for ([_]i2{ -2, -1, 0, 1 }, [_]u8{ 1, 2, 2, 3 }) |item, expected| {
        var value = item;
        _ = &value;
        try expect(S.two(value) == expected);
    }
}

test "switch on the result of an operation on a wide integer" {
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest; // TODO

    const S = struct {
        noinline fn few(comptime T: type, x: T, mask: T) u32 {
            return switch (x & mask) {
                5 => 1,
                6 => 2,
                7 => 3,
                else => 4,
            };
        }
        noinline fn many(comptime T: type, x: T, mask: T) u32 {
            return switch (x & mask) {
                3 => 1,
                4 => 2,
                5 => 3,
                6 => 4,
                7 => 5,
                9 => 6,
                else => 7,
            };
        }
        noinline fn ranges(comptime T: type, x: T, mask: T) u32 {
            return switch (x & mask) {
                0...1 => 1,
                2...5 => 2,
                6, 7 => 3,
                1000 => 4,
                8...11 => 5,
                else => 6,
            };
        }
        noinline fn usedAgain(comptime T: type, x: T, mask: T) T {
            const y = x & mask;
            const r: T = switch (y) {
                5 => 1,
                6 => ~y,
                1000 => 2,
                else => |z| z +% 3,
            };
            return r ^ y;
        }
    };
    inline for (.{ u65, i65, u96, u128, i128, u256 }) |T| {
        const few = [_]u32{ 4, 4, 4, 4, 4, 1, 2, 3, 4, 4, 4, 4, 4 };
        const many = [_]u32{ 7, 7, 7, 1, 2, 3, 4, 5, 7, 6, 7, 7, 7 };
        const ranges = [_]u32{ 1, 1, 2, 2, 2, 2, 3, 3, 5, 5, 5, 5, 6 };
        for (few, many, ranges, 0..) |a, b, c, i| {
            const x: T = @as(T, 1 << 63) + @as(T, @intCast(i));
            try expect(S.few(T, x, 15) == a);
            try expect(S.many(T, x, 15) == b);
            try expect(S.ranges(T, x, 15) == c);
            const y: T = @intCast(i);
            const r: T = switch (i) {
                5 => 1,
                6 => ~y,
                else => y + 3,
            };
            try expect(S.usedAgain(T, x, 15) == r ^ y);
        }
    }
}

/// Cases near both limits of the type and in the middle, not in order. `T` has at least 8 bits.
const Dispatch = struct {
    fn dense(comptime T: type, comptime first: T, x: T) u32 {
        return switch (x) {
            first + 9 => 9,
            first + 1 => 1,
            first => 100,
            first + 4...first + 6 => |y| 40 + @as(u32, @intCast(y - first)),
            first + 2 => 2,
            first + 7, first + 11 => 7,
            else => 0,
        };
    }
    fn denseLinear(comptime T: type, comptime first: T, x: T) u32 {
        if (x < first or x > first + 11) return 0;
        return ([_]u32{ 100, 1, 2, 0, 44, 45, 46, 7, 0, 9, 0, 7 })[@intCast(x - first)];
    }

    fn sparse(comptime T: type, x: T) u32 {
        const min = std.math.minInt(T);
        const max = std.math.maxInt(T);
        const mid = min / 2 + max / 2;
        return switch (x) {
            mid + 11 => 1,
            max => 2,
            min + 20...min + 30 => 3,
            mid => 4,
            min => 5,
            min + 3, max - 40 => 6,
            mid + 1 => 4,
            mid - 30...mid - 20 => 7,
            max - 30...max - 9 => 8,
            min + 19 => 3,
            max - 3 => {
                @branchHint(.cold);
                return 9;
            },
            mid - 1 => {
                @branchHint(.likely);
                return 10;
            },
            else => 0,
        };
    }
    fn sparseLinear(comptime T: type, x: T) u32 {
        const min = std.math.minInt(T);
        const max = std.math.maxInt(T);
        const mid = min / 2 + max / 2;
        if (x == mid + 11) return 1;
        if (x == max) return 2;
        if (x >= min + 19 and x <= min + 30) return 3;
        if (x == mid or x == mid + 1) return 4;
        if (x == min) return 5;
        if (x == min + 3 or x == max - 40) return 6;
        if (x >= mid - 30 and x <= mid - 20) return 7;
        if (x >= max - 30 and x <= max - 9) return 8;
        if (x == max - 3) return 9;
        if (x == mid - 1) return 10;
        return 0;
    }

    /// All values of a small type, and those around each case of a large one.
    fn testAll(comptime T: type) !void {
        const min = std.math.minInt(T);
        const max = std.math.maxInt(T);
        const mid = min / 2 + max / 2;
        for ([_]T{ min, mid - 60, max - 127 }) |start| for (0..128) |i| {
            const x = start + @as(T, @intCast(i));
            try expect(sparse(T, x) == sparseLinear(T, x));
            inline for (.{ min, min + 5, mid - 6, mid, max - 11 }) |first|
                try expect(dense(T, first, x) == denseLinear(T, first, x));
        };
    }
};

test "switch on integers of many sizes with many cases" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    inline for (.{ u8, i8, u11, i11, u16, i16, u17, i29, u32, i32, u33, i47, u63, u64, i64, usize, isize }) |T|
        try Dispatch.testAll(T);
}

/// The value of a case is `first + n`, and that of the likely one is `first + 2`.
const Aliases = struct {
    fn table(comptime T: type, comptime first: T, x: T) u32 {
        return switch (x) {
            first => 1,
            first + 1 => 2,
            first + 2 => {
                @branchHint(.likely);
                return 3;
            },
            first + 3 => 4,
            first + 4 => 5,
            first + 5 => 6,
            else => 0,
        };
    }
    fn search(comptime T: type, comptime first: T, x: T) u32 {
        return switch (x) {
            first => 1,
            first + 1 => 2,
            first + 2 => {
                @branchHint(.likely);
                return 3;
            },
            first + 3...first + 4 => 4,
            first + 60 => {
                @branchHint(.cold);
                return 5;
            },
            else => 0,
        };
    }
    fn few(comptime T: type, comptime first: T, x: T) u32 {
        return switch (x) {
            first => 1,
            first + 1 => 2,
            first + 2 => {
                @branchHint(.likely);
                return 3;
            },
            else => 0,
        };
    }
    fn loop(comptime T: type, comptime first: T, start: T, next: *const [2]T) u32 {
        var steps: usize = 0;
        return result: switch (start) {
            first, first + 1, first + 2 => {
                if (steps == 2) return 2;
                steps += 1;
                continue :result next[steps - 1];
            },
            first + 3 => 4,
            first + 4 => 5,
            first + 5 => 6,
            else => @intCast(steps + 10),
        };
    }

    // The operand has fewer bits than what it is made from.
    fn truncated(comptime T: type, comptime first: T, x: @Int(.unsigned, 2 * @bitSizeOf(T))) u32 {
        return switch (@as(T, @bitCast(@as(@Int(.unsigned, @bitSizeOf(T)), @truncate(x))))) {
            first => 1,
            first + 1 => 2,
            first + 2 => {
                @branchHint(.likely);
                return 3;
            },
            first + 3 => 4,
            first + 4 => 5,
            first + 5 => 6,
            else => 0,
        };
    }
    fn Packed(comptime T: type) type {
        return packed struct { a: u3, x: T, b: u7 };
    }
    fn field(comptime T: type, comptime first: T, p: *const Packed(T)) u32 {
        return switch (p.x) {
            first => 1,
            first + 1...first + 2 => 2,
            first + 3 => {
                @branchHint(.likely);
                return 4;
            },
            first + 5 => 6,
            else => 0,
        };
    }

    /// Adds each power of two to each case, which is another value with the same low bits.
    fn testAll(comptime T: type, comptime first: T) !void {
        const Unsigned = @Int(.unsigned, @bitSizeOf(T));
        for (0..6) |n| {
            const case: Unsigned = @bitCast(first + @as(T, @intCast(n)));
            try expectOperands(T, first, case);
            for (3..@bitSizeOf(T)) |bit| {
                const power = @as(Unsigned, 1) << @intCast(bit);
                try expectOperands(T, first, case +% power);
                try expectOperands(T, first, case -% power);
            }
        }
    }
    fn expectOperands(comptime T: type, comptime first: T, bits: @Int(.unsigned, @bitSizeOf(T))) !void {
        const x: T = @bitCast(bits);
        const n: u32 = if (x < first or x > first + 5) 0 else @as(u32, @intCast(x - first)) + 1;
        const search_n: u32 = if (x == first + 60) 5 else if (n == 5) 4 else if (n == 6) 0 else n;
        try expect(table(T, first, x) == n);
        try expect(search(T, first, x) == search_n);
        try expect(few(T, first, x) == if (n > 3) 0 else n);
        const last: u32 = if (n == 0) 12 else if (n <= 3) 2 else n;
        try expect(loop(T, first, first, &.{ first + 1, x }) == last);
        try expect(truncated(T, first, bits | @as(@Int(.unsigned, 2 * @bitSizeOf(T)), 0b1101) << @bitSizeOf(T)) == n);
        try expect(field(T, first, &.{ .a = 5, .x = x, .b = 0x7d }) == @as(u32, switch (n) {
            3 => 2,
            5 => 0,
            else => n,
        }));
    }
};

test "switch on integers that only have the low bits of a case" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    inline for (.{ u8, u13, u16, u31, u32, u33, u40, u63, u64 }) |T| {
        try Aliases.testAll(T, 0);
        try Aliases.testAll(T, 9);
        try Aliases.testAll(T, std.math.maxInt(T) - 60);
    }
    inline for (.{ i8, i13, i16, i32, i33, i40, i63, i64 }) |T| {
        try Aliases.testAll(T, -2);
        try Aliases.testAll(T, std.math.minInt(T));
        try Aliases.testAll(T, std.math.maxInt(T) - 60);
    }
    // `first + 60` does not fit in these.
    try expect(Aliases.truncated(u5, 3, 0b11111_00101) == 3);
    try expect(Aliases.truncated(i5, -2, 0b11111_00000) == 3);
    for (0..32) |i| {
        const x: u5 = @intCast(i);
        try expect(Aliases.table(u5, 3, x) == if (x < 3 or x > 8) 0 else @as(u32, x) - 2);
        try expect(Aliases.field(u5, 3, &.{ .a = 7, .x = x, .b = 0x7f }) == ([_]u32{ 1, 2, 2, 4, 0, 6, 0 })[@min(x -% 3, 6)]);
    }
}

test "switch on enums with many gaps between their values" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        const E = enum(i32) { a = std.math.minInt(i32), b = -70000, c = -1, d = 0, e = 5, f = 900, g = 70000, h = std.math.maxInt(i32) };
        const Open = enum(u32) { a = 7, b = 100, c = 3000, d = 0x7fff_ffff, e = 0x8000_0000, f = 0xffff_ffff, _ };
        const U = union(E) { a: u8, b: u16, c, d: u32, e, f: u8, g, h: u64 };

        fn exhaustive(e: E) u32 {
            return switch (e) {
                .h => 8,
                .a => 1,
                .c => 3,
                .b => 2,
                .g => 7,
                .d => 4,
                .f => 6,
                .e => 5,
            };
        }
        fn open(e: Open) u32 {
            return switch (e) {
                .f => 6,
                .a => 1,
                .c => 3,
                .b => 2,
                .d => 4,
                .e => 5,
                _ => |other| @intCast(@backingInt(other) % 1000),
            };
        }
        fn payload(u: *const U) u64 {
            return switch (u.*) {
                .h => |x| x,
                inline .a, .b, .d, .f => |x| x + 1,
                .c => 30,
                .e, .g => 50,
            };
        }
    };
    for ([_]S.E{ .a, .b, .c, .d, .e, .f, .g, .h }, 1..) |e, i| try expect(S.exhaustive(e) == i);
    for ([_]S.Open{ .a, .b, .c, .d, .e, .f }, 1..) |e, i| try expect(S.open(e) == i);
    for ([_]u32{ 0, 6, 8, 99, 101, 2999, 3001, 0x7fff_fffe, 0x8000_0001, 0xffff_fffe }) |i|
        try expect(S.open(@fromBackingInt(i)) == i % 1000);
    const unions = [_]S.U{ .{ .a = 1 }, .{ .b = 2 }, .c, .{ .d = 3 }, .e, .{ .f = 4 }, .g, .{ .h = 1 << 40 } };
    for (&unions, [_]u64{ 2, 3, 30, 4, 50, 5, 50, 1 << 40 }) |*u, result| try expect(S.payload(u) == result);
}

test "cases that touch each other" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        // The first four have everything below 5000 and the last ones everything from 60000 on.
        fn f(x: u16) u8 {
            return switch (x) {
                3000...4999 => 1,
                0...99, 100...199, 200 => 1,
                201...2999 => 1,
                20000...20010 => 2,
                20011...20020 => 3,
                20021 => 2,
                60000...65534 => 4,
                65535 => 4,
                else => 5,
            };
        }
        /// No value is left for a prong of its own.
        fn full(x: i16) u8 {
            return switch (x) {
                0 => 3,
                -32768...-20001 => 1,
                100...32767 => 5,
                1...99 => 4,
                -20000...-1 => 2,
            };
        }
    };
    var i: u32 = 0;
    while (i < 65536) : (i += 1) {
        const x: u16 = @intCast(i);
        const y: i16 = @bitCast(x);
        try expect(S.f(x) == @as(u8, if (x < 5000) 1 else if (x < 20000) 5 else if (x < 20011) 2 else if (x < 20021) 3 else if (x == 20021) 2 else if (x < 60000) 5 else 4));
        try expect(S.full(y) == @as(u8, if (y < -20000) 1 else if (y < 0) 2 else if (y == 0) 3 else if (y < 100) 4 else 5));
    }
}
