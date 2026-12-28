//! Puts the address that a `lea` computes into the instructions that use it, on finished MIR.
//!
//! `DeadMoves` calls `fold` for each `lea` on its last way backwards through the code, where it knows which registers
//! are read later. Either all instructions that read the result can have the address in their own memory operand, and
//! the `lea` goes away, or nothing changes. If it had to stay for one of them, the others would only become longer.
//!
//! This only looks at the instructions from the `lea` up to the next label, and gives up if one of them uses the result
//! after another one wrote a register that the address is made from. The `lea` read these registers, so nothing in
//! front of it has to change.
//!
//! What `Slots` found out about the slots whose address is taken has to come from the code before this: afterwards, a
//! slot can look like one that only direct accesses change.

/// Which symbols `Emit` can put into any memory operand.
pub const Symbols = enum {
    none,
    /// Relative to the instruction, which leaves no place for an index.
    pcrel,
    absolute,
};

/// Most addresses are used at once, and this bounds the time that the others take.
const max_distance = 48;
const max_uses = 16;
/// An instruction less is worth this many bytes.
const max_added_bytes = 3;
/// Larger offsets could leave the part of the address space that relocations reach, or overflow in the frame.
const max_offset = 1 << 24;

/// `live` is read behind the `lea`. Returns the registers which are read there instead of its result, or `null` if
/// nothing changed.
pub fn fold(dead: *DeadMoves, lea: Mir.Inst.Index, live: DeadMoves.Set) ?u16 {
    if (dead.tags[lea] != .lea or dead.ops[lea] != .rm) return null;
    const result = dead.datas[lea].rx.r1;
    if (!result.isClass(.general_purpose) or result.size() != .qword) return null;
    const bit = DeadMoves.bitOf(result);
    if (live.regs() & bit == 0 or dead.kept.regs() & bit != 0) return null;

    const address = Slots.memory(dead.extra, dead.datas[lea].rx.payload);
    const regs = DeadMoves.addressRegs(address);
    if (regs & bit != 0 or !isUsable(dead, address)) return null;
    // `Emit` finds slots through one of these.
    const needed = regs | if (address.info.base == .frame) Slots.bit(.rsp) | Slots.bit(.rbp) else 0;

    var uses: [max_uses]Mir.Inst.Index = undefined;
    var uses_len: usize = 0;
    var is_changed = false;
    var index = lea + 1;
    while (true) : (index += 1) {
        if (dead.labels[index] != Slots.no_label) {
            if (dead.infos[index].live.regs() & bit != 0) return null;
            break;
        }
        if (index == dead.tags.len or index - lea > max_distance) return null;
        const tag = dead.tags[index];
        const op = dead.ops[index];
        const data = dead.datas[index];
        if (op == .pseudo_dead_none) continue;
        const info = &dead.infos[index];
        switch (info.effect) {
            .none, .first, .first_ax_dx, .both => {},
            .end => switch (tag) {
                .ret, .ud => {
                    if (info.reads.regs() & bit != 0) return null;
                    break;
                },
                .j => if (op != .inst) return null,
                else => return null,
            },
            .call => {
                if (info.reads.regs() & bit != 0) return null;
                if (info.ends or info.writes.regs() & bit != 0) break;
                if (info.writes.regs() & needed != 0) is_changed = true;
                continue;
            },
            .unknown => return null,
        }
        if (isJump(tag, op)) {
            if (dead.infos[data.inst.inst].live.regs() & bit != 0) return null;
            if (info.effect == .end) break;
            continue;
        }
        const written = info.written() orelse return null;
        if (info.reads.regs() & bit != 0) {
            if (is_changed or uses_len == uses.len or !isFoldable(dead, index, address, result)) return null;
            uses[uses_len] = index;
            uses_len += 1;
        }
        if (written & bit != 0) {
            // Without the other bytes, these are not all of the uses.
            if (Set.whole(bit).without(info.writes) != Set.none) return null;
            break;
        }
        if (written & needed != 0) is_changed = true;
    }

    if (addedBytes(dead, address, uses[0..uses_len]) > max_added_bytes) return null;
    for (uses[0..uses_len]) |use| {
        const payload = Slots.memoryPayload(dead.ops[use], dead.datas[use]).?;
        const folded = combine(address, Slots.memory(dead.extra, payload)).?;
        dead.extra[payload..][0..4].* = .{ @bitCast(folded.info), folded.base, folded.off, folded.extra };
        const reads = &dead.infos[use].reads;
        reads.* = reads.without(.whole(bit)).merge(.whole(regs));
    }
    return regs;
}

/// How many bytes the code grows by, about, if all `uses` have the address in their own operand instead of the `lea`.
fn addedBytes(dead: *const DeadMoves, address: Mir.Memory, uses: []const Mir.Inst.Index) i32 {
    // The `lea` has a prefix, an opcode and a byte for its registers, as a `mov` of an absolute address does.
    var added: i32 = -3 - operandBytes(dead, address, true);
    for (uses) |use| {
        const mem = Slots.memory(dead.extra, Slots.memoryPayload(dead.ops[use], dead.datas[use]).?);
        added += operandBytes(dead, combine(address, mem).?, dead.tags[use] == .lea) - operandBytes(dead, mem, false);
    }
    return added;
}

/// The size of the offset and of the byte for an index in a memory operand.
fn operandBytes(dead: *const DeadMoves, mem: Mir.Memory, is_lea: bool) i32 {
    const off: i32 = @bitCast(mem.off);
    switch (mem.info.base) {
        .nav, .uav => return if (dead.symbols == .absolute and !is_lea) 5 else 4,
        // The offset in the frame is not known here.
        .frame => return 2,
        else => {},
    }
    const base: u3 = @truncate(@as(Register, @fromBackingInt(@intCast(mem.base))).enc());
    const offset_bytes: i32 = if (off == 0 and base != 5) 0 else if (std.math.cast(i8, off) != null) 1 else 4;
    return offset_bytes + @intFromBool(mem.info.index != .none or base == 4);
}

/// Whether other instructions than `mov` and `lea` can have this address.
pub fn isUsable(dead: *const DeadMoves, address: Mir.Memory) bool {
    if (address.info.mod != .rm) return false;
    if (address.info.index != .none and !isPointer(address.info.index)) return false;
    return switch (address.info.base) {
        .reg => isPointer(@fromBackingInt(@intCast(address.base))),
        .frame => true,
        .uav => dead.symbols != .none,
        .nav => dead.symbols != .none and is_local: {
            const ip = dead.ip;
            const nav = ip.getNav(@fromBackingInt(address.base));
            break :is_local nav.getExtern(ip) == null and !nav.resolved.?.@"threadlocal";
        },
        .none, .table, .rip_inst, .lazy_sym, .extern_func => false,
    };
}

fn isPointer(reg: Register) bool {
    return reg.isClass(.general_purpose) and reg.size() == .qword;
}

/// Whether the instruction reads `result` only as the base of its memory operand, and can have `address` there.
fn isFoldable(dead: *const DeadMoves, index: Mir.Inst.Index, address: Mir.Memory, result: Register) bool {
    const tag = dead.tags[index];
    const op = dead.ops[index];
    const data = dead.datas[index];
    if (tag == .pseudo) return false;
    const mem = Slots.memory(dead.extra, Slots.memoryPayload(op, data) orelse return false);
    if (mem.info.base != .reg or mem.base != @backingInt(result) or mem.info.mod != .rm) return false;
    const bit = DeadMoves.bitOf(result);
    if (DeadMoves.bitOf(mem.info.index) == bit) return false;

    const others = operandRegs(op, data) orelse return false;
    if (others & bit != 0) switch (tag) {
        // The result of these replaces the address.
        .mov, .movzx, .movsx, .lea => if (op != .rm) return false,
        else => return false,
    };
    const implicit: u16 = if (dead.infos[index].effect == .first_ax_dx) Slots.bit(.rax) | Slots.bit(.rdx) else 0;
    if (implicit & bit != 0) return false;
    // The registers of the address could need a prefix that has no ah to bh.
    if ((op == .rm or op == .mr) and data.rx.r1.class() == .gphi) return false;

    const folded = combine(address, mem) orelse return false;
    switch (address.info.base) {
        .nav, .uav => {
            switch (op) {
                // The relocation is in the last four bytes.
                .rm, .mr, .m, .rrm, .rmr, .mrr => {},
                else => return false,
            }
            if (folded.info.index != .none and (dead.symbols != .absolute or tag == .lea)) return false;
            if (tag == .lea and !isPointer(data.rx.r1)) return false;
        },
        else => {},
    }
    return true;
}

/// The general purpose registers that are operands themselves.
fn operandRegs(op: Mir.Inst.Ops, data: Mir.Inst.Data) ?u16 {
    const bitOf = DeadMoves.bitOf;
    return switch (op) {
        .rm, .mr, .rmi_s, .rmi_u => bitOf(data.rx.r1),
        .rmr, .rrm, .mrr => bitOf(data.rrx.r1) | bitOf(data.rrx.r2),
        .rmi, .mri => bitOf(data.rix.r1),
        .rrmr => bitOf(data.rrrx.r1) | bitOf(data.rrrx.r2) | bitOf(data.rrrx.r3),
        .rrmi => bitOf(data.rrix.r1) | bitOf(data.rrix.r2),
        .m, .mi_s, .mi_u => 0,
        else => null,
    };
}

/// Returns `null` if no memory operand can have both.
fn combine(address: Mir.Memory, mem: Mir.Memory) ?Mir.Memory {
    if (address.info.index != .none and mem.info.index != .none) return null;
    const off = std.math.add(i32, @bitCast(address.off), @bitCast(mem.off)) catch return null;
    if (address.info.base != .reg and @abs(off) >= max_offset) return null;
    var folded = address;
    folded.off = @bitCast(off);
    folded.info.size = mem.info.size;
    if (mem.info.index != .none) {
        folded.info.index = mem.info.index;
        folded.info.scale = mem.info.scale;
    }
    return folded;
}

const bits = @import("bits.zig");
const DeadMoves = @import("DeadMoves.zig");
const isJump = @import("Jumps.zig").isJump;
const Mir = @import("Mir.zig");
const Register = bits.Register;
const Set = DeadMoves.Set;
const Slots = @import("Slots.zig");
const std = @import("std");
const Test = @import("SlotCheck.zig").Test;

test "an address does not move over a call that changes its register" {
    const gpa = std.testing.allocator;
    const lines = [_]Test.Line{
        .{ .push = .r13 },
        .{ .lea = .{ .r13, Test.qword(.{ .reg = .rdi }, 8) } },
        .call,
        .{ .load = .{ .rax, Test.qword(.{ .reg = .r13 }, 8) } },
        .{ .pop = .r13 },
        .ret,
    };
    // Whether the call changes rdi, which is where its argument is.
    for ([_]bool{ false, true }) |is_changed| {
        var code: Test = try .init(&lines);
        defer code.deinit();
        const insts = code.insts.slice();
        const calls = [_]DeadMoves.Call{.{
            .inst = 2,
            .reads = Slots.bit(.rdi),
            .writes = Slots.bit(.rax) | if (is_changed) Slots.bit(.rdi) else 0,
            .returns = true,
        }};
        const sizes: [bits.FrameIndex.named_count]u31 = @splat(64);
        const interface: DeadMoves.Interface = .{ .calls = &calls, .ret = Slots.bit(.rax), .cc = .auto };
        try Slots.runVerified(gpa, undefined, insts, code.extra.items, &.{}, &sizes, interface, null, &@import("encoder.zig").test_target);
        const mem = Slots.memory(code.extra.items, insts.items(.data)[3].rx.payload);
        try std.testing.expectEqual(if (is_changed) Register.r13 else .rdi, @as(Register, @fromBackingInt(@intCast(mem.base))));
    }
}

test "an address goes into its uses if that does not take many more bytes" {
    const mem = struct {
        fn mem(base: bits.Memory.Base, off: i32) Mir.Memory {
            return .encode(.{ .base = base, .mod = .{ .rm = .{ .size = .qword, .disp = off } } });
        }
    }.mem;
    const uav: bits.Memory.Base = .{ .uav = .{ .val = .none, .orig_ty = .none } };
    const reg: bits.Memory.Base = .{ .reg = .r8 };
    const max_len = 9;
    const Case = struct { is_folded: bool, address: Mir.Memory, offs: []const i32, symbols: Symbols = .absolute };
    for ([_]Case{
        .{ .is_folded = true, .address = mem(uav, 0), .offs = &.{0} },
        .{ .is_folded = true, .address = mem(uav, 0), .offs = &.{ 0, 8 } },
        .{ .is_folded = true, .address = mem(uav, 0), .offs = &.{ 0, 8 }, .symbols = .pcrel },
        .{ .is_folded = false, .address = mem(uav, 0), .offs = &.{ 0, 8, 16, 24 } },
        .{ .is_folded = false, .address = mem(uav, 0), .offs = &.{ 0, 8, 16, 24 }, .symbols = .pcrel },
        // The offset is as long in the register form.
        .{ .is_folded = true, .address = mem(uav, 0), .offs = &.{ 1000, 1008, 1016, 1024 } },
        .{ .is_folded = true, .address = mem(reg, 0), .offs = &.{ 0, 8, 16, 24, 32, 40 } },
        .{ .is_folded = true, .address = mem(reg, 16), .offs = &.{ 8, 16, 24, 32, 40, 48 } },
        .{ .is_folded = false, .address = mem(reg, 1000), .offs = &.{ 0, 8, 16, 24, 32, 40 } },
        .{ .is_folded = true, .address = mem(.{ .frame = .stack_frame }, 0), .offs = &.{ 0, 8, 16 } },
    }, 0..) |case, number| {
        const len = case.offs.len;
        var tags: [max_len]Mir.Inst.Tag = undefined;
        var ops: [max_len]Mir.Inst.Ops = undefined;
        var datas: [max_len]Mir.Inst.Data = undefined;
        var extra: [max_len * 4]u32 = undefined;
        for (0..len + 1) |i| {
            const m = if (i == 0) case.address else mem(.{ .reg = .rcx }, case.offs[i - 1]);
            extra[i * 4 ..][0..4].* = .{ @bitCast(m.info), m.base, m.off, m.extra };
            // All of the loads are needed.
            tags[i] = if (i < 2) .mov else .add;
            if (i == 0) tags[i] = .lea;
            ops[i] = .rm;
            datas[i] = .{ .rx = .{ .r1 = if (i == 0) .rcx else .rdx, .payload = @intCast(i * 4) } };
        }
        tags[len + 1], ops[len + 1], datas[len + 1] = .{ .ret, .none, .{ .none = .{} } };
        var labels: [max_len + 1]u32 = @splat(Slots.no_label);
        var infos: [max_len + 1]DeadMoves.Info = undefined;
        var slots: Slots = undefined;
        slots.tags = tags[0 .. len + 2];
        slots.ops = ops[0 .. len + 2];
        slots.datas = datas[0 .. len + 2];
        slots.extra = &extra;
        slots.labels = labels[0 .. len + 3];
        var dead: DeadMoves = .init(&slots, &.{}, .{ .calls = &.{}, .ret = Slots.bit(.rdx), .cc = .auto, .symbols = case.symbols }, infos[0 .. len + 3]);
        for (slots.tags, slots.ops, slots.datas, 0..) |t, o, d, i| dead.add(@intCast(i), Slots.effectOf(t, o, d));
        try dead.run(&.{});
        errdefer std.debug.print("case {d}\n", .{number});
        try std.testing.expectEqual(case.is_folded, tags[0] != .lea);
    }
}
