//! Values that stay in registers or have a single stack slot: slices kept in
//! two registers, call arguments moved straight between registers, and named
//! values that are spilled to the slot where the debugger finds them.
//! Expected results are computed at comptime by the same functions where possible.

const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualSlices = std.testing.expectEqualSlices;

noinline fn mix(a: u64, b: u64, c: u64, d: u64) u64 {
    return a *% 3 +% (b ^ 0x55) *% 5 +% (c +% 7) *% 11 +% (d *% d);
}

noinline fn rotateArgs(a: u64, b: u64, c: u64, d: u64) u64 {
    return mix(b, c, d, a);
}
noinline fn reverseArgs(a: u64, b: u64, c: u64, d: u64) u64 {
    return mix(d, c, b, a);
}
noinline fn swapTwoArgs(a: u64, b: u64, c: u64, d: u64) u64 {
    return mix(b, a, c, d);
}
noinline fn shiftArgs(a: u64, b: u64, c: u64) u64 {
    return mix(1, a, b, c);
}
noinline fn repeatArg(a: u64, b: u64) u64 {
    return mix(b, b, a, a);
}
noinline fn argsUsedAfter(a: u64, b: u64, c: u64, d: u64) u64 {
    const first = mix(b, a, d, c);
    return first ^ mix(a, b, c, d) ^ mix(d, d, a, b) +% a +% b *% c -% d;
}

test "call arguments permuted between parameter registers" {
    inline for (.{ rotateArgs, reverseArgs, swapTwoArgs, argsUsedAfter }) |f| {
        try expectEqual(comptime f(1, 20, 300, 4000), f(1, 20, 300, 4000));
    }
    try expectEqual(comptime shiftArgs(1, 20, 300), shiftArgs(1, 20, 300));
    try expectEqual(comptime repeatArg(1, 20), repeatArg(1, 20));
}

noinline fn mixKinds(s: []const u8, a: u8, x: f32, b: i16, t: []const u8, y: f64, flag: bool) f64 {
    var sum: f64 = @floatFromInt(s.len * 1000 + t.len * 100 + a);
    for (s, 0..) |c, i| sum += @floatFromInt(c * (i + 1));
    for (t, 0..) |c, i| sum -= @floatFromInt(c * (i + 2));
    return if (flag) sum + x - y * @as(f64, @floatFromInt(b)) else -sum;
}
noinline fn swapKinds(s: []const u8, a: u8, x: f32, b: i16, t: []const u8, y: f64, flag: bool) f64 {
    return mixKinds(t, a +% 1, @floatCast(y), b, s, x, !flag);
}
noinline fn swapHalves(ptr: [*]const u8, len: usize, s: []const u8) u64 {
    return sliceAndTwo(s, len, ptr);
}
noinline fn sliceAndTwo(s: []const u8, len: usize, ptr: [*]const u8) u64 {
    return s.len * 1000 + len * 10 + ptr[len - 1] + s[0];
}

test "slice, float and small integer arguments permuted" {
    try expectEqual(comptime swapKinds("abc", 255, 1.5, -3, "defgh", 2.25, false), swapKinds("abc", 255, 1.5, -3, "defgh", 2.25, false));
    try expectEqual(comptime swapKinds("abc", 7, 1.5, -3, "", 2.25, true), swapKinds("abc", 7, 1.5, -3, "", 2.25, true));
    try expectEqual(3 * 1000 + 2 * 10 + 'y' + 'a', swapHalves("xy", 2, "abc"));
}

fn cAdd(a: i8, b: u16, c: i32, d: bool, e: u64, f: i64) callconv(.c) i64 {
    return a + @as(i64, b) * 2 + c + @intFromBool(d) + @as(i64, @intCast(e)) - f;
}
noinline fn callC(f: i64, d: bool, c: i32, a: i8, e: u64, b: u16) i64 {
    return cAdd(a, b, c, d, e, f);
}
fn callZigFromC(a: u64, b: u64, c: u64, d: u64) callconv(.c) u64 {
    return mix(d, a, b, c);
}

test "arguments moved between calling conventions" {
    try expectEqual(@as(i64, -100 + 130000 - 5 + 1 + 40 - 9), callC(9, true, -5, -100, 40, 65000));
    try expectEqual(mix(4, 1, 2, 3), callZigFromC(1, 2, 3, 4));
}

noinline fn callThroughPointer(f: *const fn (u64, u64, u64, u64) u64, a: u64, b: u64) u64 {
    return f(b, a, b, a);
}

test "call through a function pointer passed in a parameter register" {
    try expectEqual(mix(2, 1, 2, 1), callThroughPointer(&mix, 1, 2));
}

const Lists = struct {
    prefix: u32,
    a: []const u32,
    b: []u32,
    lengths: [3]usize = @splat(0),
};

noinline fn sliceFields(l: *Lists, which: bool, n: usize) usize {
    const s = if (which) l.a else l.b;
    l.a = l.b[0..n];
    l.a.len -= 1;
    const t = l.a;
    l.lengths = .{ s.len, t.len, l.b.len };
    l.b = l.b[1..];
    return s.len * 100 + t.len * 10 + l.b.len + s[0] + t[t.len - 1];
}

test "slices loaded right after their length or pointer was stored" {
    var items: [6]u32 = .{ 1, 2, 3, 4, 5, 6 };
    var l: Lists = .{ .prefix = 9, .a = &.{ 7, 8 }, .b = &items };
    try expectEqual(@as(usize, 200 + 30 + 5 + 7 + 3), sliceFields(&l, true, 4));
    try expectEqualSlices(usize, &.{ 2, 3, 6 }, &l.lengths);
    try expectEqual(@as(usize, 500 + 10 + 4 + 2 + 2), sliceFields(&l, false, 2) + 0 * l.prefix);
}

noinline fn manySlices(all: *const [9][]const u8, order: []const u8) u64 {
    const a = all[order[0]];
    const b = all[order[1]];
    const c = all[order[2]];
    const d = all[order[3]];
    const e = all[order[4]];
    const f = all[order[5]];
    const g = all[order[6]];
    const h = all[order[7]];
    const i = all[order[8]];
    var hash: u64 = 0;
    for ([_][]const u8{ a, b, c, d, e, f, g, h, i }) |s| {
        hash = hash *% 31 +% s.len;
        for (s) |byte| hash = hash *% 31 +% byte;
    }
    return hash +% a.len +% i.len *% @intFromPtr(b.ptr - @intFromPtr(b.ptr) + 1);
}

test "more slices than register pairs" {
    const all: [9][]const u8 = .{ "", "a", "bc", "def", "ghij", "klmno", "pqrstu", "vwxyz01", "23456789" };
    const order = [_]u8{ 8, 0, 7, 1, 6, 2, 5, 3, 4 };
    var expected: u64 = 0;
    for (order) |index| {
        expected = expected *% 31 +% all[index].len;
        for (all[index]) |byte| expected = expected *% 31 +% byte;
    }
    try expectEqual(expected +% 8 +% 4, manySlices(&all, &order));
}

noinline fn optionalSlice(s: ?[]const u8, e: anyerror![]const u16) usize {
    const n = if (s) |x| x.len + x[0] else 1;
    const m = if (e) |x| x.len + x[0] else |err| @intFromBool(err == error.Nope);
    return n * 1000 + m;
}

test "slices unwrapped from optionals and error unions" {
    try expectEqual(@as(usize, (2 + 'x') * 1000 + 3 + 500), optionalSlice("xy", &.{ 500, 1, 2 }));
    try expectEqual(@as(usize, 1001), optionalSlice(null, error.Nope));
}

noinline fn get(x: u64) u64 {
    return x *% 3 +% 1;
}

/// The names give `a`, `b` and `c` a slot. Operations that consume them must not modify it, and
/// each path to a merge must have written it.
noinline fn namedValues(n: u64, which: u8) [4]u64 {
    const a = get(n);
    const b = get(a);
    const alias = a;
    const c = switch (which) {
        0 => a +% 1,
        1 => blk: {
            const inner = b;
            if (inner % 2 == 0) break :blk get(inner);
            const more = inner -% alias;
            break :blk more;
        },
        2 => blk: {
            for (0..3) |i| if (get(i +% b) % 5 == 0) break :blk a +% i;
            break :blk get(alias);
        },
        else => b,
    };
    const d = b +% 1;
    const e = d ^ c;
    return .{ get(a), d, e +% alias, get(c) };
}

test "named values consumed by later operations" {
    inline for (.{ 0, 1, 2, 7, 1 << 63 }) |n| inline for (.{ 0, 1, 2, 3 }) |which| {
        try expectEqual(comptime namedValues(n, which), namedValues(n, which));
    };
}

noinline fn namedInLoop(items: []const u32, limit: u32) [3]u32 {
    var sum: u32 = 0;
    var skipped: u32 = 0;
    var last: u32 = 0;
    for (items, 0..) |item, i| {
        const x = @as(u32, @truncate(get(item)));
        const name = item;
        if (x > limit) {
            const copy = name;
            skipped += @truncate(get(copy));
            continue;
        }
        const y = x +% @as(u32, @intCast(i));
        last = @truncate(get(y));
        sum +%= y ^ name ^ last;
    }
    return .{ sum, skipped, last };
}

test "named values in loops with calls" {
    const items = [_]u32{ 5, 1, 9, 200, 3, 4, 77 };
    try expectEqual(comptime namedInLoop(&items, 100), namedInLoop(&items, 100));
}

noinline fn stackArgs(a: u64, b: u64, c: u64, d: u64, e: u64, f: u64, g: u64, h: u64, i: u64, j: u8, k: []const u8) u64 {
    const x = i +% 1;
    const y = @as(u64, j) *% 2;
    const z = k.len +% i;
    return mix(x, y, z, i) +% mix(i, j, k.len, k[0]) +% (a ^ b ^ c ^ d ^ e ^ f ^ g ^ h);
}

test "arguments passed on the stack stay unmodified" {
    try expectEqual(comptime stackArgs(1, 2, 3, 4, 5, 6, 7, 8, 90, 10, "hi"), stackArgs(1, 2, 3, 4, 5, 6, 7, 8, 90, 10, "hi"));
}

noinline fn wideNamed(p: *const [4]u64, q: *const [4]u64) [4]u64 {
    const a = p.*;
    const b = q.*;
    const va: @Vector(4, u64) = a;
    const vb: @Vector(4, u64) = b;
    const sum = va +% vb;
    const twice = sum +% sum;
    const mixed = twice ^ va;
    const big: u256 = @bitCast(p.*);
    const bigger = big +% 1;
    const biggest = bigger *% 3;
    return .{ mixed[0], twice[1] +% sum[1], @truncate(biggest >> 64), @truncate(bigger) };
}

test "wide named values consumed by later operations" {
    const p = [4]u64{ std.math.maxInt(u64), 2, 3, 4 };
    const q = [4]u64{ 10, 20, 30, 40 };
    const r = wideNamed(&p, &q);
    try expectEqual(@as(u64, 18) ^ std.math.maxInt(u64), r[0]);
    try expectEqual(@as(u64, 66), r[1]);
    try expectEqual(@as(u64, @truncate((@as(u256, @bitCast(p)) +% 1) *% 3 >> 64)), r[2]);
    try expectEqual(@as(u64, 0), r[3]);
}

/// `a` and `b` die in the same parameter register in one branch, and are used in the others.
noinline fn argsDieInBranch(n: u64, which: u8) u64 {
    const a = get(n);
    const b = get(n +% 1);
    const c = get(n +% 2);
    if (which == 0) {
        const x = get(a);
        const y = get(b);
        return x -% y +% get(c);
    } else if (which == 1) {
        return mix(c, a, b, 1);
    }
    return switch (which) {
        2 => get(c) +% get(b) *% get(a),
        3 => a ^ b *% c,
        else => a +% (if (n > 3) get(b) else mix(1, b, 2, c)) -% c,
    };
}

test "arguments that die in one branch and are used in another" {
    inline for (.{ 0, 1, 9 }) |n| inline for (.{ 0, 1, 2, 3, 4 }) |which| {
        try expectEqual(comptime argsDieInBranch(n, which), argsDieInBranch(n, which));
    };
}

fn clobberCalleeSaved(x: u64) callconv(.c) u64 {
    if (builtin.cpu.arch != .x86_64 or builtin.zig_backend == .stage2_c) return get(x);
    asm volatile (
        \\ xorl %%r12d, %%r12d
        \\ xorl %%r13d, %%r13d
        \\ xorl %%r14d, %%r14d
        \\ xorl %%r15d, %%r15d
        :
        : [x] "{rax}" (x),
        : .{ .r12 = true, .r13 = true, .r14 = true, .r15 = true, .cc = true });
    return get(x);
}

noinline fn loopOverClobbers(n: u64) u64 {
    var sum: u64 = 1;
    var i: u64 = 0;
    var product: u64 = 1;
    var last: ?*const u64 = null;
    const seven: u64 = 7;
    while (i < n) : (i += 1) {
        sum +%= clobberCalleeSaved(i) *% product;
        product *%= 3;
        if (i == 2) last = &seven;
    }
    return sum +% product +% i +% if (last) |ptr| ptr.* else 0;
}

test "locals in loops around calls that use every callee-saved register" {
    var sum: u64 = 1;
    var product: u64 = 1;
    for (0..5) |i| {
        sum +%= (i * 3 + 1) *% product;
        product *%= 3;
    }
    try expectEqual(sum +% product +% 5 +% 7, loopOverClobbers(5));
}

fn sumLoop(comptime cc: std.lang.CallingConvention) type {
    return struct {
        fn f(items: [*]const u32, len: usize, depth: u32) callconv(cc) u64 {
            var sum: u64 = 0;
            var i: usize = 0;
            while (i < len) : (i += 1) {
                sum += items[i];
                if (i == 1 and depth > 0) sum += f(items, len, depth - 1);
            }
            return sum;
        }
    };
}

test "locals in loops of functions with other calling conventions" {
    const items = [_]u32{ 1, 2, 3, 4 };
    var i: usize = 0;
    var total: u64 = 0;
    while (i < 3) : (i += 1) {
        total += sumLoop(.c).f(&items, items.len, 2);
        if (builtin.cpu.arch == .x86_64 and builtin.zig_backend != .stage2_c) {
            total += sumLoop(.{ .x86_64_sysv = .{} }).f(&items, items.len, 1);
            total += sumLoop(.{ .x86_64_win = .{} }).f(&items, items.len, 1);
        } else total += 40;
    }
    try expectEqual(@as(u64, 3 * (30 + 40)), total);
}

noinline fn runMachine(code: []const u8) error{ Bad, End }!i64 {
    var acc: i64 = 0;
    var pc: usize = 0;
    var steps: u16 = 0;
    errdefer acc = -1;
    run: switch (code[0]) {
        '+' => {
            acc += 1;
            pc += 1;
            steps += 1;
            continue :run code[pc];
        },
        'd' => {
            acc *= 2;
            pc += 1;
            steps += 1;
            continue :run code[pc];
        },
        'j' => {
            pc = try target(code, pc);
            steps += 1;
            continue :run code[pc];
        },
        '.' => return acc * 1000 + steps,
        else => return error.Bad,
    }
}
noinline fn target(code: []const u8, pc: usize) error{End}!usize {
    const next = pc + code[pc + 1] - '0';
    return if (next < code.len) next else error.End;
}

test "locals in labeled switch loops and error paths" {
    try expectEqual(comptime runMachine("++d+j4??dd."), runMachine("++d+j4??dd."));
    try expectEqual(error.Bad, runMachine("++x"));
    try expectEqual(error.End, runMachine("+j9."));
}

noinline fn addressTaken(n: u32) u32 {
    var plain: u32 = 0;
    var pointed: u32 = 1;
    var i: u32 = 0;
    const ptr = &pointed;
    while (i < n) : (i += 1) {
        ptr.* += i;
        plain += pointed;
        bump(if (i % 2 == 0) &pointed else &i);
    }
    return plain * 100 + pointed;
}
noinline fn bump(p: *u32) void {
    p.* += 1;
}

test "locals in loops whose address is taken" {
    try expectEqual(comptime addressTaken(9), addressTaken(9));
}

// The functions below keep more values than there are registers, among them pointers to fields.
// Such a pointer is a register plus an offset, so spilling it needs a scratch register.
const Fields = struct { a: u64, b: u64, c: u32, d: u32, e: u64, f: u32, g: u32 };
const fields_1: Fields = .{ .a = 1, .b = 2, .c = 3, .d = 4, .e = 5, .f = 6, .g = 7 };
const fields_2: Fields = .{ .a = 21, .b = 22, .c = 23, .d = 24, .e = 25, .f = 26, .g = 27 };
const numbers: [8]u64 = .{ 11, 12, 13, 14, 15, 16, 17, 18 };

noinline fn useFields1(a0: *const u32, a1: *const u64, a2: u64, a3: *const u64, a4: *const u64, a5: *const u32, a6: *const u32, a7: *const u32) u64 {
    return a0.* *% 3 +% a1.* *% 5 +% a2 *% 7 +% a3.* *% 9 +% a4.* *% 11 +% a5.* *% 13 +% a6.* *% 15 +% a7.* *% 17;
}
noinline fn shuffleFieldPointers1(g: *const Fields, p: *const [8]u64) u64 {
    const q1 = &g.a;
    const q6 = &g.a;
    const q0 = &g.g;
    const q4 = &g.d;
    const x1 = p[1];
    const q5 = &g.f;
    const q7 = &g.g;
    const x4 = p[4];
    const x3 = p[3];
    const x2 = p[2];
    const x0 = p[0];
    const q3 = &g.c;
    const q2 = &g.d;
    const r = useFields1(q4, q6, x3, q1, &g.e, q3, q2, q5);
    return r +% x0 *% 5 +% x1 *% 33 +% x2 *% 55 +% x4 *% 57 +% q0.* *% 94 +% q3.* *% 37 +% q4.* *% 41 +% q7.* *% 3;
}

noinline fn useFields2(a0: *const u64, a1: u64, a2: u64, a3: u64, a4: u64, a5: *const u64, a6: *const u32, a7: *const u64) u64 {
    return a0.* *% 3 +% a1 *% 5 +% a2 *% 7 +% a3 *% 9 +% a4 *% 11 +% a5.* *% 13 +% a6.* *% 15 +% a7.* *% 17;
}
noinline fn shuffleFieldPointers2(g: *const Fields, p: *const [8]u64) u64 {
    const x7 = p[7];
    const x5 = p[5];
    const x0 = p[0];
    const x2 = p[2];
    const q0 = &g.c;
    const q1 = &g.d;
    const x1 = p[1];
    const x4 = p[4];
    const x6 = p[6];
    const x3 = p[3];
    const r = useFields2(&g.a, x6, x3, x7, x2, &g.a, q0, &g.e);
    return r +% x0 *% 95 +% x1 *% 53 +% x4 *% 96 +% x5 *% 89 +% q1.* *% 40;
}

test "call arguments change registers while all registers are in use" {
    try expectEqual(comptime shuffleFieldPointers1(&fields_1, &numbers), shuffleFieldPointers1(&fields_1, &numbers));
    try expectEqual(comptime shuffleFieldPointers2(&fields_1, &numbers), shuffleFieldPointers2(&fields_1, &numbers));
}

noinline fn useBytes(a: u8, b: u8, c: *const u32, d: *const u64, e: *const u32, f: *const u64, g: *const u32, h: u64) u64 {
    return a +% @as(u64, b) *% 1000 +% c.* *% 3 +% d.* *% 5 +% e.* *% 7 +% f.* *% 11 +% g.* *% 13 +% h *% 17;
}
noinline fn truncateTwice1(g: *const Fields, k: *const Fields, p: *const [8]u64) u64 {
    const v0 = g.d;
    const x5 = p[5];
    const q0 = &k.f;
    const q1 = &g.g;
    const x3 = p[3];
    const q2 = &g.f;
    const x0 = p[0];
    const x4 = p[4];
    const x2 = p[2];
    const r1 = &g.b;
    const x1 = p[1];
    const r0 = &g.b;
    const s = useBytes(@truncate(v0), @truncate(v0), q0, r0, q1, r1, q2, x0);
    return s +% x0 *% 3 +% x1 *% 5 +% x2 *% 7 +% x3 *% 9 +% x4 *% 11 +% x5 *% 13 +%
        @as(u64, v0) *% 5 +% q0.* +% r1.* +% g.c +% k.d;
}
noinline fn truncateTwice2(g: *const Fields, k: *const Fields, p: *const [8]u64) u64 {
    const v0 = g.d;
    const v2 = k.g;
    const v1 = g.g;
    const q0 = &g.f;
    const r0 = &k.e;
    const x0 = p[0];
    const x3 = p[3];
    const x4 = p[4];
    const x2 = p[2];
    const q2 = &k.f;
    const x1 = p[1];
    const r1 = &k.b;
    const q1 = &g.f;
    const s = useBytes(@truncate(v0), @truncate(v0), q0, r0, q1, r1, q2, x0);
    return s +% x0 *% 3 +% x1 *% 5 +% x2 *% 7 +% x3 *% 9 +% x4 *% 11 +%
        @as(u64, v0) *% 5 +% @as(u64, v1) *% 7 +% @as(u64, v2) *% 9 +% q0.* +% r1.* +% g.c +% k.d;
}

test "copying an operand while all registers are in use" {
    try expectEqual(
        comptime truncateTwice1(&fields_1, &fields_2, &numbers),
        truncateTwice1(&fields_1, &fields_2, &numbers),
    );
    try expectEqual(
        comptime truncateTwice2(&fields_1, &fields_2, &numbers),
        truncateTwice2(&fields_1, &fields_2, &numbers),
    );
}

// The x86_64 backend first keeps the locals of these loops in registers. The 128-bit operations
// need so many registers that it then has to generate the functions again without that.
noinline fn saturateInLoop(start: i128, n: u64) u64 {
    var i: u64 = 0;
    var odd: u64 = 1;
    var sum: u64 = 0;
    var last: u64 = 0;
    var acc: i128 = start;
    while (i < n) : (i += 1) {
        acc = acc *| (@as(i128, odd) - 6);
        last = @truncate(@as(u128, @bitCast(acc)) >> 32);
        sum = sum *% 31 +% last +% odd;
        odd += 2;
    }
    return sum ^ last ^ odd ^ i;
}
noinline fn overflowInLoop(start: i128, n: u64) u64 {
    var i: u64 = 0;
    var odd: u64 = 1;
    var sum: u64 = 0;
    var overflows: u64 = 0;
    var acc: i128 = start;
    while (i < n) : (i += 1) {
        const r = @mulWithOverflow(acc, @as(i128, odd) - 6);
        acc = r[0];
        overflows += r[1];
        sum = sum *% 31 +% @as(u64, @truncate(@as(u128, @bitCast(acc)) >> 32)) +% odd;
        odd += 2;
    }
    return sum ^ (overflows << 40) ^ odd ^ i;
}

test "locals in loops with operations that need many registers" {
    try expectEqual(comptime saturateInLoop(-12345678901234567, 40), saturateInLoop(-12345678901234567, 40));
    try expectEqual(comptime overflowInLoop(-12345678901234567, 40), overflowInLoop(-12345678901234567, 40));
}

/// Runs `body` while `count` values are only in registers, or wherever the compiler puts them if there are
/// more values than registers. Returns whether all of them are still the same afterwards.
inline fn whileHolding(
    comptime count: usize,
    values: *const volatile [16]u64,
    out: *volatile [16]u64,
    arg: anytype,
    comptime body: anytype,
) @typeInfo(@TypeOf(body)).@"fn".return_type.? {
    if (count == 0) return body(arg);
    const value = values[count - 1];
    const result = whileHolding(count - 1, values, out, arg, body);
    out[count - 1] = value;
    return result;
}

fn testHolding(arg: anytype, comptime body: anytype, expected: anytype) !void {
    const S = struct {
        noinline fn call(comptime count: usize, values: *const volatile [16]u64, out: *volatile [16]u64, a: @TypeOf(arg)) @TypeOf(expected) {
            return whileHolding(count, values, out, a, body);
        }
    };
    var values: [16]u64 = undefined;
    for (&values, 0..) |*value, i| value.* = @as(u64, i + 1) *% 0x9e3779b97f4a7c15;
    inline for (0..values.len + 1) |count| {
        var out: [16]u64 = @splat(0);
        try expectEqual(expected, S.call(count, &values, &out, arg));
        for (values[0..count], out[0..count]) |value, copy| try expectEqual(value, copy);
    }
}

test "constant slice as the other result of a block while all registers are in use" {
    const S = struct {
        const other: []const u8 = "none";
        inline fn orElse(q: *const ?[]const u8) []const u8 {
            return q.* orelse other;
        }
        inline fn caught(q: *const anyerror![]const u8) []const u8 {
            return q.* catch other;
        }
        inline fn chosen(q: *const struct { []const u8, u8 }) []const u8 {
            return switch (q[1]) {
                0 => q[0],
                1 => other,
                else => "more",
            };
        }
    };
    var opt: ?[]const u8 = null;
    try testHolding(&opt, S.orElse, S.other);
    opt = "some";
    try testHolding(&opt, S.orElse, @as([]const u8, opt.?));
    var eu: anyerror![]const u8 = error.Failed;
    try testHolding(&eu, S.caught, S.other);
    eu = "some";
    try testHolding(&eu, S.caught, @as([]const u8, eu catch unreachable));
    var pair: struct { []const u8, u8 } = .{ "some", 1 };
    try testHolding(&pair, S.chosen, S.other);
    pair[1] = 0;
    try testHolding(&pair, S.chosen, pair[0]);
}

test "constant integer of two registers as the other result of a block while all registers are in use" {
    const S = struct {
        fn of(comptime T: type) type {
            return struct {
                const other: T = @truncate(0x123456789abcdef0fedcba9876543210);
                inline fn orElse(q: *const ?T) T {
                    return q.* orelse other;
                }
                inline fn chosen(q: *const struct { T, u8 }) T {
                    return if (q[1] == 0) q[0] +% 1 else other;
                }
            };
        }
    };
    inline for (.{ u65, u100, u128 }) |T| {
        const other = S.of(T).other;
        var opt: ?T = null;
        try testHolding(&opt, S.of(T).orElse, other);
        opt = 7 << 62;
        try testHolding(&opt, S.of(T).orElse, @as(T, 7 << 62));
        var pair: struct { T, u8 } = .{ 7 << 62, 1 };
        try testHolding(&pair, S.of(T).chosen, other);
        pair[1] = 0;
        try testHolding(&pair, S.of(T).chosen, @as(T, (7 << 62) + 1));
    }
}

test "optionals and error unions as the results of a block while all registers are in use" {
    const S = struct {
        const other: ?[]const u8 = "none";
        const no: anyerror!u64 = error.Failed;
        const yes: ?u64 = 0x123456789abcdef0;
        inline fn optSlice(q: *const struct { ?[]const u8, u8 }) ?[]const u8 {
            return if (q[1] == 0) q[0] else other;
        }
        inline fn errorUnion(q: *const struct { anyerror!u64, u8 }) anyerror!u64 {
            return if (q[1] == 0) q[0] else no;
        }
        inline fn optInt(q: *const struct { ?u64, u8 }) ?u64 {
            return if (q[1] == 0) q[0] else yes;
        }
    };
    var opt_slice: struct { ?[]const u8, u8 } = .{ null, 1 };
    try testHolding(&opt_slice, S.optSlice, S.other);
    var eu: struct { anyerror!u64, u8 } = .{ 5, 1 };
    try testHolding(&eu, S.errorUnion, S.no);
    var opt_int: struct { ?u64, u8 } = .{ null, 1 };
    try testHolding(&opt_int, S.optInt, S.yes);
}

test "constant condition of a labeled switch while all registers are in use" {
    const S = struct {
        inline fn wide(q: *const struct { u128, u32 }) u32 {
            var steps: u32 = 0;
            return sw: switch (q[0]) {
                0 => {
                    steps += q[1];
                    continue :sw 1 << 100;
                },
                1 << 100 => {
                    steps += 10 * q[1];
                    continue :sw 0xffff_ffff_ffff_ffff_0000_0000_0000_0001;
                },
                0xffff_ffff_ffff_ffff_0000_0000_0000_0001 => steps,
                else => 0,
            };
        }
    };
    var start: struct { u128, u32 } = .{ 0, 3 };
    try testHolding(&start, S.wide, @as(u32, 33));
}

test "integer of two registers to a vector register while all registers are in use" {
    const S = struct {
        inline fn float(q: *const struct { u128, u128, u8 }) f128 {
            const sum = q[0] +% q[1];
            return if (q[2] == 0) @bitCast(sum) else 1.5;
        }
        inline fn vector(q: *const struct { u128, u128, u8 }) @Vector(4, u32) {
            const sum = q[0] +% q[1];
            return if (q[2] == 0) @bitCast(sum) else .{ 1, 2, 3, 4 };
        }
    };
    var q: struct { u128, u128, u8 } = .{ 0x3fff << 112, 1 << 111, 0 };
    try testHolding(&q, S.float, @as(f128, 1.5));
    try testHolding(&q, S.vector, @as(@Vector(4, u32), @bitCast(q[0] + q[1])));
    q[2] = 1;
    try testHolding(&q, S.float, @as(f128, 1.5));
    try testHolding(&q, S.vector, @as(@Vector(4, u32), .{ 1, 2, 3, 4 }));
}

test "setting memory with a runtime length while all registers are in use" {
    const S = struct {
        const Arg = struct { buffer: [40]u8, start: usize, end: usize, byte: u8 };
        inline fn sum(q: *const Arg, less: bool) u64 {
            var result: u64 = @intFromBool(less);
            for (&q.buffer) |byte| result = result *% 31 +% byte;
            return result;
        }
        inline fn constant(q: *Arg) u64 {
            const less = q.start < q.end;
            @memset(q.buffer[q.start..q.end], 0xaa);
            return sum(q, less);
        }
        inline fn runtime(q: *Arg) u64 {
            const less = q.start < q.end;
            @memset(q.buffer[q.start..q.end], q.byte);
            return sum(q, less);
        }
    };
    for ([_]usize{ 0, 1, 2, 3, 4, 7, 8, 12, 16, 17, 30 }) |len| {
        var arg: S.Arg = .{ .buffer = @splat(3), .start = 5, .end = 5 + len, .byte = 0xaa };
        var expected = arg;
        for (expected.buffer[5..][0..len]) |*byte| byte.* = 0xaa;
        try testHolding(&arg, S.constant, S.sum(&expected, len > 0));
        for (&arg.buffer, &expected.buffer) |a, b| try expectEqual(b, a);
        arg.buffer = @splat(3);
        try testHolding(&arg, S.runtime, S.sum(&expected, len > 0));
        for (&arg.buffer, &expected.buffer) |a, b| try expectEqual(b, a);
    }
}

test "slices kept over loops and branches while other registers are in use" {
    const S = struct {
        const Arg = struct { a: []const u8, b: []const u8, wide: u128, steps: u32 };
        noinline fn weigh(a: u64, b: u64, c: u64) u64 {
            return a *% 31 +% b *% 7 +% c;
        }
        /// Each round leaves both slices in registers on one path and calls a function on the other.
        inline fn inLoop(q: *const Arg) u64 {
            const a, const b = .{ q.a, q.b };
            var sum: u64 = 1;
            var i: usize = 0;
            while (i < q.steps) : (i += 1) {
                if (a[i % a.len] == b[i % b.len]) {
                    sum = weigh(sum, a.len, b.len);
                } else sum +%= a[i % a.len] *% (b.len +% i);
            }
            return sum +% a.len +% b[b.len - 1];
        }
        /// One path needs only the length again, the other one only the pointer.
        inline fn inBranch(q: *const Arg) u64 {
            const a, const b = .{ q.a, q.b };
            const first = if (q.steps > 20)
                weigh(a.len, a[0], b.len)
            else if (q.steps > 10)
                a[a.len - 1] +% b[0]
            else
                b.len *% 3;
            return first +% a.len +% b.len *% 5 +% a[1] +% b[1];
        }
        /// The other part of the state is an integer that needs two registers as well.
        inline fn wideInLoop(q: *const Arg) u64 {
            const a = q.a;
            var wide = q.wide;
            var i: usize = 0;
            while (i < q.steps) : (i += 1) {
                switch (a[i % a.len] & 3) {
                    0 => wide +%= a.len,
                    1 => wide = (wide << 3) ^ weigh(i, a.len, a[0]),
                    2 => wide = std.math.rotl(u128, wide, i & 127),
                    else => continue,
                }
            }
            return @truncate(wide ^ (wide >> 64) ^ a.len);
        }
        inline fn sliceOfSlice(q: *const Arg) u64 {
            var rest = q.a;
            const b = q.b;
            var sum: u64 = 0;
            while (rest.len > 0) {
                const n = @min(rest.len, 1 + b[@intCast(sum % b.len)] % 3);
                sum = if (rest[0] % 2 == 0) weigh(sum, rest[0], rest.len) else sum +% rest[n - 1];
                rest = rest[n..];
            }
            return sum +% b.len;
        }
    };
    const text = "registers and slots, slots and registers";
    inline for (.{ S.inLoop, S.inBranch, S.wideInLoop, S.sliceOfSlice }) |f| inline for (.{ 0, 7, 15, 40 }) |steps| {
        const arg: S.Arg = .{ .a = text, .b = text[4..30], .wide = 0x0123_4567_89ab_cdef_fedc_ba98_7654_3210, .steps = steps };
        const expected = comptime expected: {
            @setEvalBranchQuota(20_000);
            break :expected f(&arg);
        };
        var runtime = arg;
        _ = &runtime;
        try testHolding(&runtime, f, expected);
    };
}
