const std = @import("std");
const builtin = @import("builtin");
const expect = std.testing.expect;

test "@memset on array pointers" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    try testMemsetArray();
    try comptime testMemsetArray();
}

fn testMemsetArray() !void {
    {
        // memset array to non-undefined, ABI size == 1
        var foo: [20]u8 = undefined;
        @memset(&foo, 'A');
        try expect(foo[0] == 'A');
        try expect(foo[11] == 'A');
        try expect(foo[19] == 'A');
    }
    {
        // memset array to non-undefined, ABI size > 1
        var foo: [20]u32 = undefined;
        @memset(&foo, 1234);
        try expect(foo[0] == 1234);
        try expect(foo[11] == 1234);
        try expect(foo[19] == 1234);
    }
}

test "@memset preserves array sentinel" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    try testMemsetArraySentinel();
    try comptime testMemsetArraySentinel();
}

fn testMemsetArraySentinel() !void {
    var value: u32 = 42;
    _ = &value;
    var array: [3:0]u32 = .{ 1, 2, 3 };

    @memset(&array, value);

    try expect(array[0] == value);
    try expect(array[1] == value);
    try expect(array[2] == value);
    try expect(array[3] == 0);
}

test "@memset on slices" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    try testMemsetSlice();
    try comptime testMemsetSlice();
}

fn testMemsetSlice() !void {
    {
        // memset slice to non-undefined, ABI size == 1
        var array: [20]u8 = undefined;
        var len = array.len;
        _ = &len;
        const slice = array[0..len];
        @memset(slice, 'A');
        try expect(slice[0] == 'A');
        try expect(slice[11] == 'A');
        try expect(slice[19] == 'A');
    }
    {
        // memset slice to non-undefined, ABI size > 1
        var array: [20]u32 = undefined;
        var len = array.len;
        _ = &len;
        const slice = array[0..len];
        @memset(slice, 1234);
        try expect(slice[0] == 1234);
        try expect(slice[11] == 1234);
        try expect(slice[19] == 1234);
    }
}

test "memset with bool element" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    var buf: [5]bool = undefined;
    @memset(&buf, true);
    try expect(buf[2]);
    try expect(buf[4]);
}

test "memset with 1-byte struct element" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct { x: bool };
    var buf: [5]S = undefined;
    @memset(&buf, .{ .x = true });
    try expect(buf[2].x);
    try expect(buf[4].x);
}

test "memset with 1-byte array element" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const A = [1]bool;
    var buf: [5]A = undefined;
    @memset(&buf, .{true});
    try expect(buf[2][0]);
    try expect(buf[4][0]);
}

test "memset with large array element, runtime known" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const A = [128]u64;
    var buf: [5]A = undefined;
    var runtime_known_element: A = @splat(0);
    _ = &runtime_known_element;
    @memset(&buf, runtime_known_element);
    for (buf[0]) |elem| try expect(elem == 0);
    for (buf[1]) |elem| try expect(elem == 0);
    for (buf[2]) |elem| try expect(elem == 0);
    for (buf[3]) |elem| try expect(elem == 0);
    for (buf[4]) |elem| try expect(elem == 0);
}

test "memset with large array element, comptime known" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const A = [128]u64;
    var buf: [5]A = undefined;
    const comptime_known_element: A = @splat(0);
    @memset(&buf, comptime_known_element);
    for (buf[0]) |elem| try expect(elem == 0);
    for (buf[1]) |elem| try expect(elem == 0);
    for (buf[2]) |elem| try expect(elem == 0);
    for (buf[3]) |elem| try expect(elem == 0);
    for (buf[4]) |elem| try expect(elem == 0);
}

test "@memset provides result type" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;

    const S = struct { x: u32 };

    var buf1: [5]S = undefined;
    @memset(&buf1, .{ .x = @intCast(12) });

    var buf2: [5]S = undefined;
    @memset(@as([]S, &buf2), .{ .x = @intCast(34) });

    for (buf1) |s| try expect(s.x == 12);
    for (buf2) |s| try expect(s.x == 34);
}

test "zero keys with @memset" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const Keys = struct {
        up: bool,
        down: bool,
        left: bool,
        right: bool,
        var keys: @This() = undefined;
    };
    @memset(@as([*]u8, @ptrCast(&Keys.keys))[0..@sizeOf(@TypeOf(Keys.keys))], 0);
    try expect(!Keys.keys.up);
    try expect(!Keys.keys.down);
    try expect(!Keys.keys.left);
    try expect(!Keys.keys.right);
}

test "@memset with zero-length array" {
    var array: [0]usize = undefined;
    @memset(&array, 0);
}

test "@memset a global array" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        var array_u8: [1]u8 = .{1};
        const slice_u8: []u8 = &array_u8;
        var array_u32: [1]u32 = .{10};
        const slice_u32: []u32 = &array_u32;
    };

    try expect(S.array_u8[0] == 1);
    @memset(&S.array_u8, 2);
    try expect(S.array_u8[0] == 2);
    @memset(&S.array_u8, S.array_u8[0] + 1);
    try expect(S.array_u8[0] == 3);
    @memset(S.slice_u8, 4);
    try expect(S.array_u8[0] == 4);
    @memset(S.slice_u8, S.array_u8[0] + 1);
    try expect(S.array_u8[0] == 5);

    try expect(S.array_u32[0] == 10);
    @memset(&S.array_u32, 20);
    try expect(S.array_u32[0] == 20);
    @memset(&S.array_u32, S.array_u32[0] + 10);
    try expect(S.array_u32[0] == 30);
    @memset(S.slice_u32, 40);
    try expect(S.array_u32[0] == 40);
    @memset(S.slice_u32, S.array_u32[0] + 10);
    try expect(S.array_u32[0] == 50);
}

test "@memset array of booleans" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        var x: bool = false;
        var y: [1]bool = undefined;
    };
    @memset(&S.y, S.x);
}

test "@memset keeps the runtime slice length" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest; // TODO
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        const Item = extern struct { a: u64, b: u32, c: u8 };
        noinline fn fill(comptime T: type, slice: []T, value: T) []T {
            @memset(slice, value);
            return slice;
        }
        fn check(comptime T: type, value: T) !void {
            var storage: [7]T = undefined;
            var count: usize = 0;
            const runtime_count: *volatile usize = &count;
            for ([_]usize{ 0, 1, 7 }) |length| {
                runtime_count.* = length;
                const result = fill(T, storage[0..runtime_count.*], value);
                try expect(result.ptr == &storage and result.len == length);
                for (result) |element| try expect(std.meta.eql(element, value));
            }
        }
        noinline fn allocate(allocator: std.mem.Allocator, length: usize) ![]?Item {
            const result = try allocator.alloc(?Item, length);
            @memset(result, null);
            return result;
        }
    };
    var buffer: [1024]u8 align(16) = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);
    var count: usize = 7;
    const runtime_count: *volatile usize = &count;
    const allocated = try S.allocate(fba.allocator(), runtime_count.*);
    try expect(allocated.len == 7);
    for (allocated) |item| try expect(item == null);
    try S.check(u16, 0x1234);
    try S.check(u32, 0x12345678);
    try S.check(u64, 0x123456789abcdef0);
    try S.check(S.Item, .{ .a = 0x123456789abcdef0, .b = 0x31415926, .c = 0x81 });
}

test "@memset of a slice of structs keeps every field the fill loop stores" {
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        const Three = extern struct { a: bool, b: bool, c: bool };
        // A 3-byte field and, a word later, a 1-byte field: the fill loop
        // stores them as separate parts.
        const Elem = extern struct {
            w0: u64,
            w1: u64,
            three: Three,
            b: u8 align(8),
            w2: u64,
        };
        noinline fn fill(slice: []Elem, x: u64, a: bool, c: bool) void {
            @memset(slice, .{
                .w0 = x +% 1,
                .w1 = x +% 2,
                .three = .{ .a = a, .b = false, .c = c },
                .b = @truncate(x +% 3),
                .w2 = x +% 4,
            });
        }
    };
    var storage: [3]S.Elem = undefined;
    S.fill(&storage, 100, true, true);
    for (storage) |e| {
        try expect(e.w0 == 101 and e.w1 == 102 and e.w2 == 104);
        try expect(e.three.a and !e.three.b and e.three.c);
        try expect(e.b == 103);
    }
}

test "@memset a slice with every register in use" {
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    const S = struct {
        noinline fn fill(pad: u64, slice: []u32, values: *const [9]u64) u64 {
            const v0 = values[0];
            const v1 = values[1];
            const v2 = values[2];
            const v3 = values[3];
            const v4 = values[4];
            const v5 = values[5];
            const v6 = values[6];
            const v7 = values[7];
            const v8 = values[8];
            @memset(slice, 1);
            return pad +% v0 +% v1 +% v2 +% v3 +% v4 +% v5 +% v6 +% v7 +% v8;
        }
    };
    var array: [3]u32 = @splat(0);
    const values: [9]u64 = @splat(1);
    try expect(S.fill(1, &array, &values) == 10);
    try expect(array[0] == 1 and array[1] == 1 and array[2] == 1);
}

test "@memset an array field with every register in use" {
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    const S = struct {
        const Holder = extern struct { head: u8, array: [3]u32 };

        noinline fn fill(pad: u64, holder: *Holder, keep: u64, values: *const [10]u64) u64 {
            const v0 = values[0];
            const v1 = values[1];
            const v2 = values[2];
            const v3 = values[3];
            const v4 = values[4];
            const v5 = values[5];
            const v6 = values[6];
            const v7 = values[7];
            const v8 = values[8];
            const v9 = values[9];
            @memset(&holder.array, 1);
            return pad +% keep +% v0 +% v1 +% v2 +% v3 +% v4 +% v5 +% v6 +% v7 +% v8 +% v9;
        }
    };
    var holder: S.Holder = .{ .head = 0, .array = @splat(0) };
    const values: [10]u64 = @splat(1);
    try expect(S.fill(1, &holder, 1, &values) == 12);
    try expect(holder.array[0] == 1 and holder.array[1] == 1 and holder.array[2] == 1);
}

noinline fn memsetWithLiveValues(items: []u32, fill: u32, p: *const [9]u64) u64 {
    const a = p[0];
    const b = p[1];
    const c = p[2];
    const d = p[3];
    const e = p[4];
    const f = p[5];
    const g = p[6];
    const h = p[7];
    const i = p[8];
    @memset(items, fill);
    return a +% b *% 3 +% c *% 5 +% d *% 7 +% e *% 11 +% f *% 13 +% g *% 17 +% h *% 19 +% i *% 23;
}

test "@memset an array to a slice value with every register in use" {
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    const S = struct {
        var g: [18]usize = undefined;
        var sum: usize = 0;

        noinline fn fill(p: *const [18]usize, d: *[4][]const u8, n: usize) usize {
            const v0 = p[3] +% 1;
            const v1 = p[5] +% 8;
            const v2 = g[4] +% 15;
            const v3 = p[0] +% 22;
            const v4 = g[4] +% 29;
            const v5 = g[14] +% 36;
            const v6 = p[12] +% 43;
            const v7 = g[5] +% 50;
            const v8 = p[9] +% 57;
            const v9 = g[4] +% 64;
            const v10 = g[15] +% 71;
            const v11 = g[7] +% 78;
            const v12 = p[15] +% 85;
            const v13 = g[17] +% 92;
            const v14 = p[15] +% 99;
            sum +%= v2 +% v4;
            sum +%= v7;
            const v15 = g[16] +% 106;
            const v16 = p[7] +% 113;
            const v17 = p[6] +% 120;
            const x: []const u8 = @as([*]const u8, @ptrFromInt(v11))[0..v13];
            @memset(d, x);
            return n +% v0 +% v1 +% v3 +% v5 +% v6 +% v8 +% v9 +% v10 +% v12 +% v14 +% v15 +% v16 +% v17;
        }
    };
    for (&S.g, 0..) |*e, i| e.* = 1000 * (i + 1);
    var array: [4][]const u8 = undefined;
    try expect(S.fill(&S.g, &array, 4) == 134_829);
    try expect(S.sum == 16_094);
    for (array) |e| {
        try expect(@intFromPtr(e.ptr) == 8_078);
        try expect(e.len == 18_092);
    }
}

test "@memset a slice to the result of an overflow builtin" {
    if (builtin.cpu.arch.isSpirv()) return error.SkipZigTest;

    const S = struct {
        const Unsigned = struct { u64, u1 };
        const Signed = struct { i64, u1 };

        noinline fn add(slice: []Unsigned, a: u64, b: u64) void {
            @memset(slice, @addWithOverflow(a, b));
        }
        noinline fn sub(slice: []Signed, a: i64, b: i64) void {
            @memset(slice, @subWithOverflow(a, b));
        }
    };
    var unsigned: [3]S.Unsigned = undefined;
    S.add(&unsigned, std.math.maxInt(u64), 5);
    for (unsigned) |e| try expect(e[0] == 4 and e[1] == 1);
    S.add(&unsigned, 1, 5);
    for (unsigned) |e| try expect(e[0] == 6 and e[1] == 0);
    var signed: [3]S.Signed = undefined;
    S.sub(&signed, std.math.minInt(i64), 5);
    for (signed) |e| try expect(e[0] == std.math.maxInt(i64) - 4 and e[1] == 1);
}

test "@memset of an empty slice keeps the values around it" {
    if (builtin.zig_backend == .stage2_arm) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_sparc64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    var buf: [3]u32 = @splat(0);
    var len: usize = 0;
    _ = &len;
    const values: [9]u64 = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9 };
    try expect(memsetWithLiveValues(buf[0..len], 9, &values) == 661);
    len = 3;
    try expect(memsetWithLiveValues(buf[0..len], 9, &values) == 661);
    try expect(buf[0] == 9 and buf[1] == 9 and buf[2] == 9);
}

test "@memset slices to values whose bytes are all the same" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        noinline fn fill(comptime T: type, comptime value: T, slice: []T) void {
            @memset(slice, value);
        }
        fn check(comptime T: type, comptime value: T, before: T) !void {
            var array: [35]T = undefined;
            for (0..34) |len| {
                @memset(&array, before);
                fill(T, value, array[1..][0..len]);
                try expect(array[0] == before);
                for (array[1..][0..len]) |elem| try expect(elem == value);
                for (array[1 + len ..]) |elem| try expect(elem == before);
            }
        }
    };
    try S.check(u8, 7, 1);
    try S.check(u16, 0, 0x1234);
    try S.check(u16, 0x7171, 0x1234);
    try S.check(i16, -1, 0x1234);
    try S.check(i16, 0xab, 0x1234);
    try S.check(u31, 0, 0x12345678);
    try S.check(u32, 0x01010101, 0);
    try S.check(u32, 0x01010102, 0);
    try S.check(u32, 0x01000101, 0);
    try S.check(i32, -1, 0);
    try S.check(f32, 0, 1.5);
    try S.check(u33, 0, 1);
    try S.check(u64, 0, 0x123456789abcdef0);
    try S.check(u64, 0xffffffff, 0);
    try S.check(i64, -1, 0);
    try S.check(?*u8, null, @ptrFromInt(0x1000));
    try S.check(u128, 0, 1);
    try S.check(u128, 0x0101010101010101, 1);
}

test "@memset slices to undefined" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        noinline fn fill(comptime T: type, slice: []T) void {
            @memset(slice, undefined);
        }
        fn check(comptime T: type) !void {
            var bytes: [20 * @sizeOf(T)]u8 align(@alignOf(T)) = undefined;
            const array: *[20]T = @ptrCast(&bytes);
            for (0..19) |len| {
                @memset(&bytes, 0x11);
                fill(T, array[1..][0..len]);
                for (bytes[0..@sizeOf(T)]) |byte| try expect(byte == 0x11);
                const filled = bytes[@sizeOf(T)..][0 .. len * @sizeOf(T)];
                if (builtin.mode == .debug or builtin.mode == .safe)
                    for (filled) |byte| try expect(byte == 0xaa);
                for (bytes[(1 + len) * @sizeOf(T) ..]) |byte| try expect(byte == 0x11);
            }
        }
    };
    try S.check(u8);
    try S.check(u32);
    try S.check([3]u8);
    try S.check([4]u64);
    try S.check(extern struct { a: u8, b: u64 });
    try S.check(struct { a: [100]u8, b: u32 });
}

test "@memset bytes of every short length and alignment" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        const Fill = enum { undefined, zero, ones, other, runtime };
        noinline fn fill(comptime how: Fill, slice: []u8, runtime: u8) void {
            switch (how) {
                .undefined => @memset(slice, undefined),
                .zero => @memset(slice, 0),
                .ones => @memset(slice, 0xff),
                .other => @memset(slice, 0x7e),
                .runtime => @memset(slice, runtime),
            }
        }
        fn check(comptime how: Fill, expected: u8) !void {
            var bytes: [340]u8 align(64) = undefined;
            for (0..17) |offset| {
                for (0..301) |len| {
                    @memset(&bytes, 0x11);
                    fill(how, bytes[8 + offset ..][0..len], expected);
                    var wrong: usize = 0;
                    for (&bytes, 0..) |byte, i| {
                        const inside = i >= 8 + offset and i < 8 + offset + len;
                        wrong += @intFromBool(byte != if (inside) expected else 0x11);
                    }
                    try expect(wrong == 0);
                }
            }
        }
    };
    if (builtin.mode == .debug or builtin.mode == .safe) try S.check(.undefined, 0xaa);
    try S.check(.zero, 0);
    try S.check(.ones, 0xff);
    try S.check(.other, 0x7e);
    try S.check(.runtime, 0x93);
}

test "@memset with a runtime length keeps the values around it" {
    if (builtin.zig_backend == .stage2_riscv64) return error.SkipZigTest;
    if (builtin.zig_backend == .stage2_spirv) return error.SkipZigTest;

    const S = struct {
        /// A comparison before the call is used after it, and so are the pointer and the length.
        noinline fn compareAcross(buffer: []u8, start: usize, end: usize, a: u64, b: u64) u64 {
            const less = a < b;
            const slice = buffer[start..end];
            @memset(slice, 0);
            if (less) return slice.len +% a;
            return @intFromPtr(slice.ptr) - @intFromPtr(buffer.ptr) +% b;
        }
        /// Nothing between the comparison and its use needs the flags, except setting the memory.
        noinline fn flagsAcross(slice: []u8, a: u64, b: u64) u64 {
            const less = a < b;
            @memset(slice, 0);
            return if (less) a else b;
        }
        noinline fn twice(buffer: []u8, middle: usize) void {
            @memset(buffer[0..middle], 0xaa);
            @memset(buffer[middle..], 0x55);
        }
    };
    var buffer: [40]u8 = @splat(1);
    for (0..33) |len| {
        @memset(&buffer, 1);
        try expect(S.compareAcross(&buffer, 3, 3 + len, 5, 6) == len + 5);
        try expect(S.compareAcross(&buffer, 3, 3 + len, 7, 6) == 3 + 6);
        for (&buffer, 0..) |byte, i| try expect(byte == @intFromBool(i < 3 or i >= 3 + len));
        try expect(S.flagsAcross(buffer[0..len], 5, 6) == 5);
        try expect(S.flagsAcross(buffer[0..len], 8, 7) == 7);
        try expect(S.flagsAcross(buffer[0..len], 7, 7) == 7);
        S.twice(&buffer, len);
        for (&buffer, 0..) |byte, i| try expect(byte == if (i < len) @as(u8, 0xaa) else 0x55);
    }
}
