//! Conversions between arrays and vectors, for elements that have the same layout in both and for
//! elements that do not, without touching the memory next to the array.

const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;

const max_len = 33;

fn Convert(comptime T: type, comptime len: usize) type {
    return struct {
        const Array = [len]T;
        const Vector = @Vector(len, T);

        noinline fn toVector(p: *const Array) Vector {
            const array = p.*;
            return array;
        }

        noinline fn fromVector(p: *Array, v: Vector) void {
            p.* = v;
        }

        noinline fn both(dst: *Array, src: *const Array) void {
            const v: Vector = src.*;
            dst.* = v;
        }

        /// With other locals before and after, and the vector in use after the conversion.
        noinline fn locals(src: *const Array, other: *const Array) !void {
            var a: Array = other.*;
            var b: Array = src.*;
            var c: Array = other.*;
            _ = .{ &a, &b, &c };
            const v: Vector = b;
            b = other.*;
            const w: Vector = c;
            c = v;
            const d: Array = w;
            a = v;
            for (0..len) |i| {
                try expect(a[i] == src[i] and c[i] == src[i]);
                try expect(b[i] == other[i] and d[i] == other[i]);
            }
        }

        fn check(guard: []align(std.heap.page_size_min) u8) !void {
            var values: [2 * max_len + 8]T = undefined;
            for (&values, 0..) |*value, i| value.* = element(T, i);

            // In the middle of an array, also at addresses that are not a multiple of the vector's alignment.
            for (0..3) |start| {
                var memory = values;
                const array = memory[start..][0..len];
                const vector = toVector(array);
                for (0..len) |i| try expect(at(vector, i) == values[start + i]);
                fromVector(memory[start + 1 ..][0..len], vector);
                for (memory, 0..) |value, i| {
                    const moved = i >= start + 1 and i < start + 1 + len;
                    try expect(value == values[if (moved) i - 1 else i]);
                }
                memory = values;
                both(memory[start + len ..][0..len], array);
                for (memory, 0..) |value, i| {
                    const moved = i >= start + len and i < start + 2 * len;
                    try expect(value == values[if (moved) i - len else i]);
                }
            }
            try locals(values[1..][0..len], values[3..][0..len]);

            // At the end of the accessible memory.
            const end: *align(1) [len]T = @ptrCast(guard[guard.len - @sizeOf([len]T) ..]);
            if (@intFromPtr(end) % @alignOf(T) != 0) return error.Misaligned;
            const last: *Array = @alignCast(end);
            last.* = values[0..len].*;
            const vector = toVector(last);
            for (0..len) |i| try expect(at(vector, i) == values[i]);
            both(last, values[2..][0..len]);
            for (last, 0..) |value, i| try expect(value == values[i + 2]);
            fromVector(last, vector);
            for (last, 0..) |value, i| try expect(value == values[i]);
        }

        fn at(vector: Vector, index: usize) T {
            const array: Array = vector;
            return array[index];
        }
    };
}

var target: [1024]u8 = undefined;

fn element(comptime T: type, i: usize) T {
    const n: u128 = @as(u128, i + 1) *% 0x9e3779b97f4a7c15f39cc0605cedc835;
    return switch (@typeInfo(T)) {
        .bool => (n >> 64) & 1 != 0,
        .int => |int| @bitCast(@as(@Int(.unsigned, int.bits), @truncate(n >> (128 - int.bits)))),
        .float => @as(T, @floatFromInt(i * 3 + 1)) / 8,
        .pointer => &target[i * 5],
        .optional => if (i % 3 == 0) null else &target[i * 5],
        else => comptime unreachable,
    };
}

fn testLengths(comptime T: type) !void {
    // Reading or writing the second page faults where the system supports it.
    const page = std.heap.page_size_max;
    const has_guard = builtin.os.tag == .linux;
    const memory = try std.heap.page_allocator.alignedAlloc(u8, .fromByteUnits(page), 2 * page);
    defer std.heap.page_allocator.free(memory);
    if (has_guard) try expect(std.os.linux.errno(std.os.linux.mprotect(memory.ptr + page, page, .{})) == .SUCCESS);
    defer if (has_guard) {
        _ = std.os.linux.mprotect(memory.ptr + page, page, .{ .READ = true, .WRITE = true });
    };
    inline for (1..max_len + 1) |len| {
        // With LLVM all but one of 24 elements of these types are wrong after the conversion.
        if (builtin.zig_backend == .stage2_llvm and len == 24 and (T == u7 or T == u65)) continue; // TODO
        // LLVM crashes when a function returns a vector of one u1 with AVX-512, or on aarch64 a vector of
        // pointers with an even length that is not a power of two.
        if (builtin.zig_backend == .stage2_llvm and len == 1 and T == u1) continue; // TODO
        // Without optimization it also crashes for 2, 4, 8 and 16 of them.
        if (builtin.zig_backend == .stage2_llvm and builtin.mode == .debug and builtin.cpu.arch.isX86() and
            comptime (builtin.cpu.has(.x86, .avx512f) and T == u1 and std.math.isPowerOfTwo(len))) continue; // TODO
        if (builtin.zig_backend == .stage2_llvm and builtin.cpu.arch == .aarch64 and (T == *u8 or T == ?*u8) and
            len % 2 == 0 and !comptime std.math.isPowerOfTwo(len)) continue; // TODO
        // LLVM merges the functions for vectors of pointers and of u32, and then the call with the other type
        // traps on wasm.
        if (builtin.zig_backend == .stage2_llvm and builtin.cpu.arch.isWasm() and (T == *u8 or T == ?*u8)) continue; // TODO
        try Convert(T, len).check(memory[0..page]);
    }
}

test "elements of whole bytes" {
    inline for (.{ u8, i8, u16, i16, u32, i32, u64, i64 }) |T| try testLengths(T);
}

test "elements of 128 bits" {
    inline for (.{ u128, i128, f128 }) |T| try testLengths(T);
}

test "float elements" {
    inline for (.{ f16, f32, f64 }) |T| try testLengths(T);
}

test "pointer elements" {
    inline for (.{ *u8, ?*u8, usize }) |T| try testLengths(T);
}

test "bool elements" {
    try testLengths(bool);
}

test "elements with padding" {
    inline for (.{ u1, u7, i24, u65, f80 }) |T| try testLengths(T);
}

test "array with a sentinel" {
    const S = struct {
        noinline fn toVector(p: *const [7:9]u8) @Vector(7, u8) {
            return p.*;
        }
        noinline fn fromVector(p: *[7:9]u8, v: @Vector(7, u8)) void {
            p.* = v;
        }
    };
    var a: [7:9]u8 = .{ 1, 2, 3, 4, 5, 6, 7 };
    const v = S.toVector(&a);
    a = @splat(0);
    S.fromVector(&a, v);
    for (a, 1..) |x, i| try expect(x == i);
    try expect(a[7] == 9);
}

test "array of only some elements, or in another order" {
    const S = struct {
        noinline fn reversed(v: @Vector(4, u32)) [4]u32 {
            return .{ v[3], v[2], v[1], v[0] };
        }
        noinline fn first(v: @Vector(4, u32)) [3]u32 {
            return .{ v[0], v[1], v[2] };
        }
        noinline fn mixed(v: @Vector(4, u32), w: @Vector(4, u32)) [4]u32 {
            return .{ v[0], v[1], w[2], v[3] };
        }
    };
    var v: @Vector(4, u32) = .{ 1, 2, 3, 4 };
    var w: @Vector(4, u32) = .{ 5, 6, 7, 8 };
    _ = .{ &v, &w };
    try expect(std.mem.eql(u32, &S.reversed(v), &.{ 4, 3, 2, 1 }));
    try expect(std.mem.eql(u32, &S.first(v), &.{ 1, 2, 3 }));
    try expect(std.mem.eql(u32, &S.mixed(v, w), &.{ 1, 2, 7, 4 }));
}

test "array is changed between its load and the conversion" {
    const S = struct {
        noinline fn after(comptime T: type, comptime len: usize, p: *[len]T) [2]@Vector(len, T) {
            const old = p.*;
            p[len - 1] = 77;
            const first: @Vector(len, T) = old;
            const both: @Vector(len, T) = p.*;
            return .{ first, both };
        }
        noinline fn swap(comptime T: type, comptime len: usize, p: *[len]T, q: *[len]T) void {
            const x: @Vector(len, T) = p.*;
            const y: @Vector(len, T) = q.*;
            p.* = y;
            q.* = x;
        }
        /// The second array starts inside of the first one.
        noinline fn overlap(comptime T: type, comptime len: usize, memory: *[2 * len]T) void {
            const x: @Vector(len, T) = memory[0..len].*;
            memory[1..][0..len].* = x;
            const y: @Vector(len, T) = memory[2..][0..len].*;
            memory[0..len].* = y +% x;
        }
        noinline fn twice(comptime T: type, comptime len: usize, p: *volatile [len]T) [len]T {
            const x: @Vector(len, T) = p.*;
            p.* = x +% x;
            return p.*;
        }
    };
    inline for (.{ u8, i16, u32, u64 }) |T| inline for (.{ 2, 3, 4, 8, 16, 32 }) |len| {
        var a: [len]T = undefined;
        for (&a, 1..) |*x, i| x.* = @intCast(i);
        const vectors = S.after(T, len, &a);
        const old: [len]T = vectors[0];
        const new: [len]T = vectors[1];
        for (old, new, 1..) |x, y, i| {
            try expect(x == i);
            try expect(y == if (i == len) 77 else i);
        }

        var b: [len]T = @splat(5);
        S.swap(T, len, &a, &b);
        for (a, b, new) |x, y, z| {
            try expect(x == 5);
            try expect(y == z);
        }
        S.swap(T, len, &b, &b);
        for (b, new) |y, z| try expect(y == z);

        var memory: [2 * len]T = undefined;
        for (&memory, 1..) |*x, i| x.* = @intCast(i);
        var expected = memory;
        for (0..len) |i| expected[1 + i] = @intCast(i + 1);
        const shifted = expected;
        for (0..len) |i| expected[i] = shifted[2 + i] + @as(T, @intCast(i + 1));
        S.overlap(T, len, &memory);
        for (memory, expected) |x, y| try expect(x == y);

        const doubled = S.twice(T, len, &b);
        for (doubled, new) |x, y| try expect(x == y *% 2);
    };
}
