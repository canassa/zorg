const builtin = @import("builtin");
const std = @import("std");
const expect = std.testing.expect;
const assert = std.debug.assert;
const mem = std.mem;
const Tag = std.meta.Tag;

const Number = enum { Zero, One, Two, Three, Four };

fn shouldEqual(n: Number, expected: u3) !void {
    try expect(@backingInt(n) == expected);
}

test "enum to int" {
    try shouldEqual(Number.Zero, 0);
    try shouldEqual(Number.One, 1);
    try shouldEqual(Number.Two, 2);
    try shouldEqual(Number.Three, 3);
    try shouldEqual(Number.Four, 4);
}

fn testEnumFromIntEval(x: i32) !void {
    try expect(@as(EnumFromIntNumber, @fromBackingInt(@intCast(x))) == EnumFromIntNumber.Three);
}
const EnumFromIntNumber = enum { Zero, One, Two, Three, Four };

test "int to enum" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    try testEnumFromIntEval(3);
}

const ValueCount1 = enum {
    I0,
};
const ValueCount2 = enum {
    I0,
    I1,
};
const ValueCount256 = enum {
    I0,
    I1,
    I2,
    I3,
    I4,
    I5,
    I6,
    I7,
    I8,
    I9,
    I10,
    I11,
    I12,
    I13,
    I14,
    I15,
    I16,
    I17,
    I18,
    I19,
    I20,
    I21,
    I22,
    I23,
    I24,
    I25,
    I26,
    I27,
    I28,
    I29,
    I30,
    I31,
    I32,
    I33,
    I34,
    I35,
    I36,
    I37,
    I38,
    I39,
    I40,
    I41,
    I42,
    I43,
    I44,
    I45,
    I46,
    I47,
    I48,
    I49,
    I50,
    I51,
    I52,
    I53,
    I54,
    I55,
    I56,
    I57,
    I58,
    I59,
    I60,
    I61,
    I62,
    I63,
    I64,
    I65,
    I66,
    I67,
    I68,
    I69,
    I70,
    I71,
    I72,
    I73,
    I74,
    I75,
    I76,
    I77,
    I78,
    I79,
    I80,
    I81,
    I82,
    I83,
    I84,
    I85,
    I86,
    I87,
    I88,
    I89,
    I90,
    I91,
    I92,
    I93,
    I94,
    I95,
    I96,
    I97,
    I98,
    I99,
    I100,
    I101,
    I102,
    I103,
    I104,
    I105,
    I106,
    I107,
    I108,
    I109,
    I110,
    I111,
    I112,
    I113,
    I114,
    I115,
    I116,
    I117,
    I118,
    I119,
    I120,
    I121,
    I122,
    I123,
    I124,
    I125,
    I126,
    I127,
    I128,
    I129,
    I130,
    I131,
    I132,
    I133,
    I134,
    I135,
    I136,
    I137,
    I138,
    I139,
    I140,
    I141,
    I142,
    I143,
    I144,
    I145,
    I146,
    I147,
    I148,
    I149,
    I150,
    I151,
    I152,
    I153,
    I154,
    I155,
    I156,
    I157,
    I158,
    I159,
    I160,
    I161,
    I162,
    I163,
    I164,
    I165,
    I166,
    I167,
    I168,
    I169,
    I170,
    I171,
    I172,
    I173,
    I174,
    I175,
    I176,
    I177,
    I178,
    I179,
    I180,
    I181,
    I182,
    I183,
    I184,
    I185,
    I186,
    I187,
    I188,
    I189,
    I190,
    I191,
    I192,
    I193,
    I194,
    I195,
    I196,
    I197,
    I198,
    I199,
    I200,
    I201,
    I202,
    I203,
    I204,
    I205,
    I206,
    I207,
    I208,
    I209,
    I210,
    I211,
    I212,
    I213,
    I214,
    I215,
    I216,
    I217,
    I218,
    I219,
    I220,
    I221,
    I222,
    I223,
    I224,
    I225,
    I226,
    I227,
    I228,
    I229,
    I230,
    I231,
    I232,
    I233,
    I234,
    I235,
    I236,
    I237,
    I238,
    I239,
    I240,
    I241,
    I242,
    I243,
    I244,
    I245,
    I246,
    I247,
    I248,
    I249,
    I250,
    I251,
    I252,
    I253,
    I254,
    I255,
};
const ValueCount257 = enum {
    I0,
    I1,
    I2,
    I3,
    I4,
    I5,
    I6,
    I7,
    I8,
    I9,
    I10,
    I11,
    I12,
    I13,
    I14,
    I15,
    I16,
    I17,
    I18,
    I19,
    I20,
    I21,
    I22,
    I23,
    I24,
    I25,
    I26,
    I27,
    I28,
    I29,
    I30,
    I31,
    I32,
    I33,
    I34,
    I35,
    I36,
    I37,
    I38,
    I39,
    I40,
    I41,
    I42,
    I43,
    I44,
    I45,
    I46,
    I47,
    I48,
    I49,
    I50,
    I51,
    I52,
    I53,
    I54,
    I55,
    I56,
    I57,
    I58,
    I59,
    I60,
    I61,
    I62,
    I63,
    I64,
    I65,
    I66,
    I67,
    I68,
    I69,
    I70,
    I71,
    I72,
    I73,
    I74,
    I75,
    I76,
    I77,
    I78,
    I79,
    I80,
    I81,
    I82,
    I83,
    I84,
    I85,
    I86,
    I87,
    I88,
    I89,
    I90,
    I91,
    I92,
    I93,
    I94,
    I95,
    I96,
    I97,
    I98,
    I99,
    I100,
    I101,
    I102,
    I103,
    I104,
    I105,
    I106,
    I107,
    I108,
    I109,
    I110,
    I111,
    I112,
    I113,
    I114,
    I115,
    I116,
    I117,
    I118,
    I119,
    I120,
    I121,
    I122,
    I123,
    I124,
    I125,
    I126,
    I127,
    I128,
    I129,
    I130,
    I131,
    I132,
    I133,
    I134,
    I135,
    I136,
    I137,
    I138,
    I139,
    I140,
    I141,
    I142,
    I143,
    I144,
    I145,
    I146,
    I147,
    I148,
    I149,
    I150,
    I151,
    I152,
    I153,
    I154,
    I155,
    I156,
    I157,
    I158,
    I159,
    I160,
    I161,
    I162,
    I163,
    I164,
    I165,
    I166,
    I167,
    I168,
    I169,
    I170,
    I171,
    I172,
    I173,
    I174,
    I175,
    I176,
    I177,
    I178,
    I179,
    I180,
    I181,
    I182,
    I183,
    I184,
    I185,
    I186,
    I187,
    I188,
    I189,
    I190,
    I191,
    I192,
    I193,
    I194,
    I195,
    I196,
    I197,
    I198,
    I199,
    I200,
    I201,
    I202,
    I203,
    I204,
    I205,
    I206,
    I207,
    I208,
    I209,
    I210,
    I211,
    I212,
    I213,
    I214,
    I215,
    I216,
    I217,
    I218,
    I219,
    I220,
    I221,
    I222,
    I223,
    I224,
    I225,
    I226,
    I227,
    I228,
    I229,
    I230,
    I231,
    I232,
    I233,
    I234,
    I235,
    I236,
    I237,
    I238,
    I239,
    I240,
    I241,
    I242,
    I243,
    I244,
    I245,
    I246,
    I247,
    I248,
    I249,
    I250,
    I251,
    I252,
    I253,
    I254,
    I255,
    I256,
};

test "enum sizes" {
    comptime {
        try expect(@sizeOf(ValueCount1) == 0);
        try expect(@sizeOf(ValueCount2) == 1);
        try expect(@sizeOf(ValueCount256) == 1);
        try expect(@sizeOf(ValueCount257) == 2);
    }
}

test "enum literal equality" {
    const x = .hi;
    const y = .ok;
    const z = .hi;

    try expect(x != y);
    try expect(x == z);
}

test "enum literal cast to enum" {
    const Color = enum { Auto, Off, On };

    var color1: Color = .Auto;
    var color2 = Color.Auto;
    _ = .{ &color1, &color2 };
    try expect(color1 == color2);
}

test "peer type resolution with enum literal" {
    const Items = enum { one, two };

    try expect(Items.two == .two);
    try expect(.two == Items.two);
}

const MultipleChoice = enum(u32) {
    A = 20,
    B = 40,
    C = 60,
    D = 1000,
};

fn testEnumWithSpecifiedTagValues(x: MultipleChoice) !void {
    try expect(@backingInt(x) == 60);
    try expect(1234 == switch (x) {
        MultipleChoice.A => 1,
        MultipleChoice.B => 2,
        MultipleChoice.C => @as(u32, 1234),
        MultipleChoice.D => 4,
    });
}

test "enum with specified tag values" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    try testEnumWithSpecifiedTagValues(MultipleChoice.C);
    try comptime testEnumWithSpecifiedTagValues(MultipleChoice.C);
}

test "non-exhaustive enum" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const S = struct {
        const E = enum(u8) { a, b, _ };

        fn doTheTest(y: u8) !void {
            var e: E = .b;
            try expect(switch (e) {
                .a => false,
                .b => true,
                _ => false,
            });
            e = @as(E, @fromBackingInt(@intCast(12)));
            try expect(switch (e) {
                .a => false,
                .b => false,
                _ => true,
            });

            try expect(switch (e) {
                .a => false,
                .b => false,
                else => true,
            });
            e = .b;
            try expect(switch (e) {
                .a => false,
                else => true,
            });

            try expect(@typeInfo(E).@"enum".field_names.len == 2);
            e = @as(E, @fromBackingInt(@intCast(12)));
            try expect(@backingInt(e) == 12);
            e = @as(E, @fromBackingInt(@intCast(y)));
            try expect(@backingInt(e) == 52);
            try expect(@typeInfo(E).@"enum".mode == .nonexhaustive);
        }
    };
    try S.doTheTest(52);
    try comptime S.doTheTest(52);
}

test "empty non-exhaustive enum" {
    const S = struct {
        const E = enum(u8) { _ };

        fn doTheTest(y: u8) !void {
            var e: E = @fromBackingInt(@intCast(y));
            _ = &e;
            try expect(switch (e) {
                _ => true,
            });
            try expect(@backingInt(e) == y);

            try expect(@typeInfo(E).@"enum".field_names.len == 0);
            try expect(@typeInfo(E).@"enum".field_values.len == 0);
            try expect(@typeInfo(E).@"enum".mode == .nonexhaustive);
        }
    };
    try S.doTheTest(42);
    try comptime S.doTheTest(42);
}

test "single field non-exhaustive enum" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const S = struct {
        const E = enum(u8) { a, _ };
        fn doTheTest(y: u8) !void {
            var e: E = .a;
            try expect(switch (e) {
                .a => true,
                _ => false,
            });
            e = @as(E, @fromBackingInt(@intCast(12)));
            try expect(switch (e) {
                .a => false,
                _ => true,
            });

            try expect(switch (e) {
                .a => false,
                else => true,
            });
            e = .a;
            try expect(switch (e) {
                .a => true,
                else => false,
            });

            try expect(@backingInt(@as(E, @fromBackingInt(@intCast(y)))) == y);
            try expect(@typeInfo(E).@"enum".field_names.len == 1);
            try expect(@typeInfo(E).@"enum".field_values.len == 1);
            try expect(@typeInfo(E).@"enum".mode == .nonexhaustive);
        }
    };
    try S.doTheTest(23);
    try comptime S.doTheTest(23);
}

const EnumWithTagValues = enum(u4) {
    A = 1 << 0,
    B = 1 << 1,
    C = 1 << 2,
    D = 1 << 3,
};
test "enum with tag values don't require parens" {
    try expect(@backingInt(EnumWithTagValues.C) == 0b0100);
}

const MultipleChoice2 = enum(u32) {
    Unspecified1,
    A = 20,
    Unspecified2,
    B = 40,
    Unspecified3,
    C = 60,
    Unspecified4,
    D = 1000,
    Unspecified5,
};

test "cast integer literal to enum" {
    try expect(@as(MultipleChoice2, @fromBackingInt(@intCast(0))) == MultipleChoice2.Unspecified1);
    try expect(@as(MultipleChoice2, @fromBackingInt(@intCast(40))) == MultipleChoice2.B);
}

test "enum with specified and unspecified tag values" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    try testEnumWithSpecifiedAndUnspecifiedTagValues(MultipleChoice2.D);
    try comptime testEnumWithSpecifiedAndUnspecifiedTagValues(MultipleChoice2.D);
}

fn testEnumWithSpecifiedAndUnspecifiedTagValues(x: MultipleChoice2) !void {
    try expect(@backingInt(x) == 1000);
    try expect(1234 == switch (x) {
        MultipleChoice2.A => 1,
        MultipleChoice2.B => 2,
        MultipleChoice2.C => 3,
        MultipleChoice2.D => @as(u32, 1234),
        MultipleChoice2.Unspecified1 => 5,
        MultipleChoice2.Unspecified2 => 6,
        MultipleChoice2.Unspecified3 => 7,
        MultipleChoice2.Unspecified4 => 8,
        MultipleChoice2.Unspecified5 => 9,
    });
}

const Small2 = enum(u2) { One, Two };
const Small = enum(u2) { One, Two, Three, Four };

test "set enum tag type" {
    {
        var x = Small.One;
        x = Small.Two;
        comptime assert(Tag(Small) == u2);
    }
    {
        var x = Small2.One;
        x = Small2.Two;
        comptime assert(Tag(Small2) == u2);
    }
}

test "casting enum to its tag type" {
    try testCastEnumTag(Small2.Two);
    try comptime testCastEnumTag(Small2.Two);
}

fn testCastEnumTag(value: Small2) !void {
    try expect(@backingInt(value) == 1);
}

test "enum with 1 field but explicit tag type should still have the tag type" {
    const Enum = enum(u8) {
        B = 2,
    };
    comptime assert(@sizeOf(Enum) == @sizeOf(u8));
}

test "signed integer as enum tag" {
    const SignedEnum = enum(i2) {
        A0 = -1,
        A1 = 0,
        A2 = 1,
    };

    try expect(@backingInt(SignedEnum.A0) == -1);
    try expect(@backingInt(SignedEnum.A1) == 0);
    try expect(@backingInt(SignedEnum.A2) == 1);
}

test "enum with one member and custom tag type" {
    const E = enum(u2) {
        One,
    };
    try expect(@backingInt(E.One) == 0);
    const E2 = enum(u2) {
        One = 2,
    };
    try expect(@backingInt(E2.One) == 2);
}

test "enum with one member and u1 tag type @intFromEnum" {
    const Enum = enum(u1) {
        Test,
    };
    try expect(@backingInt(Enum.Test) == 0);
}

test "enum with one member default to u0 tag type" {
    const E0 = enum { X };
    comptime assert(Tag(E0) == u0);
}

const EnumWithOneMember = enum { Eof };

fn doALoopThing(id: EnumWithOneMember) void {
    while (true) {
        if (id == EnumWithOneMember.Eof) {
            break;
        }
        @compileError("above if condition should be comptime");
    }
}

test "comparison operator on enum with one member is comptime-known" {
    doALoopThing(EnumWithOneMember.Eof);
}

const State = enum { Start };
test "switch on enum with one member is comptime-known" {
    var state = State.Start;
    _ = &state;
    switch (state) {
        State.Start => return,
    }
    @compileError("analysis should not reach here");
}

test "method call on an enum" {
    const S = struct {
        const E = enum {
            one,
            two,

            fn method(self: *E) bool {
                return self.* == .two;
            }

            fn generic_method(self: *E, foo: anytype) bool {
                return self.* == .two and foo == bool;
            }
        };
        fn doTheTest() !void {
            var e = E.two;
            try expect(e.method());
            try expect(e.generic_method(bool));
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "enum value allocation" {
    const LargeEnum = enum(u32) {
        A0 = 0x80000000,
        A1,
        A2,
    };

    try expect(@backingInt(LargeEnum.A0) == 0x80000000);
    try expect(@backingInt(LargeEnum.A1) == 0x80000001);
    try expect(@backingInt(LargeEnum.A2) == 0x80000002);
}

test "enum literal casting to tagged union" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const Arch = union(enum) {
        x86_64,
        arm: Arm32,

        const Arm32 = enum {
            v8_5a,
            v8_4a,
        };
    };

    var t = true;
    var x: Arch = .x86_64;
    _ = .{ &t, &x };
    const y = if (t) x else .x86_64;
    switch (y) {
        .x86_64 => {},
        else => @panic("fail"),
    }
}

const Bar = enum { A, B, C, D };

test "enum literal casting to error union with payload enum" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    var bar: error{B}!Bar = undefined;
    bar = .B; // should never cast to the error set

    try expect((try bar) == Bar.B);
}

test "constant enum initialization with differing sizes" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    try test3_1(test3_foo);
    try test3_2(test3_bar);
}
const Test3Foo = union(enum) {
    One: void,
    Two: f32,
    Three: Test3Point,
};
const Test3Point = struct {
    x: i32,
    y: i32,
};
const test3_foo = Test3Foo{
    .Three = Test3Point{
        .x = 3,
        .y = 4,
    },
};
const test3_bar = Test3Foo{ .Two = 13 };
fn test3_1(f: Test3Foo) !void {
    switch (f) {
        Test3Foo.Three => |pt| {
            try expect(pt.x == 3);
            try expect(pt.y == 4);
        },
        else => unreachable,
    }
}
fn test3_2(f: Test3Foo) !void {
    switch (f) {
        Test3Foo.Two => |x| {
            try expect(x == 13);
        },
        else => unreachable,
    }
}

test "@tagName" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    try expect(mem.eql(u8, testEnumTagNameBare(BareNumber.Three), "Three"));
    comptime assert(mem.eql(u8, testEnumTagNameBare(BareNumber.Three), "Three"));
}

fn testEnumTagNameBare(n: anytype) []const u8 {
    return @tagName(n);
}

const BareNumber = enum { One, Two, Three };

test "@tagName non-exhaustive enum" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    try expect(mem.eql(u8, testEnumTagNameBare(NonExhaustive.B), "B"));
    comptime assert(mem.eql(u8, testEnumTagNameBare(NonExhaustive.B), "B"));
}
const NonExhaustive = enum(u8) { A, B, _ };

test "@tagName is null-terminated" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        fn doTheTest(n: BareNumber) !void {
            try expect(@tagName(n)[3] == 0);
        }
    };
    try S.doTheTest(.Two);
    try comptime S.doTheTest(.Two);
}

test "tag name with assigned enum values" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const LocalFoo = enum(u8) {
        A = 1,
        B = 0,
    };
    var b = LocalFoo.B;
    _ = &b;
    try expect(mem.eql(u8, @tagName(b), "B"));
}

test "@tagName on enum literals" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    try expect(mem.eql(u8, @tagName(.FooBar), "FooBar"));
    comptime assert(mem.eql(u8, @tagName(.FooBar), "FooBar"));
}

test "tag name with signed enum values" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const LocalFoo = enum(isize) {
        alfa = 62,
        bravo = 63,
        charlie = 64,
        delta = 65,
    };
    var b = LocalFoo.bravo;
    _ = &b;
    try expect(mem.eql(u8, @tagName(b), "bravo"));
}

test "tag name with large enum values" {
    if (builtin.zig_backend == .stage2_c) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const Kdf = enum(u128) {
        aes_kdf = 0xea4f8ac1080d74bf60448a629af3d9c9,
        argon2d = 0x0c0ae303a4a9f7914b44298cdf6d63ef,
        argon2id = 0xe6a1f0c63efc3db27347db56198b299e,
    };
    var kdf: Kdf = .aes_kdf;
    try expect(mem.eql(u8, @tagName(kdf), "aes_kdf"));
    var argon2d_value: u128 = undefined;
    argon2d_value = @backingInt(Kdf.argon2d);
    kdf = @fromBackingInt(@intCast(argon2d_value));
    try expect(mem.eql(u8, @tagName(kdf), "argon2d"));
    kdf = .argon2id;
    try expect(mem.eql(u8, @tagName(kdf), "argon2id"));
}

test "@tagName with exotic integer enum types" {
    if (builtin.zig_backend == .stage2_c) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        fn testEnumSigned(comptime T: type) !void {
            {
                const E1 = enum(T) {
                    a = -125,
                    b = 125,
                    c = std.math.minInt(T),
                    d = std.math.maxInt(T),
                };

                var e: E1 = .a;
                try expect(mem.eql(u8, @tagName(e), "a"));
                e = .b;
                try expect(mem.eql(u8, @tagName(e), "b"));
                e = .c;
                try expect(mem.eql(u8, @tagName(e), "c"));
                e = .d;
                try expect(mem.eql(u8, @tagName(e), "d"));
            }
            {
                const E2 = enum(T) {
                    a = -125,
                    b = 125,
                    c = std.math.minInt(T),
                    d = std.math.maxInt(T),
                    _,
                };

                var e: E2 = .a;
                try expect(mem.eql(u8, @tagName(e), "a"));
                e = .b;
                try expect(mem.eql(u8, @tagName(e), "b"));
                e = .c;
                try expect(mem.eql(u8, @tagName(e), "c"));
                e = .d;
                try expect(mem.eql(u8, @tagName(e), "d"));
            }
        }

        fn testEnumUnsigned(comptime T: type) !void {
            {
                const E1 = enum(T) {
                    a = std.math.maxInt(T) - 125,
                    b = 125,
                    c = std.math.minInt(T),
                    d = std.math.maxInt(T),
                };

                var e: E1 = .a;
                try expect(mem.eql(u8, @tagName(e), "a"));
                e = .b;
                try expect(mem.eql(u8, @tagName(e), "b"));
                e = .c;
                try expect(mem.eql(u8, @tagName(e), "c"));
                e = .d;
                try expect(mem.eql(u8, @tagName(e), "d"));
            }
            {
                const E2 = enum(T) {
                    a = std.math.maxInt(T) - 125,
                    b = 125,
                    c = std.math.minInt(T),
                    d = std.math.maxInt(T),
                    _,
                };

                var e: E2 = .a;
                try expect(mem.eql(u8, @tagName(e), "a"));
                e = .b;
                try expect(mem.eql(u8, @tagName(e), "b"));
                e = .c;
                try expect(mem.eql(u8, @tagName(e), "c"));
                e = .d;
                try expect(mem.eql(u8, @tagName(e), "d"));
            }
        }

        fn doTheTest() !void {
            try testEnumSigned(i33);
            try testEnumSigned(i95);
            try testEnumSigned(i127);
            try testEnumSigned(i257);

            try testEnumUnsigned(u33);
            try testEnumUnsigned(u95);
            try testEnumUnsigned(u127);
            try testEnumUnsigned(u257);
        }
    };

    try S.doTheTest();
    try comptime S.doTheTest();
}

test "@tagName in callconv(.c) function" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    try expect(mem.orderZ(u8, testEnumTagNameCallconvC(), "Two") == .eq);
    comptime assert(mem.orderZ(u8, testEnumTagNameCallconvC(), "Two") == .eq);
}

fn testEnumTagNameCallconvC() callconv(.c) [*:0]const u8 {
    var e: BareNumber = .Two;
    _ = &e;
    return @tagName(e);
}

test "enum literal casting to optional" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    var bar: ?Bar = undefined;
    bar = .B;

    try expect(bar.? == Bar.B);
}

const A = enum(u3) { One, Two, Three, Four, One2, Two2, Three2, Four2 };
const B = enum(u3) { One3, Two3, Three3, Four3, One23, Two23, Three23, Four23 };
const C = enum(u2) { One4, Two4, Three4, Four4 };

const BitFieldOfEnums = packed struct {
    a: A,
    b: B,
    c: C,
};

const bit_field_1 = BitFieldOfEnums{
    .a = A.Two,
    .b = B.Three3,
    .c = C.Four4,
};

test "bit field access with enum fields" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest; // TODO

    var data = bit_field_1;
    try expect(getA(&data) == A.Two);
    try expect(getB(&data) == B.Three3);
    try expect(getC(&data) == C.Four4);
    comptime assert(@sizeOf(BitFieldOfEnums) == 1);

    data.b = B.Four3;
    try expect(data.b == B.Four3);

    data.a = A.Three;
    try expect(data.a == A.Three);
    try expect(data.b == B.Four3);
}

fn getA(data: *const BitFieldOfEnums) A {
    return data.a;
}

fn getB(data: *const BitFieldOfEnums) B {
    return data.b;
}

fn getC(data: *const BitFieldOfEnums) C {
    return data.c;
}

test "enum literal in array literal" {
    const Items = enum { one, two };
    const array = [_]Items{ .one, .two };

    try expect(array[0] == .one);
    try expect(array[1] == .two);
}

test "tag name functions are unique" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    {
        const E = enum { a, b };
        var b = E.a;
        var a = @tagName(b);
        _ = .{ &a, &b };
    }
    {
        const E = enum { a, b, c, d, e, f };
        var b = E.a;
        var a = @tagName(b);
        _ = .{ &a, &b };
    }
}

test "size of enum with only one tag which has explicit integer tag type" {
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const E = enum(u8) { nope = 10 };
    const S0 = struct { e: E };
    const S1 = extern struct { e: E };
    //const U = union(E) { nope: void };
    comptime assert(@sizeOf(E) == 1);
    comptime assert(@sizeOf(S0) == 1);
    comptime assert(@sizeOf(S1) == 1);
    //comptime assert(@sizeOf(U) == 1);

    var s1: S1 = undefined;
    s1.e = .nope;
    try expect(s1.e == .nope);
    const ptr = @as(*u8, @ptrCast(&s1));
    try expect(ptr.* == 10);

    var s0: S0 = undefined;
    s0.e = .nope;
    try expect(s0.e == .nope);
}

test "switch on an extern enum with negative value" {
    const Foo = enum(c_int) {
        Bar = -1,
    };

    const v = Foo.Bar;

    switch (v) {
        Foo.Bar => return,
    }
}

test "switch on an enum with small signed tag type" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const E = enum(i3) {
        y = -2,
        z = -1,
        a = 0,
        b = 1,
        c = 2,
    };

    var runtime: E = .c;
    _ = &runtime;
    const result: u8 = switch (runtime) {
        .y, .z, .a, .b => 0,
        .c => 1,
    };
    try expect(result == 1);
}

test "Non-exhaustive enum with nonstandard int size behaves correctly" {
    const E = enum(u15) { _ };
    try expect(@sizeOf(E) == @sizeOf(u15));
}

test "runtime int to enum with one possible value" {
    const E = enum { one };
    var runtime: usize = 0;
    _ = &runtime;
    if (@as(E, @fromBackingInt(@intCast(runtime))) != .one) {
        @compileError("test failed");
    }
}

test "enum tag from a local variable" {
    const S = struct {
        fn Int(comptime Inner: type) type {
            return enum(Inner) { _ };
        }
    };
    const i = @as(S.Int(u32), @fromBackingInt(@intCast(0)));
    try std.testing.expect(@backingInt(i) == 0);
}

test "auto-numbered enum with signed tag type" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const E = enum(i32) { a, b };

    try std.testing.expectEqual(@as(i32, 0), @backingInt(E.a));
    try std.testing.expectEqual(@as(i32, 1), @backingInt(E.b));
    try std.testing.expectEqual(E.a, @as(E, @fromBackingInt(@intCast(0))));
    try std.testing.expectEqual(E.b, @as(E, @fromBackingInt(@intCast(1))));
    try std.testing.expectEqual(E.a, @as(E, @fromBackingInt(@intCast(@as(i32, 0)))));
    try std.testing.expectEqual(E.b, @as(E, @fromBackingInt(@intCast(@as(i32, 1)))));
    try std.testing.expectEqual(E.a, @as(E, @fromBackingInt(@intCast(@as(u32, 0)))));
    try std.testing.expectEqual(E.b, @as(E, @fromBackingInt(@intCast(@as(u32, 1)))));
    try std.testing.expectEqualStrings("a", @tagName(E.a));
    try std.testing.expectEqualStrings("b", @tagName(E.b));
}

test "lazy initialized field" {
    try std.testing.expectEqual(@as(u8, @alignOf(struct {})), getLazyInitialized(.a));
}

fn getLazyInitialized(param: enum(u8) {
    a = @bitCast(packed struct(u8) { a: u8 }{ .a = @alignOf(struct {}) }),
}) u8 {
    return @backingInt(param);
}

test "matching captures causes enum equivalence" {
    const S = struct {
        fn Nonexhaustive(comptime I: type) type {
            const UTag = @Int(.unsigned, @typeInfo(I).int.bits);
            return enum(UTag) { _ };
        }
    };

    comptime assert(S.Nonexhaustive(u8) == S.Nonexhaustive(i8));
    comptime assert(S.Nonexhaustive(u16) == S.Nonexhaustive(i16));
    comptime assert(S.Nonexhaustive(u8) != S.Nonexhaustive(u16));

    const a: S.Nonexhaustive(u8) = @fromBackingInt(@intCast(123));
    const b: S.Nonexhaustive(i8) = @fromBackingInt(@intCast(123));
    comptime assert(@TypeOf(a) == @TypeOf(b));
    try expect(@backingInt(a) == @backingInt(b));
}

test "large enum field values" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    {
        const E = enum(u64) { min = std.math.minInt(u64), max = std.math.maxInt(u64) };
        var e: E = .min;
        try expect(e == .min);
        try expect(@backingInt(e) == std.math.minInt(u64));
        e = .max;
        try expect(e == .max);
        try expect(@backingInt(e) == std.math.maxInt(u64));
    }
    {
        const E = enum(i64) { min = std.math.minInt(i64), max = std.math.maxInt(i64) };
        var e: E = .min;
        try expect(e == .min);
        try expect(@backingInt(e) == std.math.minInt(i64));
        e = .max;
        try expect(e == .max);
        try expect(@backingInt(e) == std.math.maxInt(i64));
    }
    {
        const E = enum(u128) { min = std.math.minInt(u128), max = std.math.maxInt(u128) };
        var e: E = .min;
        try expect(e == .min);
        try expect(@backingInt(e) == std.math.minInt(u128));
        e = .max;
        try expect(e == .max);
        try expect(@backingInt(e) == std.math.maxInt(u128));
    }
    {
        const E = enum(i128) { min = std.math.minInt(i128), max = std.math.maxInt(i128) };
        var e: E = .min;
        try expect(e == .min);
        try expect(@backingInt(e) == std.math.minInt(i128));
        e = .max;
        try expect(e == .max);
        try expect(@backingInt(e) == std.math.maxInt(i128));
    }
}

test "comptime @enumFromInt with signed arithmetic" {
    const E = enum(i8) { foo = -1, bar = 0 };
    const x: E = @fromBackingInt(@intCast(@as(i8, -1) * 0));
    comptime assert(x == .bar);
    comptime assert(@backingInt(x) == 0);
}

test "enum int tag type uses declaration inside the enum" {
    const static = struct {
        const E = enum(E.IntTag) {
            const IntTag = u8;
            a,
            b,
            c,
        };
    };
    try expect(@sizeOf(static.E) == @sizeOf(u8));
    const val: static.E = .b;
    try expect(val == .b);
    try expect(@backingInt(val) == 1);
}

test "convert from/to backing int" {
    const E = enum(u33) {
        a,
        b,
        c,
        fn doTheTest(s: @This()) !void {
            const backing_int = @backingInt(s);
            const reconstructed: @This() = @fromBackingInt(backing_int);
            try expect(reconstructed == s);
        }
    };
    try E.doTheTest(.b);
    try comptime E.doTheTest(.b);
}

test "@tagName of runtime values of non-exhaustive enums with sparse and wide tags" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        const Sparse = enum(i16) { negative = -17, zero = 0, large = 30000, _ };
        const Wide = enum(u128) { low = 1, high = 0x10000000000000001, _ };
        const Single = enum(u8) { only = 77, _ };
        noinline fn sparseName(value: i16) []const u8 {
            return @tagName(@as(Sparse, @enumFromInt(value)));
        }
        noinline fn wideName(value: u128) []const u8 {
            return @tagName(@as(Wide, @enumFromInt(value)));
        }
        noinline fn singleName(value: u8) []const u8 {
            return @tagName(@as(Single, @enumFromInt(value)));
        }
    };
    try expect(mem.eql(u8, S.sparseName(-17), "negative"));
    try expect(mem.eql(u8, S.sparseName(0), "zero"));
    try expect(mem.eql(u8, S.sparseName(30000), "large"));
    try expect(mem.eql(u8, S.wideName(1), "low"));
    try expect(mem.eql(u8, S.wideName(0x10000000000000001), "high"));
    try expect(mem.eql(u8, S.singleName(77), "only"));
}

fn expectNamedEnumValues(comptime E: type) !void {
    const info = @typeInfo(E).@"enum";
    const first: E = @fromBackingInt(info.field_values[0]);
    inline for (info.field_names, info.field_values) |name, value| {
        var int: info.tag_type = value;
        _ = &int;
        // In safe modes each of these is guarded by `is_named_enum_value`.
        const e: E = @fromBackingInt(int);
        try expect(@backingInt(e) == value);
        try expect(mem.eql(u8, @tagName(e), name));
        try expect(switch (e) {
            first => value == info.field_values[0],
            else => value != info.field_values[0],
        });
        // A cast from a wider integer checks the range and the named values.
        const tag_bits = @typeInfo(info.tag_type).int.bits;
        if (tag_bits < 64) {
            var wide: @Int(.signed, @min(64, tag_bits + 9)) = value;
            _ = &wide;
            const from_wide: E = @enumFromInt(wide);
            try expect(from_wide == e);
        }
    }
}

test "runtime enum validity checks accept every named value" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    // Contiguous, offset, gapped (dense and sparse), negative and full-width tag values.
    try expectNamedEnumValues(enum { a, b, c, d, e, f, g, h, i, j, k, l });
    try expectNamedEnumValues(enum(u1) { a, b });
    try expectNamedEnumValues(enum(u2) { a, c = 2 });
    try expectNamedEnumValues(enum(u16) { a = 1000, b, c, d, e });
    try expectNamedEnumValues(enum(u32) { a = 0x12345, b, c });
    try expectNamedEnumValues(enum(u8) { a = 1, b = 3, c = 4, d = 9, e = 40, f = 63, g = 64 });
    try expectNamedEnumValues(enum(u8) { a = 200, b = 230, c = 255 });
    try expectNamedEnumValues(enum(i8) { a = -3, b = -2, c = -1, d = 0, e = 1 });
    try expectNamedEnumValues(enum(i8) { a = -128, b = 127 });
    try expectNamedEnumValues(enum(i32) { a = -40, b = -7, c = 0, d = 5, e = 20 });
    try expectNamedEnumValues(enum(u16) { a = 10, b, c, d, e = 200, f, g, h = 4000, i, j = 65535 });
    try expectNamedEnumValues(enum(u32) { a = 0, b = 100, c = 200, d = 5000, e = 70000, f = 0xffff_ffff });
    try expectNamedEnumValues(enum(i64) { a = std.math.minInt(i64), b = -1, c = 0, d = 1, e = std.math.maxInt(i64) });
    try expectNamedEnumValues(enum(u64) { a = 0, b = 12345678901, c = 1 << 63, d = std.math.maxInt(u64) });
    try expectNamedEnumValues(enum(i64) { a = -0x1_0000_0000, b, c, d = 0x7fff_ffff_ffff });
    try expectNamedEnumValues(enum(u128) { a = 1, b = 1 << 100, c });
    try expectNamedEnumValues(enum(u8) { a = 0, b, c, d, e, _ });
    try expectNamedEnumValues(enum(i16) { a = -300, b = 1, c = 9000, _ });
}

test "@tagName with and without gaps between the values" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    try expectNamedEnumValues(enum(u2) { a, b, c, d });
    try expectNamedEnumValues(enum(i3) { a = -4, b, c, d, e = 3 });
    try expectNamedEnumValues(enum(u5) { a = 31, b = 30, c = 29, d = 28, e = 0 });
    try expectNamedEnumValues(enum(u7) { z = 100, b = 127, long_name_of_a_tag = 113, d = 120, e = 101, f = 126 });
    // Exactly at the density at which a table is no longer worth it, and just above.
    try expectNamedEnumValues(enum(u8) { a = 3, b, c, d = 21 });
    try expectNamedEnumValues(enum(u8) { a = 3, b, c, d = 22 });
    try expectNamedEnumValues(enum(u8) { a = 3, b, c, d = 23 });
    try expectNamedEnumValues(enum(i16) { a = 2, b = 1, c = 0, d = -1, e = -2 });
    try expectNamedEnumValues(enum(i33) { a = -0x1_0000_0000, b, c, d, e });
    try expectNamedEnumValues(enum(u64) { a = 0xffff_ffff_ffff_fff0, b = 0xffff_ffff_ffff_fff2, c, d, e = 0xffff_ffff_ffff_ffff });
    try expectNamedEnumValues(enum(i64) { a = std.math.minInt(i64), b, c, d, e = std.math.minInt(i64) + 9 });
    try expectNamedEnumValues(enum(i64) { a = std.math.maxInt(i64) - 5, b, c, d, e, f });
    try expectNamedEnumValues(enum(u65) { a = 1 << 64, b, c, d, e });
    try expectNamedEnumValues(enum(i100) { a = -2, b, c, d, e });
    try expectNamedEnumValues(enum(u8) { a = 10, b, c, d = 15, e, _ });
}

test "switch prongs on runtime values of non-exhaustive enums" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const E = enum(u8) { a = 2, b = 5, c = 6, _ };
    const S = struct {
        noinline fn classify(e: E) u8 {
            return switch (e) {
                .a => 1,
                .b, .c => 2,
                _ => 3,
            };
        }
        noinline fn classifyElse(e: E) u8 {
            return switch (e) {
                .a => 1,
                else => 4,
            };
        }
    };
    var int: u8 = 0;
    while (true) : (int += 1) {
        const e: E = @fromBackingInt(int);
        try expect(S.classify(e) == @as(u8, switch (int) {
            2 => 1,
            5, 6 => 2,
            else => 3,
        }));
        try expect(S.classifyElse(e) == @as(u8, if (int == 2) 1 else 4));
        if (int == 255) break;
    }
}
