//! Lets a load extend its result itself, instead of an instruction behind it, on finished MIR.
//!
//! A load only gets the type of the memory, and the conversion to a larger type is an instruction of its own.
//! `DeadMoves` calls `merge` for each extension of a register on its last way backwards through the code, where it
//! knows which registers are read later. If the bytes come from a load in front of it that nothing else reads, the
//! load becomes `movzx` or `movsx`, which also does not wait for the last value of the register like a load of
//! fewer than 4 bytes does.
//!
//! The load stays where it is and reads the same bytes, so stores between the two do not matter.

/// Code generation puts the extension right behind the load, but debug info and other operands can be between them.
const max_distance = 16;

/// `live` is read behind the extension. Returns whether it is not needed any more.
pub fn merge(dead: *DeadMoves, extension: Mir.Inst.Index, live: DeadMoves.Set) bool {
    const tag = dead.tags[extension];
    if (tag != .movzx and tag != .movsx or dead.ops[extension] != .rr) return false;
    const data = dead.datas[extension].rr;
    if (!data.r1.isClass(.general_purpose) or !data.r2.isClass(.general_purpose)) return false;
    // The others keep some of the bytes that were in the register.
    if (Slots.byteSize(data.r1.size()) < 4) return false;
    const source = DeadMoves.bitOf(data.r2);
    const regs = source | DeadMoves.bitOf(data.r1);
    if (dead.kept.regs() & regs != 0 or live.regs() & regs & ~DeadMoves.bitOf(data.r1) != 0) return false;

    var index = extension;
    while (true) {
        // A jump to here does not come from the load.
        if (dead.labels[index] != Slots.no_label or index == 0 or extension - index == max_distance) return false;
        index -= 1;
        if (dead.ops[index] == .pseudo_dead_none) continue;
        const info = &dead.infos[index];
        const written = DeadMoves.writtenBy(dead.tags[index], dead.ops[index], dead.datas[index]) orelse return false;
        if (written & source != 0) break;
        if ((written | info.reads.regs()) & regs != 0) return false;
    }

    if (dead.ops[index] != .rm) return false;
    const load = dead.datas[index].rx;
    if (load.fixes != ._ or !load.r1.isClass(.general_purpose)) return false;
    const mem = Slots.memory(dead.extra, load.payload);
    if (mem.info.mod != .rm) return false;
    switch (mem.info.base) {
        .reg, .frame => {},
        // `Emit` knows only some instructions with symbols.
        else => return false,
    }
    const size = Slots.byteSize(data.r2.size());
    if (Slots.byteSize(mem.info.size) != size) return false;
    switch (dead.tags[index]) {
        .mov => if (Slots.byteSize(load.r1.size()) != size) return false,
        .movzx => {},
        else => return false,
    }

    dead.tags[index] = tag;
    dead.datas[index] = .{ .rx = .{ .fixes = data.fixes, .r1 = data.r1, .payload = load.payload } };
    dead.infos[index] = .{ .live = dead.infos[index].live };
    dead.add(index, .first);
    return true;
}

const DeadMoves = @import("DeadMoves.zig");
const Mir = @import("Mir.zig");
const Slots = @import("Slots.zig");
