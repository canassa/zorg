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

    for (uses[0..uses_len]) |use| {
        const payload = Slots.memoryPayload(dead.ops[use], dead.datas[use]).?;
        const folded = combine(address, Slots.memory(dead.extra, payload)).?;
        dead.extra[payload..][0..4].* = .{ @bitCast(folded.info), folded.base, folded.off, folded.extra };
        const reads = &dead.infos[use].reads;
        reads.* = reads.without(.whole(bit)).merge(.whole(regs));
    }
    return regs;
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
