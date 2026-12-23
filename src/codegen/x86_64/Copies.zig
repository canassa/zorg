//! Lets instructions read a register from where it was copied, on finished MIR.
//!
//! Code generation copies a register when it needs the value in another one, to change it there or to pass
//! it to a call. If the instructions after the copy read the original instead, the copy often has no use left.
//! A copy that finds the value in its register already is removed.
//!
//! No register gets another value by this, only reads change. So variables that debug info finds in registers
//! stay readable.
//!
//! `Slots.reuse` goes over the code and tells `State` about everything that writes registers.
//! `SlotCheck.zig` proves the result with an implementation of its own.

/// Whether the instruction only copies one register to another.
pub fn isCopy(tag: Mir.Inst.Tag, op: Mir.Inst.Ops, data: Mir.Inst.Data) bool {
    if (tag != .mov or op != .rr or data.rr.fixes != ._) return false;
    for ([_]Register{ data.rr.r1, data.rr.r2 }) |reg| {
        // Frames use the other two.
        if (!reg.isClass(.general_purpose) or Slots.gpId(reg) == 4 or Slots.gpId(reg) == 5) return false;
    }
    return Slots.byteSize(data.rr.r1.size()) >= 4;
}

/// Makes the instruction read the registers from which those that it only reads were copied.
pub fn readOriginals(state: *const State, tag: Mir.Inst.Tag, op: Mir.Inst.Ops, data: *Mir.Inst.Data, extra: []u32) void {
    const reads_first = switch (tag) {
        .cmp, .@"test" => switch (op) {
            .rr => data.rr.fixes == ._,
            .ri_s, .ri_u => data.ri.fixes == ._,
            .rm => data.rx.fixes == ._,
            else => false,
        },
        .mul, .div, .call => op == .r,
        else => false,
    };
    const regs: [3]?*Register = switch (op) {
        .r => .{ if (reads_first) &data.r.r1 else null, null, null },
        // `xor a, a` does not depend on a register.
        .rr => if (reads_first) .{ &data.rr.r1, &data.rr.r2, null } else .{ if (data.rr.r1 != data.rr.r2) &data.rr.r2 else null, null, null },
        .rrr => .{ &data.rrr.r2, &data.rrr.r3, null },
        .rri_s, .rri_u => .{ &data.rri.r2, null, null },
        .ri_s, .ri_u => .{ if (reads_first) &data.ri.r1 else null, null, null },
        .rm => .{ if (reads_first) &data.rx.r1 else null, null, null },
        .mr => .{ &data.rx.r1, null, null },
        .rmr, .rrm => .{ &data.rrx.r2, null, null },
        .mrr => .{ &data.rrx.r1, &data.rrx.r2, null },
        .mri => .{ &data.rix.r1, null, null },
        else => @splat(null),
    };
    // No instruction can have both ah to bh and the registers that need a prefix.
    if (usesHighByte(op, data.*)) return;
    for (regs) |reg| if (reg) |r| switch (tag) {
        // The count has to be in cl.
        .sh, .sa, .ro, .rc => if (Slots.byteSize(r.size()) != 1) state.replace(r),
        // `DeadMoves` takes `xor a, a` for one that does not read `a`.
        .xor, .sub => {
            const old = r.*;
            state.replace(r);
            if (op == .rr and data.rr.r1 == data.rr.r2) r.* = old;
        },
        else => state.replace(r),
    };

    const payload = Slots.memoryPayload(op, data.*) orelse return;
    var mem = Slots.memory(extra, payload);
    if (mem.info.base == .reg) {
        var base: Register = @fromBackingInt(@intCast(mem.base));
        state.replace(&base);
        extra[payload + @offsetOf(Mir.Memory, "base") / 4] = @backingInt(base);
    }
    if (mem.info.mod == .rm and mem.info.index != .none) {
        var reg = mem.info.index;
        state.replace(&reg);
        mem.info.index = reg;
        extra[payload + @offsetOf(Mir.Memory, "info") / 4] = @bitCast(mem.info);
    }
}

fn usesHighByte(op: Mir.Inst.Ops, data: Mir.Inst.Data) bool {
    const regs: [2]Register = switch (op) {
        .rr => .{ data.rr.r1, data.rr.r2 },
        .rrr, .rri_s, .rri_u, .rmr, .rrm, .mrr, .mri => return false,
        .rm, .mr, .rmi_s, .rmi_u => .{ data.rx.r1, .none },
        .r => .{ data.r.r1, .none },
        .ri_s, .ri_u => .{ data.ri.r1, .none },
        else => .{ .none, .none },
    };
    // `isClass` would also be true for all other widths of rax to rbx.
    for (regs) |reg| if (reg != .none and reg.class() == .gphi) return true;
    return false;
}

pub const State = struct {
    /// Where the value of each register was copied from: the number of a register, and `narrow` if only
    /// the low 32 bits are the same.
    originals: [16]u8 align(16) = @splat(none),
    /// Has the bit of each register that is a copy.
    copied: u16 = 0,

    const Vector = @Vector(16, u8);
    const narrow = 0x10;
    const none = 0xff;
    const reg_mask: Vector = @splat(~@as(u8, narrow));

    /// The register is written.
    pub fn forget(state: *State, reg: Register) void {
        if (state.copied == 0) return;
        const id = Slots.gpId(reg);
        const originals: Vector = state.originals;
        const is_copy = originals & reg_mask == @as(Vector, @splat(id));
        state.originals = @select(u8, is_copy, @as(Vector, @splat(none)), originals);
        state.originals[id] = none;
        state.copied &= ~(@as(u16, @bitCast(is_copy)) | Slots.bit(reg));
    }

    /// Only r12 to r15 stay as they are, see `Slots.reuse`.
    pub fn call(state: *State) void {
        if (state.copied == 0) return;
        state.originals[0..12].* = @splat(none);
        for (state.originals[12..]) |*original| {
            if (original.* & 0xf < 12) original.* = none;
        }
        state.count();
    }

    fn count(state: *State) void {
        state.copied = @bitCast(@as(Vector, state.originals) != @as(Vector, @splat(none)));
    }

    pub fn merge(state: *State, other: *const State) void {
        if (state.copied == 0) return;
        const a: Vector = state.originals;
        const b: Vector = other.originals;
        const is_same = a & reg_mask == b & reg_mask;
        state.originals = @select(u8, is_same, a | b, @as(Vector, @splat(none)));
        state.count();
    }

    fn replace(state: *const State, reg: *Register) void {
        if (reg.* == .none or !reg.isClass(.general_purpose)) return;
        const original = state.originals[Slots.gpId(reg.*)];
        if (original == none) return;
        const bit_size = 8 * @as(u64, Slots.byteSize(reg.size()));
        if (original & narrow != 0 and bit_size > 32) return;
        reg.* = @as(Register, @fromBackingInt(@intCast(@backingInt(Register.rax) + (original & 0xf)))).toBitSize(bit_size);
    }

    /// Whether a copy would write what the register holds. `is_dword` has the bit of each register whose
    /// bits 32 to 63 are zero.
    pub fn has(state: *const State, dest: Register, source: Register, is_dword: u16) bool {
        const is_narrow = dest.size() == .dword;
        if (is_narrow and is_dword & Slots.bit(dest) == 0) return false;
        if (Slots.gpId(dest) == Slots.gpId(source)) return true;
        const original = state.originals[Slots.gpId(dest)];
        return original != none and original & 0xf == Slots.gpId(source) and (is_narrow or original & narrow == 0);
    }

    /// Follows a copy, after `forget`.
    pub fn copy(state: *State, dest: Register, source: Register, is_dword: u16) void {
        if (Slots.gpId(dest) == Slots.gpId(source)) return;
        const is_narrow = dest.size() == .dword and is_dword & Slots.bit(source) == 0;
        state.originals[Slots.gpId(dest)] = Slots.gpId(source) | if (is_narrow) @as(u8, narrow) else 0;
        state.copied |= Slots.bit(dest);
    }
};

const bits = @import("bits.zig");
const Mir = @import("Mir.zig");
const Register = bits.Register;
const Slots = @import("Slots.zig");
