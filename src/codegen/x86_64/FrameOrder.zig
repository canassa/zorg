//! Puts the stack slots with the most uses for their size next to rsp.
//!
//! An address up to 127 bytes from rsp takes one byte in the instruction, a larger one takes four. It also keeps what is
//! used often in fewer cache lines. `X86FrameLowering::orderFrameObjects` of LLVM does the same, by the number of
//! instructions that name the slot, wherever they are.
//!
//! This runs after the other passes, because they remove many uses. The size of the frame is fixed by then. The slots
//! that nothing names any more need no place, which makes room for the padding between the others. Frames of up to 128
//! bytes stay as they are, because one byte is enough for every address there.

/// `disps` has the place of each slot relative to rsp, and gets the new ones.
/// Not inlined, because the caller has no register free for the loop.
pub noinline fn run(
    gpa: Allocator,
    insts: std.MultiArrayList(Mir.Inst).Slice,
    extra: []const u32,
    sizes: []const u31,
    aligns: []const Alignment,
    disps: []i32,
) Allocator.Error!void {
    const named = FrameIndex.named_count;
    // `CodeGen.computeFrameLayout` put the locals there, and the size of all of them into the one of `call_frame`.
    const frame = @backingInt(FrameIndex.stack_frame);
    const start: u32 = @intCast(disps[frame] + sizes[frame]);
    const end: u32 = @intCast(disps[frame] + sizes[@backingInt(FrameIndex.call_frame)]);
    // One byte is enough for every address then.
    if (sizes.len < named + 2 or end <= 128) return;

    const counts = try gpa.alloc(Count, sizes.len);
    defer gpa.free(counts);
    @memset(counts, .{ .uses = 0, .is_named = false });
    for (insts.items(.ops), insts.items(.data)) |op, data| switch (op) {
        // These are no instructions of the program, but the debugger looks at the place.
        .pseudo_dbg_arg_fa, .pseudo_dbg_var_fa, .pseudo_dbg_arg_pfa, .pseudo_dbg_var_pfa => counts[@backingInt(data.fa.index)].is_named = true,
        else => {
            // This loop is most of the time of this pass, and most instructions have no memory operand.
            const payload = @call(.always_inline, Slots.memoryPayload, .{ op, data }) orelse continue;
            const mem = Slots.memory(extra, payload);
            if (mem.info.base != .frame) continue;
            const count = &counts[mem.base];
            count.is_named = true;
            switch (op) {
                .pseudo_dbg_arg_m, .pseudo_dbg_var_m => {},
                else => count.uses += 1,
            }
        },
    };

    var slots: std.ArrayList(Slot) = try .initCapacity(gpa, sizes.len - named);
    defer slots.deinit(gpa);
    for (counts[named..], sizes[named..], aligns[named..], named..) |count, size, alignment, index| {
        if (count.is_named) slots.appendAssumeCapacity(.init(@intCast(index), size, alignment, count.uses));
    }
    std.sort.pdq(Slot, slots.items, {}, Slot.lessThan);
    // With another order there can be more padding than before.
    if (place(slots.items, start) > end) return;
    for (slots.items) |slot| disps[slot.index] = @intCast(slot.disp);
}

const Count = packed struct(u32) { uses: u31, is_named: bool };

const Slot = struct {
    /// Smaller is closer to rsp.
    key: u64,
    index: u32,
    size: u32,
    alignment: Alignment,
    disp: u32 = undefined,

    /// By the uses for each byte. For slots that have the same, larger alignments first need less padding.
    fn init(index: u32, abi_size: u32, alignment: Alignment, uses: u32) Slot {
        const size = @max(abi_size, 1);
        const density = @min((@as(u64, uses) << 16) / size, std.math.maxInt(u40));
        return .{
            .key = (std.math.maxInt(u40) - density) << 6 | (63 - @as(u64, alignment.toLog2Units())),
            .index = index,
            .size = size,
            .alignment = alignment,
        };
    }

    /// The index keeps the order from before for the rest.
    fn lessThan(_: void, a: Slot, b: Slot) bool {
        return if (a.key == b.key) a.index < b.index else a.key < b.key;
    }
};

/// Returns the end of the last one.
fn place(slots: []Slot, start: u32) u32 {
    var end = start;
    for (slots) |*slot| {
        slot.disp = @intCast(slot.alignment.forward(end));
        end = slot.disp + slot.size;
    }
    return end;
}

test "places by uses for each byte" {
    const Case = struct { size: u32, alignment: Alignment, uses: u32, disp: u32 };
    for ([_][]const Case{
        &.{
            .{ .size = 256, .alignment = .@"1", .uses = 3, .disp = 32 },
            .{ .size = 8, .alignment = .@"8", .uses = 1, .disp = 24 },
            .{ .size = 8, .alignment = .@"8", .uses = 9, .disp = 16 },
        },
        // The size counts too.
        &.{
            .{ .size = 16, .alignment = .@"8", .uses = 5, .disp = 16 },
            .{ .size = 4, .alignment = .@"4", .uses = 1, .disp = 32 },
        },
        // The same uses for each byte: the alignment decides, and then the order from before.
        &.{
            .{ .size = 4, .alignment = .@"4", .uses = 1, .disp = 32 },
            .{ .size = 16, .alignment = .@"16", .uses = 4, .disp = 16 },
            .{ .size = 4, .alignment = .@"4", .uses = 1, .disp = 36 },
        },
        // Padding in front of the second one.
        &.{
            .{ .size = 1, .alignment = .@"1", .uses = 9, .disp = 16 },
            .{ .size = 16, .alignment = .@"16", .uses = 1, .disp = 32 },
        },
        // No instruction uses the first one, but a debugger can.
        &.{
            .{ .size = 8, .alignment = .@"8", .uses = 0, .disp = 24 },
            .{ .size = 8, .alignment = .@"8", .uses = 1, .disp = 16 },
        },
    }) |cases| {
        var slots: [3]Slot = undefined;
        for (cases, slots[0..cases.len], 0..) |case, *slot, index| slot.* = .init(@intCast(index), case.size, case.alignment, case.uses);
        std.sort.pdq(Slot, slots[0..cases.len], {}, Slot.lessThan);
        const end = place(slots[0..cases.len], 16);
        var last: u32 = 16;
        for (slots[0..cases.len]) |slot| {
            try std.testing.expectEqual(cases[slot.index].disp, slot.disp);
            try std.testing.expect(slot.disp >= last);
            last = slot.disp + slot.size;
        }
        try std.testing.expectEqual(last, end);
    }
}

test "counts the instructions that name a slot" {
    const gpa = std.testing.allocator;
    const count = FrameIndex.named_count;
    var extra: std.ArrayList(u32) = .empty;
    defer extra.deinit(gpa);
    var insts: std.MultiArrayList(Mir.Inst) = .empty;
    defer insts.deinit(gpa);
    // The third slot has two uses, the second one only its variable, and the first one a use as an address.
    for ([_]u32{ 0, 2, 2 }) |slot| {
        try insts.append(gpa, .{ .tag = .mov, .ops = .rm, .data = .{ .rx = .{ .fixes = ._, .r1 = .rcx, .payload = @intCast(extra.items.len) } } });
        const mem: bits.Memory = .{ .base = .{ .frame = @fromBackingInt(@intCast(count + slot)) }, .mod = .{ .rm = .{ .size = .qword } } };
        const encoded: Mir.Memory = .encode(mem);
        try extra.appendSlice(gpa, &.{ @bitCast(encoded.info), encoded.base, encoded.off, encoded.extra });
    }
    try insts.append(gpa, .{ .tag = .pseudo, .ops = .pseudo_dbg_var_fa, .data = .{ .fa = .{ .index = @fromBackingInt(count + 1) } } });

    const call_frame = @backingInt(FrameIndex.call_frame);
    var sizes: [count + 4]u31 = @splat(0);
    @memset(sizes[count..], 48);
    const aligns: [count + 4]Alignment = @splat(.@"8");
    var disps: [count + 4]i32 = @splat(0);
    const before: [4]i32 = .{ 0, 48, 96, 144 };
    disps[count..].* = before;
    // There is only room for the three that something names.
    sizes[call_frame] = 144;
    try run(gpa, insts.slice(), extra.items, &sizes, &aligns, &disps);
    try std.testing.expectEqual([4]i32{ 48, 96, 0, 144 }, disps[count..].*);

    // Without enough room everything stays.
    disps[count..].* = before;
    sizes[call_frame] = 143;
    try run(gpa, insts.slice(), extra.items, &sizes, &aligns, &disps);
    try std.testing.expectEqual(before, disps[count..].*);

    // The same if one byte is enough for every address.
    const small: [4]i32 = .{ 0, 8, 16, 24 };
    disps[count..].* = small;
    @memset(sizes[count..], 8);
    sizes[call_frame] = 128;
    try run(gpa, insts.slice(), extra.items, &sizes, &aligns, &disps);
    try std.testing.expectEqual(small, disps[count..].*);
}

const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = @import("../../InternPool.zig").Alignment;
const Mir = @import("Mir.zig");
const Slots = @import("Slots.zig");
const bits = @import("bits.zig");
const FrameIndex = bits.FrameIndex;
