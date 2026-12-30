//! Splits the copy of a value at the borders of the stores that just wrote it.
//!
//! A load can take its data from the store buffer only if one store wrote all of it. If several did, it waits until
//! all of them are in the cache. Right after the stores this costs 20 cycles, on Intel (Rocket Lake) and AMD (Zen)
//! alike, and one less for each cycle in between. So the time decides, not the number of stores: 32 instructions
//! later it is still 13 cycles, 64 later about 5, and after 96 nothing is left.
//!
//! `CopyLayout` guesses from the type how a value was written. Here the stores themselves are looked up in the
//! code in front of the copy. The split is right for any border, so an error in what is seen here costs only time.
//!
//! LLVM does this in X86AvoidStoreForwardingBlocks.cpp. It looks at 20 instructions, there and at the end of the
//! blocks before, only at copies in vector registers, and splits also if it knows only some of the stores. Then the
//! load of the other bytes can still wait, now with more instructions. This looks farther, but stops where a jump
//! goes to, so it only sees stores that always run before the copy. In a loop, it does not see those of the last round.
//! It leaves a load alone if other stores of the time could have written its bytes.

const StoreBorders = @This();

/// Bit n: bytes n - 1 and n were not written by the same store.
at: Mask = 0,
/// The bytes that a store wrote.
known: Mask = 0,
/// Whether the other bytes have not been written for a long time.
is_rest_old: bool = false,

const Mask = u128;

/// Longer copies are not looked at.
pub const max_len = @bitSizeOf(Mask);
/// So many instructions back, the stores are looked for. With 2 to 3 instructions per cycle, which is common,
/// the wait is over then.
const max_distance = 48;
/// So many instructions in front of a store, the address is looked for.
const max_pointer_distance = 6;

/// Where the copy reads.
pub const Source = struct {
    base: union(enum) { frame: bits.FrameIndex, reg: Register },
    off: i32,

    fn isBase(source: Source, mem: Mir.Memory) bool {
        return switch (source.base) {
            .frame => |frame| mem.info.base == .frame and mem.base == @backingInt(frame),
            .reg => |reg| mem.info.base == .reg and mem.base == @backingInt(reg.to64()),
        };
    }

    /// A store through a pointer has the address in a register of its own, which was set right before. Returns the
    /// distance of that address from the base. `LeaFold` and `Copies` remove such registers, but some only later.
    fn offsetOfPointer(source: Source, slice: std.MultiArrayList(Mir.Inst).Slice, extra: []const u32, first: Mir.Inst.Index, store: usize, mem: Mir.Memory) ?i64 {
        if (mem.info.base != .reg) return null;
        const pointer: Register = @fromBackingInt(@intCast(mem.base));
        const pointer_bit = Slots.gp_bits[@backingInt(pointer)];
        var index = store;
        while (index > first and store - index < max_pointer_distance) {
            index -= 1;
            const op = slice.items(.ops)[index];
            const data = slice.items(.data)[index];
            const written = Slots.firstRegister(op, data) orelse continue;
            if (Slots.gp_bits[@backingInt(written)] & pointer_bit == 0) continue;
            switch (slice.items(.tag)[index]) {
                .lea => if (op == .rm and data.rx.fixes == ._) {
                    const address = Slots.memory(extra, data.rx.payload);
                    if (address.info.mod == .rm and address.info.index == .none and source.isBase(address))
                        return @as(i32, @bitCast(address.off));
                },
                .mov => if (op == .rr and data.rr.fixes == ._ and source.base == .reg and data.rr.r2 == source.base.reg.to64()) return 0,
                else => {},
            }
            return null;
        }
        return null;
    }
};

/// Looks at the instructions from the end back to `first`, the last one that a jump goes to, forward or back.
pub fn find(insts: *const std.MultiArrayList(Mir.Inst), extra: []const u32, first: Mir.Inst.Index, source: Source, len: u32) StoreBorders {
    assert(len <= max_len);
    var borders: StoreBorders = .{};
    const all = bytes(0, len);
    const slice = insts.slice();
    const tags = slice.items(.tag);
    const ops = slice.items(.ops);
    const datas = slice.items(.data);
    var index = slice.len;
    var distance: u32 = 0;
    // Set by a store that can have written any of the bytes.
    var is_unsure = false;
    while (index > first) {
        index -= 1;
        const tag = tags[index];
        const op = ops[index];
        const data = datas[index];
        if (tag == .pseudo) continue;
        distance += 1;
        if (distance > max_distance) break;
        switch (tag) {
            // The code before it does not run before the copy, or a long time before.
            .call, .ret, .ud => return borders,
            .j => if (op != .inst or data.inst.fixes == ._mp) return borders,
            .cmp, .@"test", .bt, .push, .mul, .div => continue,
            else => {},
        }
        if (Slots.isMemoryFirst(op)) {
            const mem = Slots.memory(extra, Slots.memoryPayload(op, data).?);
            const size = Slots.byteSize(mem.info.size);
            const base_off: i64 = if (source.isBase(mem)) 0 else pointer: {
                // Two slots do not overlap.
                if (source.base == .frame and mem.info.base == .frame) continue;
                break :pointer source.offsetOfPointer(slice, extra, first, index, mem) orelse {
                    is_unsure = true;
                    continue;
                };
            };
            if (size == 0 or mem.info.mod != .rm or mem.info.index != .none) {
                is_unsure = true;
                continue;
            }
            const start = base_off + @as(i32, @bitCast(mem.off)) - source.off;
            const end = @min(start + size, len);
            if (end <= 0 or start >= len) continue;
            const new = bytes(@intCast(@max(start, 0)), @intCast(end)) & ~borders.known;
            borders.at |= new ^ (new << 1);
            borders.known |= new;
            if (borders.known == all) break;
        } else if (op == .none) {
            // String instructions write any memory and registers.
            return borders;
        } else if (source.base == .reg) {
            const written = Slots.firstRegister(op, data) orelse continue;
            if (Slots.gp_bits[@backingInt(written)] & Slots.bit(source.base.reg) != 0) return borders;
        }
    } else if (first != 0 or source.base == .reg) return borders;
    borders.is_rest_old = !is_unsure;
    return borders;
}

/// Splits those of the loads that would wait. `widest` is the size of the largest moves of the copy.
/// Returns `null` if there are none.
pub fn split(borders: StoreBorders, pieces: []const Piece, widest: u32, buffer: *[max_pieces]Piece) ?[]const Piece {
    if (borders.at == 0) return null;
    var list: std.ArrayList(Piece) = .initBuffer(buffer);
    var any = false;
    for (pieces) |piece| {
        var off = piece.off;
        const end = off + piece.size;
        while (off < end) {
            const size = @min(widest, std.math.floorPowerOfTwo(u32, end - off));
            defer off += size;
            if (borders.isSplitUseful(off, size)) {
                any = true;
                var it = borders.parts(off, size);
                while (it.next()) |part| list.appendBounded(part) catch return null;
            } else list.appendBounded(.{ .off = off, .size = size }) catch return null;
        }
    }
    return if (any) list.items else null;
}

pub const max_pieces = 64;

fn isSplitUseful(borders: StoreBorders, off: u32, size: u32) bool {
    const inside = bytes(off + 1, off + size);
    if (borders.at & inside == 0) return false;
    if (!borders.is_rest_old and ~borders.known & bytes(off, off + size) != 0) return false;
    var moves: u32 = 0;
    var it = borders.parts(off, size);
    while (it.next()) |part| moves += @popCount(part.size);
    // More of them take as long as the wait.
    return moves <= @as(u32, if (size > 8) 8 else 4);
}

fn parts(borders: StoreBorders, off: u32, size: u32) Parts {
    return .{ .inside = borders.at & bytes(off + 1, off + size), .off = off, .end = off + size };
}

const Parts = struct {
    inside: Mask,
    off: u32,
    end: u32,

    fn next(it: *Parts) ?Piece {
        if (it.off == it.end) return null;
        const start = it.off;
        it.off = if (it.inside == 0) it.end else @ctz(it.inside);
        it.inside &= it.inside -% 1;
        return .{ .off = start, .size = it.off - start };
    }
};

fn bytes(start: u32, end: u32) Mask {
    return below(end) & ~below(start);
}

fn below(end: u32) Mask {
    return if (end == max_len) std.math.maxInt(Mask) else (@as(Mask, 1) << @intCast(end)) - 1;
}

fn expectLoads(stores: []const Mir.Inst, extra: []const u32, first: u32, source: Source, len: u32, expected: []const u32) !void {
    const gpa = std.testing.allocator;
    var insts: std.MultiArrayList(Mir.Inst) = .empty;
    defer insts.deinit(gpa);
    for (stores) |inst| try insts.append(gpa, inst);
    var buffer: [max_pieces]Piece = undefined;
    const pieces: []const Piece = &.{.{ .off = 0, .size = len }};
    const result = find(&insts, extra, first, source, len).split(pieces, 32, &buffer) orelse pieces;
    var sizes: [max_pieces]u32 = undefined;
    var end: u32 = 0;
    for (result, sizes[0..result.len]) |piece, *size| {
        try std.testing.expectEqual(end, piece.off);
        end += piece.size;
        size.* = piece.size;
    }
    try std.testing.expectEqual(len, end);
    try std.testing.expectEqualSlices(u32, expected, sizes[0..result.len]);
}

const TestCode = struct {
    extra: [1024]u32 = undefined,
    len: u32 = 0,

    fn store(code: *TestCode, base: bits.Memory.Base, off: i32, size: bits.Memory.Size) Mir.Inst {
        return code.indexed(base, .none, off, size);
    }

    fn indexed(code: *TestCode, base: bits.Memory.Base, index: Register, off: i32, size: bits.Memory.Size) Mir.Inst {
        const mem: Mir.Memory = .encode(.{ .base = base, .mod = .{ .rm = .{ .size = size, .index = index, .disp = off } } });
        const payload = code.len;
        // `extra` is not used here, and undefined.
        code.extra[payload..][0..4].* = .{ @bitCast(mem.info), mem.base, mem.off, 0 };
        code.len += 4;
        return .{ .tag = .mov, .ops = .mr, .data = .{ .rx = .{ .r1 = .rax, .payload = payload } } };
    }
};

const test_frame: bits.FrameIndex = @fromBackingInt(@as(u32, 20));
const other_frame: bits.FrameIndex = @fromBackingInt(@as(u32, 21));
const test_code: Mir.Inst = .{ .tag = .add, .ops = .rr, .data = .{ .rr = .{ .r1 = .rcx, .r2 = .rdx } } };

test "loads have the width of the stores" {
    var code: TestCode = .{};
    const slot: bits.Memory.Base = .{ .frame = test_frame };
    const source: Source = .{ .base = .{ .frame = test_frame }, .off = 0 };

    // Four words, and the same with a border that no load crosses.
    const words = [_]Mir.Inst{ code.store(slot, 0, .qword), code.store(slot, 8, .qword), code.store(slot, 16, .qword), code.store(slot, 24, .qword) };
    try expectLoads(&words, &code.extra, 0, source, 32, &.{ 8, 8, 8, 8 });
    const wide = [_]Mir.Inst{ code.store(slot, 0, .yword), code.store(slot, 32, .yword) };
    try expectLoads(&wide, &code.extra, 0, source, 64, &.{64});
    // Three words in the middle of a value that was copied before.
    const state = wide ++ [_]Mir.Inst{ code.store(slot, 16, .qword), code.store(slot, 24, .qword), code.store(slot, 32, .qword) };
    try expectLoads(&state, &code.extra, 0, source, 64, &.{ 16, 8, 8, 8, 24 });
    // The last store counts.
    try expectLoads(&(words ++ wide[0..1].*), &code.extra, 0, source, 32, &.{32});
    // The copy starts in the middle of the slot.
    try expectLoads(&words, &code.extra, 0, .{ .base = .{ .frame = test_frame }, .off = 8 }, 16, &.{ 8, 8 });
    // A store across the start of the copy.
    try expectLoads(&.{ wide[0], code.store(slot, 12, .qword) }, &code.extra, 0, .{ .base = .{ .frame = test_frame }, .off = 16 }, 16, &.{ 4, 12 });
    // Too many stores.
    var single: [32]Mir.Inst = undefined;
    for (&single, 0..) |*store, i| store.* = code.store(slot, @intCast(i), .byte);
    try expectLoads(&single, &code.extra, 0, source, 32, &.{32});
    try expectLoads(single[0..4], &code.extra, 0, source, 8, &.{8});
    try expectLoads(&.{ code.store(slot, 0, .word), code.store(slot, 2, .word) }, &code.extra, 0, source, 8, &.{ 2, 2, 4 });
}

test "which stores are looked at" {
    var code: TestCode = .{};
    const slot: bits.Memory.Base = .{ .frame = test_frame };
    const pointer: bits.Memory.Base = .{ .reg = .rbx };
    const source: Source = .{ .base = .{ .frame = test_frame }, .off = 0 };
    const low = code.store(slot, 0, .qword);
    const high = code.store(slot, 8, .qword);
    const later: [48]Mir.Inst = @splat(test_code);

    // The other bytes were not written, because the function starts here.
    try expectLoads(&.{low}, &code.extra, 0, source, 16, &.{ 8, 8 });
    try expectLoads(&([_]Mir.Inst{low} ++ later[0..47].*), &code.extra, 0, source, 16, &.{ 8, 8 });
    try expectLoads(&([_]Mir.Inst{low} ++ later), &code.extra, 0, source, 16, &.{16});
    // A jump goes to the second store: the first one did not always run.
    try expectLoads(&.{ low, high }, &code.extra, 1, source, 16, &.{16});
    try expectLoads(&.{ test_code, low, high }, &code.extra, 1, source, 16, &.{ 8, 8 });
    // A call takes too long for the store before it to matter.
    const call: Mir.Inst = .{ .tag = .call, .ops = .r, .data = .{ .r = .{ .r1 = .rax } } };
    try expectLoads(&.{ low, high, call }, &code.extra, 0, source, 16, &.{16});
    try expectLoads(&.{ call, low, high }, &code.extra, 0, source, 16, &.{ 8, 8 });
    try expectLoads(&.{ low, call, high }, &code.extra, 0, source, 16, &.{16});
    // Other slots do not matter, stores to unknown places only if there are bytes that they can have written.
    try expectLoads(&.{ low, code.store(.{ .frame = other_frame }, 0, .dword) }, &code.extra, 0, source, 16, &.{ 8, 8 });
    try expectLoads(&.{ low, code.store(pointer, 0, .dword) }, &code.extra, 0, source, 16, &.{16});
    try expectLoads(&.{ low, code.indexed(slot, .rcx, 0, .dword) }, &code.extra, 0, source, 16, &.{16});
    try expectLoads(&.{ low, high, code.store(pointer, 0, .dword) }, &code.extra, 0, source, 16, &.{ 8, 8 });

    // The address of the slot in a register.
    const address: Mir.Inst = .{ .tag = .lea, .ops = .rm, .data = .{ .rx = .{ .r1 = .rbx, .payload = low.data.rx.payload } } };
    const above = code.store(pointer, 8, .qword);
    try expectLoads(&.{ low, address, above }, &code.extra, 0, source, 16, &.{ 8, 8 });
    try expectLoads(&.{ low, address, test_code, above }, &code.extra, 0, source, 16, &.{ 8, 8 });
    try expectLoads(&.{ low, .{ .tag = .mov, .ops = .rr, .data = .{ .rr = .{ .r1 = .rbx, .r2 = .rcx } } }, above }, &code.extra, 0, source, 16, &.{16});

    // Through a pointer, as long as it is the same.
    const through: Source = .{ .base = .{ .reg = .rbx }, .off = 4 };
    const stores = [_]Mir.Inst{ code.store(pointer, 4, .qword), code.store(pointer, 12, .qword) };
    try expectLoads(&stores, &code.extra, 0, through, 16, &.{ 8, 8 });
    try expectLoads(stores[0..1], &code.extra, 0, through, 16, &.{16});
    const change: Mir.Inst = .{ .tag = .add, .ops = .ri_s, .data = .{ .ri = .{ .r1 = .rbx, .i = 8 } } };
    try expectLoads(&(stores ++ .{change}), &code.extra, 0, through, 16, &.{16});
    const copy: Mir.Inst = .{ .tag = .mov, .ops = .rr, .data = .{ .rr = .{ .r1 = .rax, .r2 = .rbx } } };
    try expectLoads(&.{ copy, code.store(.{ .reg = .rax }, 4, .qword), stores[1] }, &code.extra, 0, through, 16, &.{ 8, 8 });
}

const assert = std.debug.assert;
const bits = @import("bits.zig");
const Mir = @import("Mir.zig");
const Piece = @import("CopyLayout.zig").Piece;
const Register = bits.Register;
const Slots = @import("Slots.zig");
const std = @import("std");
