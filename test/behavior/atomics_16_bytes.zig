//! Atomic operations with more than 8 bytes must not go through memory in halves. Another thread rarely gets between
//! two instructions, so here the CPU stops after each instruction and a signal handler does what that thread would do.

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const expect = std.testing.expect;

/// Only x86_64 has the flag that stops the CPU after each instruction. On aarch64, `atomics.zig` tests the values with
/// LLVM. The backend for aarch64 has no atomic loads of 16 bytes, as in Zig 0.17.1: they are a compile error.
const is_supported = builtin.os.tag == .linux and builtin.cpu.arch == .x86_64 and builtin.abi != .gnux32 and
    builtin.abi != .muslx32 and builtin.cpu.has(.x86, .cx16);

const Packed = packed struct(u128) { a: u64, b: u33, c: u31 };
const Enum = enum(u100) { _ };
const types = .{ u65, i100, u127, u128, i128, f128, Packed, Enum } ++
    // TODO: `load atomic x86_fp80` is not valid in LLVM, as in Zig 0.17.1.
    (if (builtin.zig_backend == .stage2_llvm) .{} else .{f80});

/// Only the handler and `start` use these while the CPU stops after each instruction.
const State = struct {
    value: *volatile [2]u64,
    /// The high half of the value has the highest bits of the low one.
    shift: u6,
    /// After so many, loops that wait until nobody changes the value can end.
    changes: u32,
    steps: u32,
    torn: u32,
};
var shared_state: State = undefined;
const state: *volatile State = &shared_state;

fn isWhole(value: [2]u64, shift: u6) bool {
    return value[1] == value[0] >> shift;
}

fn onStep(_: linux.SIG) callconv(.c) void {
    state.steps += 1;
    const value = state.value;
    if (!isWhole(value.*, state.shift)) state.torn += 1;
    if (state.changes == 0) return;
    state.changes -= 1;
    const low = value[0] *% 0x9e3779b97f4a7c15 +% 1;
    value[0] = low;
    value[1] = low >> state.shift;
}

noinline fn start(comptime T: type, value: *align(16) T, changes: u32) void {
    const words: *volatile [2]u64 = @ptrCast(value);
    const shift: u6 = 128 - @bitSizeOf(T);
    words.* = .{ 0x123456789abcdef1, 0x123456789abcdef1 >> shift };
    state.* = .{ .value = words, .shift = shift, .changes = changes, .steps = 0, .torn = 0 };
    asm volatile (
        \\ leaq -128(%%rsp), %%rsp
        \\ pushfq
        \\ orq $0x100, (%%rsp)
        \\ popfq
        \\ leaq 128(%%rsp), %%rsp
        ::: .{ .cc = true, .memory = true });
}

noinline fn stop() void {
    asm volatile (
        \\ leaq -128(%%rsp), %%rsp
        \\ pushfq
        \\ andq $-0x101, (%%rsp)
        \\ popfq
        \\ leaq 128(%%rsp), %%rsp
        ::: .{ .cc = true, .memory = true });
}

fn install(old: *linux.Sigaction) void {
    const action: linux.Sigaction = .{ .handler = .{ .handler = onStep }, .mask = linux.sigemptyset(), .flags = 0 };
    _ = linux.sigaction(.TRAP, &action, old);
}

fn expectWhole(value: anytype) !void {
    const T = @TypeOf(value);
    const raw: @Int(.unsigned, @bitSizeOf(T)) = switch (@typeInfo(T)) {
        .@"enum" => @backingInt(value),
        else => @bitCast(value),
    };
    try expect(state.steps > 0);
    try expect(isWhole(.{ @truncate(raw), @intCast(raw >> 64) }, 128 - @bitSizeOf(T)));
}

fn Loads(comptime T: type) type {
    return struct {
        noinline fn load(ptr: *const T) T {
            return @atomicLoad(T, ptr, .seq_cst);
        }
        noinline fn loadTo(ptr: *const T, to: *T) *const T {
            to.* = @atomicLoad(T, ptr, .monotonic);
            return ptr;
        }
        noinline fn loadBehind(ptrs: [*]const *const T, index: usize) T {
            return @atomicLoad(T, ptrs[index], .acquire);
        }
        noinline fn loadLocal() T {
            var x: T align(16) = undefined;
            start(T, &x, 1000);
            const result = @atomicLoad(T, &x, .seq_cst);
            stop();
            return result;
        }
        var global: T align(16) = undefined;
        noinline fn loadGlobal() T {
            return @atomicLoad(T, &global, .unordered);
        }
        /// Needs all registers around the load.
        noinline fn loadAmong(ptr: *const T, words: *const [12]u64, sum: *u64) T {
            var w = words.*;
            for (1..w.len) |i| w[i] +%= w[i - 1] ^ i;
            const a, const b, const c, const d, const e, const f, const g, const h, const i, const j, const k, const l = w;
            const result = @atomicLoad(T, ptr, .seq_cst);
            sum.* = (a ^ l) +% (b ^ k) *% 3 +% (c ^ j) *% 5 +% (d ^ i) *% 7 +% (e ^ h) *% 9 +% (f ^ g) *% 11 +%
                a *% b +% c *% d +% e *% f +% g *% h +% i *% j +% k *% l;
            return result;
        }
        noinline fn ignore(ptr: *const T) void {
            _ = @atomicLoad(T, ptr, .seq_cst);
        }
    };
}

test "atomic loads of more than 8 bytes in one piece" {
    if (!is_supported) return error.SkipZigTest;

    var old: linux.Sigaction = undefined;
    install(&old);
    defer _ = linux.sigaction(.TRAP, &old, null);

    inline for (types) |T| {
        const S = Loads(T);
        var x: T align(16) = undefined;
        var to: T align(16) = undefined;
        const words: [12]u64 = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12 };
        var expected_sum: u64 = undefined;
        start(T, &x, 0);
        stop();
        _ = S.loadAmong(&x, &words, &expected_sum);

        // The high half can have a single bit.
        for (0..16) |_| {
            start(T, &x, 1000);
            const loaded = S.load(&x);
            stop();
            try expectWhole(loaded);

            start(T, &x, 1000);
            const ptr = S.loadTo(&x, &to);
            stop();
            try expect(ptr == &x);
            try expectWhole(to);

            start(T, &x, 1000);
            const behind = S.loadBehind(&.{ &to, &x }, 1);
            stop();
            try expectWhole(behind);

            try expectWhole(S.loadLocal());

            start(T, &S.global, 1000);
            const global = S.loadGlobal();
            stop();
            try expectWhole(global);

            var sum: u64 = undefined;
            start(T, &x, 1000);
            const among = S.loadAmong(&x, &words, &sum);
            stop();
            try expectWhole(among);
            try expect(sum == expected_sum);

            S.ignore(&x);
        }
    }
}

test "atomic stores and exchanges of 16 bytes in one piece" {
    if (!is_supported) return error.SkipZigTest;

    var old: linux.Sigaction = undefined;
    install(&old);
    defer _ = linux.sigaction(.TRAP, &old, null);

    const S = struct {
        noinline fn store(ptr: *u128, value: u128) void {
            @atomicStore(u128, ptr, value, .seq_cst);
        }
        noinline fn storeRelaxed(ptr: *u128, value: u128) void {
            @atomicStore(u128, ptr, value, .monotonic);
        }
        noinline fn rmw(comptime op: std.lang.AtomicRmwOp, ptr: *u128, value: u128) u128 {
            return @atomicRmw(u128, ptr, op, value, .seq_cst);
        }
        noinline fn exchange(ptr: *u128, expected: u128, value: u128) ?u128 {
            return @cmpxchgStrong(u128, ptr, expected, value, .seq_cst, .seq_cst);
        }
    };
    const whole = 7 << 64 | 7;
    var x: u128 align(16) = undefined;
    for (0..16) |_| {
        // The handler finds halves in memory.
        start(u128, &x, 0);
        S.store(&x, whole);
        S.storeRelaxed(&x, whole << 1);
        const last = S.rmw(.Xchg, &x, whole);
        stop();
        try expect(last == whole << 1 and x == whole);
        try expect(state.steps > 0 and state.torn == 0);

        inline for (.{
            .{ .Xchg, whole }, .{ .Add, 0 },                      .{ .Sub, 0 }, .{ .And, std.math.maxInt(u128) },
            .{ .Or, 0 },       .{ .Nand, std.math.maxInt(u128) }, .{ .Xor, 0 }, .{ .Min, std.math.maxInt(u128) },
            .{ .Max, 0 },
        }) |case| {
            start(u128, &x, 200);
            const before = S.rmw(case[0], &x, case[1]);
            stop();
            try expectWhole(before);
            try expect(state.torn == 0);
        }

        start(u128, &x, 200);
        const found = S.exchange(&x, 0, 0);
        stop();
        try expectWhole(found.?);
        try expect(state.torn == 0);
    }
}
