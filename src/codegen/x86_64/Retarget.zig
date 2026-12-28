//! Lets instructions compute a value in the register where a copy would put it, on finished MIR.
//!
//! Code generation computes a new value in a register of its own and then copies it to where it belongs:
//! `mov a, b; add a, 1; mov b, a` for `b += 1`. `DeadMoves` calls `merge` for each copy on its last way backwards
//! through the code, where it knows which registers are read later. If nothing needs `a` behind the copy, everything
//! from the instruction that gives `a` all of its bytes on uses `b` instead, and the copy goes away. So does the first
//! copy, if there is one.
//!
//! This stays between two labels, because it does not know the values that come from other paths.

/// Most copies are right behind the computation, and this bounds the time that the others take.
const max_distance = 48;

/// `live` is read behind the copy, and the registers of `leaving` also behind a label or a jump. Returns whether the
/// copy is not needed any more.
pub fn merge(dead: *DeadMoves, copy: Mir.Inst.Index, live: Set, leaving: u16) bool {
    if (!Copies.isCopy(dead.tags[copy], dead.ops[copy], dead.datas[copy])) return false;
    const dest = dead.datas[copy].rr.r1;
    const source = dead.datas[copy].rr.r2;
    const a = DeadMoves.bitOf(source);
    const b = DeadMoves.bitOf(dest);
    if (a == b or dead.kept.regs() & (a | b) != 0) return false;
    if (leaving & a != 0) return false;
    const last = if (live.regs() & a == 0) copy else lastRead(dead, copy, a, b) orelse return false;

    // A copy of 4 bytes fills the upper half with zeros, so the last instruction that writes that has to do the same.
    var needs_zeros = Slots.byteSize(dest.size()) == 4;
    var writes_zeros = false;
    var reads_upper = false;
    var reads_dest = false;
    var index = copy;
    while (true) {
        if (dead.labels[index] != Slots.no_label or index == 0 or copy - index == max_distance) return false;
        index -= 1;
        const tag = dead.tags[index];
        const op = dead.ops[index];
        const data = dead.datas[index];
        if (op == .pseudo_dead_none) continue;
        const info = &dead.infos[index];
        if (isJump(tag, op)) {
            if (op == .inst and data.inst.fixes == ._mp) return false;
            if (dead.infos[data.inst.inst].live.regs() & (a | b) != 0) return false;
            continue;
        }
        const written = info.written() orelse return false;
        const reads = info.reads.regs();
        // The two are only the same until one of them changes.
        if (written & b != 0 or reads_dest and written & a != 0 and !isCopyOf(tag, op, data, b)) return false;
        if ((written | reads) & a == 0) {
            if (reads & b != 0) reads_dest = true;
            continue;
        }
        const names = Names.of(op, data, dead.extra) orelse return false;
        if (!canRename(tag, op, info.effect, names, a, written)) return false;
        const reg = if (Slots.isMemoryFirst(op)) null else Slots.firstRegister(op, data);

        if (written & a != 0) {
            const size = Slots.byteSize(reg.?.size());
            const has_zeros = size == 4 and writesZeros(tag);
            if (size >= 4 and needs_zeros and !has_zeros) return false;
            if (has_zeros) needs_zeros = false;
            // Its result replaces the old value, even if that is the base of its address.
            const is_first = (switch (tag) {
                .mov, .movzx, .movsx, .lea => true,
                else => reads & a == 0,
            }) and Set.whole(a).without(info.writes) == Set.none;
            if (is_first and (reads & a == 0 or op == .rm)) {
                if (!isCopyOf(tag, op, data, b)) break;
                // The upper half of the original can have something else than that of the copy.
                const can_drop = size == 8 or writes_zeros and !reads_upper;
                if (!can_drop and reads_dest) return false;
                if (can_drop) {
                    dead.tags[index] = .pseudo;
                    dead.ops[index] = .pseudo_dead_none;
                    dead.datas[index] = .{ .none = .{} };
                }
                break;
            }
            if (has_zeros) {
                writes_zeros = true;
                // What is behind this reads the zeros.
                reads_upper = false;
            }
        }
        if (reads & a != 0 and names.upper & a != 0) reads_upper = true;
        if (reads & b != 0) reads_dest = true;
    }

    const first = index;
    while (index <= last) : (index += 1) {
        if (index == copy) continue;
        const tag = dead.tags[index];
        const op = dead.ops[index];
        if (op == .pseudo_dead_none or isJump(tag, op)) continue;
        const info = &dead.infos[index];
        const written = info.written() orelse continue;
        if ((written | info.reads.regs()) & a == 0) continue;
        const data = &dead.datas[index];
        // What the first instruction reads is an older value.
        if (index == first and tag != .xor and tag != .sub)
            replace(fieldsOf(op, data).?[0].?, a, dest)
        else
            rename(op, data, dead.extra, a, dest);
        const effect = info.effect;
        info.* = .{ .live = info.live };
        dead.addAgain(index, effect);
    }
    return true;
}

/// `Copies` lets instructions read `a` behind the copy. Returns the last of them if all can read `b` again.
fn lastRead(dead: *const DeadMoves, copy: Mir.Inst.Index, a: u16, b: u16) ?Mir.Inst.Index {
    var last = copy;
    var is_changed = false;
    var index = copy + 1;
    while (true) : (index += 1) {
        if (dead.labels[index] != Slots.no_label) return if (dead.infos[index].live.regs() & a == 0) last else null;
        if (index == dead.tags.len or index - copy > max_distance) return null;
        const tag = dead.tags[index];
        const op = dead.ops[index];
        const data = dead.datas[index];
        if (op == .pseudo_dead_none) continue;
        const info = &dead.infos[index];
        if (isJump(tag, op)) {
            if (dead.infos[data.inst.inst].live.regs() & a != 0) return null;
            if (op == .inst and data.inst.fixes == ._mp) return last;
            continue;
        }
        const reads = info.reads.regs();
        const written = info.written() orelse {
            if (reads & a != 0) return null;
            if (info.effect == .end) return if (tag == .j) null else last;
            if (info.effect != .call) return null;
            if (info.ends or info.writes.regs() & a != 0) return last;
            if (info.writes.regs() & b != 0) is_changed = true;
            continue;
        };
        if (reads & a != 0) {
            if (is_changed or written & a != 0) return null;
            const names = Names.of(op, data, dead.extra) orelse return null;
            if (!canRename(tag, op, info.effect, names, a, written)) return null;
            last = index;
        } else if (written & a != 0) {
            return if (Set.whole(a).without(info.writes) == Set.none) last else null;
        }
        if (written & b != 0) is_changed = true;
    }
}

/// Whether this is `mov a, b`, with at least 4 bytes.
fn isCopyOf(tag: Mir.Inst.Tag, op: Mir.Inst.Ops, data: Mir.Inst.Data, b: u16) bool {
    return Copies.isCopy(tag, op, data) and DeadMoves.bitOf(data.rr.r2) == b;
}

/// The instructions that fill the upper half with zeros when they write 4 bytes. `bt` writes nothing, and `bsf` can
/// leave the register as it was.
fn writesZeros(tag: Mir.Inst.Tag) bool {
    return switch (tag) {
        .mov, .movzx, .movsx, .lea, .add, .sub, .@"and", .@"or", .xor, .neg, .not, .sh, .sa, .ro, .mul => true,
        else => false,
    };
}

/// Whether `a` is only where the instruction has a name for it, and any other register can be there.
fn canRename(tag: Mir.Inst.Tag, op: Mir.Inst.Ops, effect: Slots.Effect, names: Names, a: u16, written: u16) bool {
    // No instruction can have both ah to bh and the registers that need a prefix.
    if (names.has_high_byte) return false;
    switch (effect) {
        .none, .first => {},
        .first_ax_dx => if (written & a & (Slots.bit(.rax) | Slots.bit(.rdx)) != 0) return false,
        .both, .call, .end, .unknown => return false,
    }
    return switch (tag) {
        // The count has to be in cl.
        .sh, .sa, .ro, .rc => a != Slots.bit(.rcx) or op == .ri_s or op == .ri_u or op == .mi_s or op == .mi_u,
        .in => false,
        else => true,
    };
}

/// The general purpose registers in the operands of an instruction.
const Names = struct {
    /// Those whose upper half matters if the instruction reads them.
    upper: u16 = 0,
    has_high_byte: bool = false,

    /// Returns `null` if there could be others.
    fn of(op: Mir.Inst.Ops, data: Mir.Inst.Data, extra: []const u32) ?Names {
        var copy = data;
        const fields = fieldsOf(op, &copy) orelse return null;
        var names: Names = .{};
        for (fields) |field| {
            const reg = (field orelse continue).*;
            if (DeadMoves.bitOf(reg) == 0) continue;
            if (reg.class() == .gphi) names.has_high_byte = true;
            if (Slots.byteSize(reg.size()) == 8) names.upper |= DeadMoves.bitOf(reg);
        }
        if (Slots.memoryPayload(op, data)) |payload| names.upper |= DeadMoves.addressRegs(Slots.memory(extra, payload));
        return names;
    }
};

fn rename(op: Mir.Inst.Ops, data: *Mir.Inst.Data, extra: []u32, a: u16, dest: Register) void {
    for (fieldsOf(op, data).?) |field| if (field) |reg| replace(reg, a, dest);
    const payload = Slots.memoryPayload(op, data.*) orelse return;
    var mem = Slots.memory(extra, payload);
    if (mem.info.base == .reg) {
        var base: Register = @fromBackingInt(@intCast(mem.base));
        replace(&base, a, dest);
        mem.base = @backingInt(base);
    }
    if (mem.info.mod == .rm) {
        var mem_index = mem.info.index;
        replace(&mem_index, a, dest);
        mem.info.index = mem_index;
    }
    extra[payload..][0..4].* = .{ @bitCast(mem.info), mem.base, mem.off, mem.extra };
}

fn replace(reg: *Register, a: u16, dest: Register) void {
    if (DeadMoves.bitOf(reg.*) == a) reg.* = dest.toBitSize(8 * @as(u64, Slots.byteSize(reg.size())));
}

fn fieldsOf(op: Mir.Inst.Ops, data: *Mir.Inst.Data) ?[4]?*Register {
    return switch (op) {
        .r => .{ &data.r.r1, null, null, null },
        .rr => .{ &data.rr.r1, &data.rr.r2, null, null },
        .rrr => .{ &data.rrr.r1, &data.rrr.r2, &data.rrr.r3, null },
        .rrrr => .{ &data.rrrr.r1, &data.rrrr.r2, &data.rrrr.r3, &data.rrrr.r4 },
        .rrri => .{ &data.rrri.r1, &data.rrri.r2, &data.rrri.r3, null },
        .rri_s, .rri_u => .{ &data.rri.r1, &data.rri.r2, null, null },
        .ri_s, .ri_u, .ri_64 => .{ &data.ri.r1, null, null, null },
        .rm, .mr, .rmi_s, .rmi_u => .{ &data.rx.r1, null, null, null },
        .rmr, .rrm, .mrr => .{ &data.rrx.r1, &data.rrx.r2, null, null },
        .rmi, .mri => .{ &data.rix.r1, null, null, null },
        .rrmr => .{ &data.rrrx.r1, &data.rrrx.r2, &data.rrrx.r3, null },
        .rrmi => .{ &data.rrix.r1, &data.rrix.r2, null, null },
        .m, .mi_s, .mi_u => @splat(null),
        else => null,
    };
}

const bits = @import("bits.zig");
const Copies = @import("Copies.zig");
const DeadMoves = @import("DeadMoves.zig");
const isJump = @import("Jumps.zig").isJump;
const Mir = @import("Mir.zig");
const Register = bits.Register;
const Set = DeadMoves.Set;
const Slots = @import("Slots.zig");
const std = @import("std");
const Test = @import("SlotCheck.zig").Test;

test "a value does not stay in a register that a call changes" {
    const gpa = std.testing.allocator;
    const lines = [_]Test.Line{
        .{ .push = .r13 },
        .{ .load = .{ .r13, Test.qword(.{ .reg = .rdx }, 0) } },
        .{ .move = .{ .rdi, .r13 } },
        .call,
        .{ .move = .{ .rax, .r13 } },
        .{ .pop = .r13 },
        .ret,
    };
    // Whether the call changes rdi, which is where its argument is.
    for ([_]bool{ false, true }) |is_changed| {
        var code: Test = try .init(&lines);
        defer code.deinit();
        const insts = code.insts.slice();
        const calls = [_]DeadMoves.Call{.{
            .inst = 3,
            .reads = Slots.bit(.rdi),
            .writes = Slots.bit(.rax) | if (is_changed) Slots.bit(.rdi) else 0,
            .returns = true,
        }};
        const sizes: [bits.FrameIndex.named_count]u31 = @splat(64);
        const interface: DeadMoves.Interface = .{ .calls = &calls, .ret = Slots.bit(.rax), .cc = .auto };
        try Slots.runVerified(gpa, undefined, insts, code.extra.items, &.{}, &sizes, interface, null, &@import("encoder.zig").test_target);
        try std.testing.expectEqual(if (is_changed) bits.Register.r13 else .rdi, insts.items(.data)[4].rr.r2);
    }
}
