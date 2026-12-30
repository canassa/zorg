//! Forgets where variables are if their slots could stay in memory only for a debugger, on finished MIR.
//!
//! Debug info says once for each variable where it is, for its whole scope. In Debug, all of them have a place that
//! holds their value (`CodeGen.keepsVariables`). In the other modes, code generation still names the slots of locals,
//! but `Slots.zig` must not touch a named slot: it would remove stores, or move the slot to a register.
//!
//! So this runs before it. Only slots whose address is taken keep their name, which `Slots` leaves alone anyway.
//! The others lose it: a debugger still knows the variable, but not its value. LLVM does not keep them either, see
//! `llvm::salvageDebugInfo` for what it tries first.
//!
//! A slot belongs to one local for the whole function, and every store to a named slot happens. So what is still
//! named is right at every instruction.

/// `frames_len` is the number of frame indices.
pub fn drop(gpa: Allocator, insts: Slice, extra: []const u32, frames_len: usize) Allocator.Error!void {
    const tags = insts.items(.tag);
    const ops = insts.items(.ops);
    const datas = insts.items(.data);

    const first = for (ops, datas, 0..) |op, data, index| {
        if (namedFrame(extra, op, data) != null) break index;
    } else return;

    var addressed: std.bit_set.Dynamic = try .initEmpty(gpa, frames_len);
    defer addressed.deinit(gpa);
    for (tags, ops, datas) |tag, op, data| {
        if (tag != .lea) continue;
        const mem = Slots.memory(extra, Slots.memoryPayload(op, data) orelse continue);
        if (mem.info.base == .frame) addressed.set(mem.base);
    }
    for (ops[first..], first..) |op, index| {
        if (addressed.isSet(namedFrame(extra, op, datas[index]) orelse continue)) continue;
        ops[index] = if (op == .pseudo_dbg_arg_m) .pseudo_dbg_arg_none else .pseudo_dbg_var_none;
        datas[index] = .{ .none = .{} };
    }
}

fn namedFrame(extra: []const u32, op: Mir.Inst.Ops, data: Mir.Inst.Data) ?u32 {
    switch (op) {
        .pseudo_dbg_arg_m, .pseudo_dbg_var_m => {},
        else => return null,
    }
    const mem = Slots.memory(extra, data.x.payload);
    return if (mem.info.base == .frame) mem.base else null;
}

test drop {
    const gpa = std.testing.allocator;
    const named: u32 = bits.FrameIndex.named_count;
    var extra: std.ArrayList(u32) = .empty;
    defer extra.deinit(gpa);
    var insts: std.MultiArrayList(Mir.Inst) = .empty;
    defer insts.deinit(gpa);
    const Base = @FieldType(bits.Memory, "base");
    const slot = struct {
        fn slot(index: u32) Base {
            return .{ .frame = @fromBackingInt(named + index) };
        }
    }.slot;
    // Only the second slot has an address. The load of the first one does not take it.
    for ([_]struct { Mir.Inst.Tag, Mir.Inst.Ops, Base }{
        .{ .pseudo, .pseudo_dbg_arg_m, slot(0) },
        .{ .pseudo, .pseudo_dbg_var_m, slot(0) },
        .{ .pseudo, .pseudo_dbg_var_m, slot(1) },
        .{ .pseudo, .pseudo_dbg_var_m, .{ .reg = .rax } },
        .{ .mov, .rm, slot(0) },
        .{ .lea, .rm, slot(1) },
        .{ .pseudo, .pseudo_dbg_var_m, slot(2) },
    }) |inst| {
        const payload: u32 = @intCast(extra.items.len);
        try insts.append(gpa, .{ .tag = inst[0], .ops = inst[1], .data = if (inst[1] == .rm)
            .{ .rx = .{ .fixes = ._, .r1 = .rcx, .payload = payload } }
        else
            .{ .x = .{ .payload = payload } } });
        const encoded: Mir.Memory = .encode(.{ .base = inst[2], .mod = .{ .rm = .{ .size = .qword } } });
        try extra.appendSlice(gpa, &.{ @bitCast(encoded.info), encoded.base, encoded.off, encoded.extra });
    }
    try drop(gpa, insts.slice(), extra.items, named + 3);
    try std.testing.expectEqualSlices(Mir.Inst.Ops, &.{
        .pseudo_dbg_arg_none, .pseudo_dbg_var_none, .pseudo_dbg_var_m, .pseudo_dbg_var_m, .rm, .rm, .pseudo_dbg_var_none,
    }, insts.items(.ops));
}

const Slice = std.MultiArrayList(Mir.Inst).Slice;

const Allocator = std.mem.Allocator;
const Mir = @import("Mir.zig");
const Slots = @import("Slots.zig");
const bits = @import("bits.zig");
const std = @import("std");
