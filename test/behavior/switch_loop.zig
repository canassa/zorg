const builtin = @import("builtin");
const std = @import("std");
const assert = std.debug.assert;
const expect = std.testing.expect;

test "simple switch loop" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const S = struct {
        fn doTheTest() !void {
            var start: u32 = undefined;
            start = 32;
            const result: u32 = s: switch (start) {
                0 => 0,
                1 => 1,
                2 => 2,
                3 => 3,
                else => |x| continue :s x / 2,
            };
            try expect(result == 2);
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "switch loop with ranges" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const S = struct {
        fn doTheTest() !void {
            var start: u32 = undefined;
            start = 32;
            const result = s: switch (start) {
                0...3 => |x| x,
                else => |x| continue :s x / 2,
            };
            try expect(result == 2);
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "switch loop on enum" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const S = struct {
        const E = enum { a, b, c };

        fn doTheTest() !void {
            var start: E = undefined;
            start = .a;
            const result: u32 = s: switch (start) {
                .a => continue :s .b,
                .b => continue :s .c,
                .c => 123,
            };
            try expect(result == 123);
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "switch loop with error set" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const S = struct {
        const E = error{ Foo, Bar, Baz };

        fn doTheTest() !void {
            var start: E = undefined;
            start = error.Foo;
            const result: u32 = s: switch (start) {
                error.Foo => continue :s error.Bar,
                error.Bar => continue :s error.Baz,
                error.Baz => 123,
            };
            try expect(result == 123);
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "switch loop on tagged union" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct {
        const U = union(enum) {
            a: u32,
            b: f32,
            c: f32,
        };

        fn doTheTest() !void {
            var start: U = undefined;
            start = .{ .a = 80 };
            const result = s: switch (start) {
                .a => |x| switch (x) {
                    0...49 => continue :s .{ .b = @floatFromInt(x) },
                    50 => continue :s .{ .c = @floatFromInt(x) },
                    else => continue :s .{ .a = x / 2 },
                },
                .b => |x| x,
                .c => return error.TestFailed,
            };
            try expect(result == 40.0);
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "switch loop dispatching instructions" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest; // TODO

    const S = struct {
        const Inst = union(enum) {
            set: u32,
            add: u32,
            sub: u32,
            end,
        };

        fn doTheTest() !void {
            var insts: [5]Inst = undefined;
            @memcpy(&insts, &[5]Inst{
                .{ .set = 123 },
                .{ .add = 100 },
                .{ .sub = 50 },
                .{ .sub = 10 },
                .end,
            });
            var i: u32 = 0;
            var cur: u32 = undefined;
            eval: switch (insts[0]) {
                .set => |x| {
                    cur = x;
                    i += 1;
                    continue :eval insts[i];
                },
                .add => |x| {
                    cur += x;
                    i += 1;
                    continue :eval insts[i];
                },
                .sub => |x| {
                    cur -= x;
                    i += 1;
                    continue :eval insts[i];
                },
                .end => {},
            }
            try expect(cur == 163);
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "switch loop with pointer capture" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const S = struct {
        const U = union(enum) {
            a: u32,
            b: u32,
            c: u32,
        };

        fn doTheTest() !void {
            var a: U = .{ .a = 100 };
            var b: U = .{ .b = 200 };
            var c: U = .{ .c = 300 };
            inc: switch (a) {
                .a => |*x| {
                    x.* += 1;
                    continue :inc b;
                },
                .b => |*x| {
                    x.* += 10;
                    continue :inc c;
                },
                .c => |*x| {
                    x.* += 50;
                },
            }
            try expect(a.a == 101);
            try expect(b.b == 210);
            try expect(c.c == 350);
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "unanalyzed continue with operand" {
    @setRuntimeSafety(false);
    label: switch (false) {
        false => if (false) continue :label true,
        true => {},
    }
}

test "switch loop on larger than pointer integer" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    var entry: @Int(.unsigned, @bitSizeOf(usize) + 1) = undefined;
    entry = 0;
    loop: switch (entry) {
        0 => {
            entry += 1;
            continue :loop 1;
        },
        1 => |x| {
            entry += 1;
            continue :loop x + 1;
        },
        2 => entry += 1,
        else => unreachable,
    }
    try expect(entry == 3);
}

test "switch loop on non-exhaustive enum" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const S = struct {
        const E = enum(u8) { a, b, c, _ };

        fn doTheTest() !void {
            var start: E = undefined;
            start = .a;
            const result: u32 = s: switch (start) {
                .a => continue :s .c,
                else => continue :s @fromBackingInt(@intCast(123)),
                .b, _ => |x| break :s @backingInt(x),
            };
            try expect(result == 123);
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "switch loop with discarded tag capture" {
    const S = struct {
        const U = union(enum) {
            a: u32,
            b: u32,
            c: u32,
        };

        fn doTheTest() void {
            const a: U = .{ .a = 10 };
            blk: switch (a) {
                inline .b => |_, tag| {
                    _ = tag;
                    continue :blk .{ .c = 20 };
                },
                else => {},
            }
        }
    };
    S.doTheTest();
    comptime S.doTheTest();
}

test "switch loop with single catch-all prong" {
    const S = struct {
        const E = enum { a, b, c };
        const U = union(E) { a: u32, b: u16, c: u8 };

        fn doTheTest() !void {
            var x: usize = 0;
            label: switch (E.a) {
                else => {
                    x += 1;
                    if (x == 10) break :label;
                    if (x >= 5) continue :label .b;
                    continue :label .c;
                },
            }
            try expect(x == 10);

            label: switch (E.a) {
                .a, .b, .c => {
                    x += 1;
                    if (x == 20) break :label;
                    if (x >= 15) continue :label .b;
                    continue :label .c;
                },
            }
            try expect(x == 20);

            label: switch (E.a) {
                else => if (false) continue :label true,
            }

            const ok = label: switch (U{ .a = 123 }) {
                else => |u| {
                    const y: u32 = switch (u) {
                        inline else => |y| y,
                    };
                    if (y == 456) break :label true;
                    continue :label .{ .b = 456 };
                },
            };
            comptime assert(ok);
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "switch loop on type with opv" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        const E = enum { opv };
        const U = union(E) { opv: u0 };

        fn doTheTest() !void {
            var x: usize = 0;
            label: switch (E.opv) {
                .opv => {
                    x += 1;
                    if (x == 10) break :label;
                    if (x >= 5) continue :label .opv;
                    continue :label .opv;
                },
            }
            try expect(x == 10);

            label: switch (E.opv) {
                else => {
                    x += 1;
                    if (x == 20) break :label;
                    if (x >= 15) continue :label .opv;
                    continue :label .opv;
                },
            }
            try expect(x == 20);

            label: switch (E.opv) {
                .opv => if (false) continue :label true,
            }

            label: switch (U{ .opv = 0 }) {
                .opv => |val| {
                    x += 1;
                    if (x == 30) break :label;
                    if (x >= 25) continue :label .{ .opv = val };
                    continue :label .{ .opv = 0 };
                },
            }
            try expect(x == 30);
        }
    };
    try S.doTheTest();
    try comptime S.doTheTest();
}

test "switch loop with tag capture" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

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
            const ok1 = label: switch (u) {
                .a => |nothing, tag| {
                    comptime assert(nothing == {});
                    comptime assert(tag == .a);
                    try expect(@backingInt(tag) == @backingInt(@This().a));
                    continue :label .{ .d = 456 };
                },
                .b, .d => |_, tag| {
                    try expect(tag == .b or tag == .d);
                    continue :label .{ .c = 0x0F };
                },
                .e => |payload, tag| {
                    _ = &payload;
                    _ = &tag;
                    return error.AnalyzedNoreturnProng;
                },
                else => |un, tag| {
                    try expect(tag == .c);
                    try expect(un == .c);
                    if (un.c == 0xFF) continue :label .a;
                    if (un.c == 0x00) break :label false;
                    break :label true;
                },
            };
            try expect(ok1);

            const ok2 = label: switch (u) {
                inline .a, .b, .c => |payload, tag| {
                    if (@TypeOf(payload) == void) {
                        comptime assert(tag == .a);
                        continue :label .{ .b = 456 };
                    }
                    if (@TypeOf(payload) == i32) {
                        comptime assert(tag == .b);
                        continue :label .{ .d = payload };
                    }
                    if (@TypeOf(payload) == u8) {
                        comptime assert(tag == .c);
                        continue :label .{ .d = payload };
                    }
                },
                inline else => |payload, tag| {
                    if (@TypeOf(payload) == i32) comptime assert(tag == .d);
                    comptime assert(tag != .e);
                    if (payload == 0) break :label false;
                    break :label true;
                },
            };
            try expect(ok2);
        }
    };

    try U.doTheTest();
    try comptime U.doTheTest();
}

test "switch loop for error handling" {
    const Error = error{ MyError, MyOtherError };
    const S = struct {
        fn doTheTest() !void {
            try doThePayloadSwitch(123);
            try doTheErrSwitch(error.MyError);
            try doTheErrSwitch(error.MyOtherError);
        }
        fn doThePayloadSwitch(eu: Error!u32) !void {
            const x = eu catch |err| label: switch (err) {
                error.MyError => continue :label error.MyOtherError,
                error.MyOtherError => break :label 0,
            };
            try expect(x == 123);

            const y = if (eu) |payload| label: {
                break :label payload * 2;
            } else |err| label: switch (err) {
                error.MyError => continue :label error.MyOtherError,
                error.MyOtherError => break :label 0,
            };
            try expect(y == 246);
        }
        fn doTheErrSwitch(eu: Error!u32) !void {
            const x = eu catch |err| label: switch (err) {
                error.MyError => continue :label error.MyOtherError,
                error.MyOtherError => break :label 123,
            };
            try expect(x == 123);

            const y = if (eu) |payload| label: {
                break :label payload * 2;
            } else |err| label: switch (err) {
                error.MyError => continue :label error.MyOtherError,
                error.MyOtherError => break :label 123,
            };
            try expect(y == 123);
        }
    };

    try S.doTheTest();
    try comptime S.doTheTest();
}

test "switch loop with packed structs" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    const P = packed struct {
        a: u7,
        b: u20,

        fn doTheTest(p: @This()) !void {
            const result = s: switch (p) {
                .{ .a = 5, .b = 10 } => |x| x,
                else => |x| continue :s .{ .a = x.a, .b = x.b + 1 },
            };
            try expect(result == @This(){ .a = 5, .b = 10 });
        }
    };
    try P.doTheTest(.{ .a = 5, .b = 0 });
    try comptime P.doTheTest(.{ .a = 5, .b = 0 });
}

test "switch loop with packed unions" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const P = packed union {
        a: u7,
        b: i7,

        fn doTheTest(p: @This()) !void {
            const result = s: switch (p) {
                .{ .a = 10 } => |x| x,
                else => |x| continue :s .{ .b = @intCast(x.a + 1) },
            };
            try expect(result == @This(){ .b = 10 });
        }
    };
    try P.doTheTest(.{ .a = 5 });
    try comptime P.doTheTest(.{ .a = 5 });
}

test "switch loop with packed unions with OPV" {
    const P = packed union {
        a: u0,
        b: void,

        fn doTheTest(p: @This()) !void {
            var looped = false;
            s: switch (p) {
                .{ .b = {} } => |x| {
                    comptime assert(x.a == 0);
                    if (looped) break :s;
                    looped = true;
                    continue :s .{ .a = 0 };
                },
            }
        }
    };
    try P.doTheTest(.{ .a = 0 });
    try comptime P.doTheTest(.{ .a = 0 });
}

test "switch loop on large types" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        fn doTheTest(a: u128, b: i500) !void {
            label: switch (a) {
                0x0,
                0x3...0xFFFF_FFFF_FFFF_FFFF_FFFF_ABCD,
                0xFFFF_FFFF_FFFF_FFFF_FFFF_EF00,
                => return error.TestFailed,
                0xFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_0000...0xFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFF0,
                => |val| {
                    continue :label val + 1;
                },
                else => {},
            }
            label: switch (b) {
                0xFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_0000...0xFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_1234,
                => return error.TestFailed,
                0xFFFF_1234,
                0xFFFF_FFFF_FFFF_FFFF_FFFF_0123...0xFFFF_FFFF_FFFF_FFFF_FFFF_4567,
                => |val| {
                    continue :label val + 1;
                },
                else => {},
            }
        }
    };
    try S.doTheTest(0xFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FF00, 0xFFFF_FFFF_FFFF_FFFF_FFFF_4550);
    try comptime S.doTheTest(0xFFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FFFF_FF00, 0xFFFF_FFFF_FFFF_FFFF_FFFF_4550);
}

test "nested labeled switch dispatch with ranges and negative values" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        noinline fn dispatch(initial: i32) u32 {
            var count: u32 = 0;
            return state: switch (initial) {
                -9 => {
                    count += 1;
                    continue :state 1;
                },
                1...3 => |value| {
                    count += @intCast(value);
                    continue :state value + 1;
                },
                4 => inner: switch (count) {
                    6, 7 => continue :inner 12,
                    12 => break :state count + 100,
                    else => break :state 99,
                },
                else => 77,
            };
        }
    };
    try expect(S.dispatch(-9) == 107);
    try expect(S.dispatch(1) == 106);
    try expect(S.dispatch(3) == 99);
    try expect(S.dispatch(99) == 77);
}

test "dense labeled switch dispatch on bytes and enum states" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const Counts = struct { idents: u32 = 0, numbers: u32 = 0, puncts: u32 = 0, spaces: u32 = 0, other: u32 = 0 };
    const S = struct {
        const State = enum { start, ident, number, punct, space, other, done };
        /// Byte-level redispatch: `continue :byte` on dense byte cases.
        noinline fn countBytes(input: []const u8) Counts {
            var counts: Counts = .{};
            var index: usize = 0;
            byte: switch (if (input.len > 0) input[0] else 0) {
                'a'...'z', 'A'...'Z', '_' => {
                    counts.idents += 1;
                    index += 1;
                    continue :byte if (index < input.len) input[index] else 0;
                },
                '0'...'9' => {
                    counts.numbers += 1;
                    index += 1;
                    continue :byte if (index < input.len) input[index] else 0;
                },
                '+', '-', '*', '/', '(', ')', '=', ';' => {
                    counts.puncts += 1;
                    index += 1;
                    continue :byte if (index < input.len) input[index] else 0;
                },
                ' ', '\t', '\n' => {
                    counts.spaces += 1;
                    index += 1;
                    continue :byte if (index < input.len) input[index] else 0;
                },
                0 => if (index >= input.len) break :byte else {
                    counts.other += 1;
                    index += 1;
                    continue :byte if (index < input.len) input[index] else 0;
                },
                else => {
                    counts.other += 1;
                    index += 1;
                    continue :byte if (index < input.len) input[index] else 0;
                },
            }
            return counts;
        }
        /// Token-level state machine: `continue :state` on dense enum cases.
        noinline fn countTokens(input: []const u8) Counts {
            var counts: Counts = .{};
            var index: usize = 0;
            state: switch (State.start) {
                .start => {
                    if (index >= input.len) continue :state .done;
                    continue :state switch (input[index]) {
                        'a'...'z', 'A'...'Z', '_' => .ident,
                        '0'...'9' => .number,
                        '+', '-', '*', '/', '(', ')', '=', ';' => .punct,
                        ' ', '\t', '\n' => .space,
                        else => .other,
                    };
                },
                .ident => {
                    counts.idents += 1;
                    while (index < input.len) : (index += 1) switch (input[index]) {
                        'a'...'z', 'A'...'Z', '_', '0'...'9' => {},
                        else => break,
                    };
                    continue :state .start;
                },
                .number => {
                    counts.numbers += 1;
                    while (index < input.len and input[index] >= '0' and input[index] <= '9') index += 1;
                    continue :state .start;
                },
                .punct => {
                    counts.puncts += 1;
                    index += 1;
                    continue :state .start;
                },
                .space => {
                    counts.spaces += 1;
                    index += 1;
                    continue :state .start;
                },
                .other => {
                    counts.other += 1;
                    index += 1;
                    continue :state .start;
                },
                .done => {},
            }
            return counts;
        }
    };
    const input = "let x1 = (foo_bar + 42) * 7;\n\tz = x1 / 3 - y; # done @ \x00!";
    var bytes: Counts = .{};
    for (input) |byte| switch (byte) {
        'a'...'z', 'A'...'Z', '_' => bytes.idents += 1,
        '0'...'9' => bytes.numbers += 1,
        '+', '-', '*', '/', '(', ')', '=', ';' => bytes.puncts += 1,
        ' ', '\t', '\n' => bytes.spaces += 1,
        else => bytes.other += 1,
    };
    try expect(std.meta.eql(S.countBytes(input), bytes));
    try expect(std.meta.eql(S.countBytes(""), Counts{}));
    const tokens = S.countTokens(input);
    try expect(tokens.idents == 7);
    try expect(tokens.numbers == 3);
    try expect(tokens.puncts == 10);
    try expect(tokens.spaces == 19);
    try expect(tokens.other == 4);
    try expect(std.meta.eql(S.countTokens(""), Counts{}));
}

fn expectSwitchLoop(comptime T: type, comptime base: comptime_int) !void {
    const S = struct {
        noinline fn withElse(first: T) u32 {
            var count: u32 = 0;
            return state: switch (first) {
                base => {
                    count += 1;
                    continue :state base + 1;
                },
                base + 1 => {
                    count += 10;
                    continue :state base + 4;
                },
                base + 4 => {
                    count += 100;
                    continue :state base + 5;
                },
                base + 5 => {
                    count += 1000;
                    continue :state base + 7;
                },
                base + 7 => {
                    count += 10000;
                    continue :state base + 3;
                },
                else => |value| count + @as(u32, if (value == base + 3) 100000 else 7),
            };
        }
        /// The next value is only known at runtime.
        noinline fn runtime(values: []const T) u32 {
            var i: usize = 0;
            var count: u32 = 0;
            return state: switch (values[0]) {
                base, base + 2 => {
                    count += 1;
                    i += 1;
                    continue :state values[i];
                },
                base + 1, base + 6 => {
                    count += 10;
                    i += 1;
                    continue :state values[i];
                },
                base + 5 => {
                    count += 100;
                    i += 1;
                    continue :state values[i];
                },
                base + 7 => count,
                else => {
                    count += 1000;
                    i += 1;
                    continue :state values[i];
                },
            };
        }
    };
    var first: T = base;
    _ = &first;
    try expect(S.withElse(first) == 111111);
    const min = std.math.minInt(T);
    const max = std.math.maxInt(T);
    try expect(S.runtime(&.{ base, base + 6, base + 5, base + 3, base + 1, base + 2, base + 5, base + 7 }) == 1222);
    if (base != min and base + 7 != max) {
        try expect(S.runtime(&.{ base + 6, min, max, base - 1, base + 8, base, base + 7 }) == 4011);
    }
}

test "switch loop on signed and wide integers" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    try expectSwitchLoop(u3, 0);
    try expectSwitchLoop(i3, -4);
    try expectSwitchLoop(i4, -4);
    try expectSwitchLoop(i8, -128);
    try expectSwitchLoop(i8, 120);
    try expectSwitchLoop(u9, 500);
    try expectSwitchLoop(i32, -3);
    try expectSwitchLoop(i64, std.math.minInt(i64));
    try expectSwitchLoop(u64, std.math.maxInt(u64) - 7);
    try expectSwitchLoop(u65, 1);
    try expectSwitchLoop(u65, (1 << 65) - 8);
    try expectSwitchLoop(i100, -3);
    try expectSwitchLoop(u128, (1 << 64) - 2);
    try expectSwitchLoop(i200, -1);
}

test "switch loop on the results of operations on wide integers" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest; // TODO

    const S = struct {
        noinline fn few(comptime T: type, x: T, mask: T) T {
            return sw: switch (x & mask) {
                5 => continue :sw (x | mask) & 6,
                6 => |y| y + 1,
                1000 => 1,
                7 => continue :sw 5,
                else => |y| continue :sw (y & 1) + 5,
            };
        }
        noinline fn many(comptime T: type, x: T, mask: T) T {
            return sw: switch (x & mask) {
                3 => 2,
                4 => continue :sw 9,
                5 => continue :sw (x | mask) & 6,
                6 => |y| y + 1,
                7 => continue :sw 5,
                8 => 0,
                9 => 77,
                else => |y| continue :sw (y & 1) + 5,
            };
        }
    };
    inline for (.{ u65, i65, u96, u128, i128, u256 }) |T| {
        for ([_]T{ 7, 7, 7, 2, 77, 7, 7, 7, 0, 77, 7, 7 }, 0..) |r, i| {
            try expect(S.few(T, @intCast(i), 15) == 7);
            try expect(S.many(T, @intCast(i), 15) == r);
        }
    }
}

test "switch loop with a jump table and calls in the prongs" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest; // TODO

    const S = struct {
        noinline fn next(x: u64) u64 {
            return x +% 1;
        }
        // The values are in registers at the head of the loop, and on the stack after a call.
        noinline fn run(comptime T: type, comptime base: T, first: T, n: u64) u64 {
            const a = next(n);
            const b = next(a);
            const c = next(b);
            const d = next(c);
            const e = next(d);
            const f = next(e);
            const g = next(f);
            const h = next(g);
            const i = next(h);
            const j = next(i);
            const k = next(j);
            const l = next(k);
            var left: u32 = 6;
            const last = sw: switch (first) {
                base => {
                    left -= 1;
                    if (next(left) == 1) break :sw a;
                    continue :sw base + 3;
                },
                base + 1 => {
                    left -= 1;
                    if (next(left) == 1) break :sw b;
                    continue :sw base + 2;
                },
                base + 2 => {
                    left -= 1;
                    if (next(left) == 1) break :sw c;
                    continue :sw base + 4;
                },
                base + 3 => {
                    left -= 1;
                    if (next(left) == 1) break :sw d;
                    continue :sw base + 1;
                },
                else => {
                    left -= 1;
                    if (next(left) == 1) break :sw e;
                    continue :sw base;
                },
            };
            return last + 100 * (a + b + c + d + e + f + g + h + i + j + k + l);
        }
        fn check(comptime T: type, comptime base: T) !void {
            // 0, 3, 1, 2, 4, 0
            try expect(run(T, base, base, 0) == 1 + 100 * 78);
            // 1, 2, 4, 0, 3, 1
            try expect(run(T, base, base + 1, 0) == 2 + 100 * 78);
            // 4, 0, 3, 1, 2, 4
            try expect(run(T, base, base + 4, 0) == 5 + 100 * 78);
        }
    };
    try S.check(u8, 200);
    try S.check(i32, -2);
    try S.check(u32, 0xffff_0000);
    try S.check(u40, 0);
    try S.check(i48, -3);
    try S.check(u64, 0);
    try S.check(u64, 0x12_3456_7890);
    try S.check(i64, -0x12_3456_7890);
    try S.check(u128, 0);
    try S.check(u128, 1 << 100);
    try S.check(i100, -(1 << 80));
    try S.check(u200, 1 << 150);
}

test "switch loop on a wide integer with all registers in use" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest; // TODO

    const S = struct {
        noinline fn run(comptime T: type, x: T, mask: T, n: u64) u64 {
            const a = n +% 1;
            const b = a *% 3;
            const c = b +% 5;
            const d = c *% 7;
            const e = d +% 9;
            const f = e *% 11;
            const g = f +% 13;
            const h = g *% 15;
            const i = h +% 17;
            const j = i *% 19;
            const k = j +% 21;
            const l = k *% 23;
            const m = l +% 25;
            const o = m *% 27;
            const steps: u64 = sw: switch (x & mask) {
                0 => continue :sw 1,
                1 => continue :sw 2,
                2 => 20,
                else => 30,
            };
            return steps +% (a ^ b ^ c ^ d ^ e ^ f ^ g ^ h ^ i ^ j ^ k ^ l ^ m ^ o) *% 100;
        }
    };
    inline for (.{ u64, u65, i100, u128, i128, u256 }) |T| {
        const end = S.run(T, 2, 7, 1);
        try expect(S.run(T, 0, 7, 1) == end);
        try expect(S.run(T, 1, 7, 1) == end);
        try expect(S.run(T, 5, 7, 1) == end +% 10);
    }
}

test "switch loop with a jump table, all registers in use and a counter" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest; // TODO

    const S = struct {
        noinline fn run(comptime base: u64, first: u64, n: u64) u64 {
            const a = n +% 1;
            const b = a *% 3;
            const c = b +% 5;
            const d = c *% 7;
            const e = d +% 9;
            const f = e *% 11;
            const g = f +% 13;
            const h = g *% 15;
            const i = h +% 17;
            const j = i *% 19;
            const k = j +% 21;
            const l = k *% 23;
            const m = l +% 25;
            const o = m *% 27;
            var steps: u64 = 0;
            sw: switch ((first & 15) + base) {
                base => {
                    steps += 1;
                    continue :sw base + 4;
                },
                base + 1 => {
                    steps += 1;
                    continue :sw base + 3;
                },
                base + 2 => {
                    steps += 1;
                    continue :sw base + 1;
                },
                base + 3 => {
                    steps += 1;
                    if (steps < 9) continue :sw base;
                },
                base + 4 => {
                    steps += 1;
                    continue :sw base + 2;
                },
                else => steps = 100,
            }
            return steps +% (a ^ b ^ c ^ d ^ e ^ f ^ g ^ h ^ i ^ j ^ k ^ l ^ m ^ o) *% 1000;
        }
    };
    inline for (.{ 0, 1000 }) |base| {
        const rest = S.run(base, 9, 1) -% 100;
        try expect(S.run(base, 0, 1) == rest +% 10);
        try expect(S.run(base, 3, 1) == rest +% 11);
    }
}

test "switch loop with more values than registers" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO

    const S = struct {
        fn run(comptime T: type, comptime first: T, comptime is_sparse: bool, start: T) [2]u64 {
            var v: [16]u64 = undefined;
            for (&v, 0..) |*x, i| x.* = i * 77;
            var a = v[1];
            var b = v[2];
            var c = v[3];
            var d = v[4];
            var e = v[5];
            var f = v[6];
            var g = v[7];
            var h = v[8];
            var i = v[9];
            var j = v[10];
            var k = v[11];
            var l = v[12];
            var steps: u64 = 0;
            const step: T = if (is_sparse) 11 else 1;
            const result = loop: switch (start) {
                first => {
                    a +%= b *% c;
                    steps += 1;
                    continue :loop if (steps < 20) first + step * 3 else first + step * 5;
                },
                first + step => {
                    b ^= d +% e;
                    c +%= 1;
                    continue :loop first + step * 2;
                },
                first + step * 2 => {
                    d +%= f *% g;
                    e ^= a;
                    continue :loop first;
                },
                first + step * 3 => {
                    f +%= h;
                    g ^= i *% j;
                    continue :loop first + step * 4;
                },
                first + step * 4 => {
                    h +%= k ^ l;
                    i +%= 3;
                    continue :loop first + step;
                },
                first + step * 5 => {
                    j ^= a;
                    k +%= b;
                    l ^= c;
                    continue :loop first + step * 6;
                },
                else => |last| a ^ b ^ c ^ d ^ e ^ f ^ g ^ h ^ i ^ j ^ k ^ l ^ @as(u64, @intCast(last - first)),
            };
            return .{ result, steps };
        }

        fn doTheTest() !void {
            @setEvalBranchQuota(20_000);
            inline for (.{ u8, i8, u16, i16, u32, i32, u64, i64 }) |T| {
                inline for (.{ 0, std.math.minInt(T), std.math.maxInt(T) - 100 }) |first| inline for (.{ false, true }) |is_sparse| {
                    var start: T = first;
                    _ = &start;
                    const expected = comptime run(T, first, is_sparse, first);
                    const actual = run(T, first, is_sparse, start);
                    try expect(actual[0] == expected[0]);
                    try expect(actual[1] == 20);
                };
            }
        }
    };
    try S.doTheTest();
}
