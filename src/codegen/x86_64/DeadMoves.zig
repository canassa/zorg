//! Removes instructions whose result nothing reads, on finished MIR.
//!
//! `Slots.reuse` lets instructions read values from other registers, so many copies and loads are not needed any
//! more. This goes over the code backwards and follows which registers are read later. An instruction that writes
//! only a register or flags that nothing reads goes away, and what it reads is not needed because of it either.
//! Without loops, going through the code once is enough. With loops, it repeats that until the registers which are
//! read at the start of each loop do not change any more.
//!
//! The last time, `Extensions.zig` merges loads with the extensions behind them, `Retarget.zig` computes values where
//! copies would put them, and `Addresses.zig` lets instructions have an address in their memory operand instead of a
//! `lea`.
//!
//! Registers that debug info names keep all their values. `SlotCheck.zig` proves the result with an implementation
//! of its own.

const DeadMoves = @This();

tags: []Mir.Inst.Tag,
ops: []Mir.Inst.Ops,
datas: []Mir.Inst.Data,
extra: []u32,
ip: *const InternPool,
/// `Slots.no_label` for each instruction that no jump leads to.
labels: []const u32,
table: []const Mir.Inst.Index,
/// See `Slots.findTables`.
table_ends: []const u32,
infos: []Info,
/// These are always read.
kept: Set,
/// The registers that hold the address of a constant without a name at the instruction that `add` got last.
constants: u16 = 0,
/// A return reads these: the result, and what the caller expects back.
returned: u16,
cc: std.lang.CallingConvention,
symbols: Addresses.Symbols,

/// What codegen knows about the registers of calls and of the function.
pub const Interface = struct {
    calls: []const Call,
    /// Hold the result when the function returns.
    ret: u16,
    /// The vector registers among them, by their number.
    ret_vectors: u16 = 0,
    cc: std.lang.CallingConvention,
    symbols: Addresses.Symbols = .none,
    /// `null` if the function can not save more registers than it does.
    frame: ?Frame = null,
    /// For `SlotCheck`: registers that no instruction reads without naming them. The function only uses them
    /// because `SlotRegisters` made it save them.
    unnamed: u16 = 0,

    pub const Frame = struct {
        /// The index in `Mir.extra` of memory for a `lea` of rsp at the end of the function. Nothing else uses it.
        restore: u32,
        /// What rsp is aligned to behind the start of the function. Without an instruction that aligns it, this comes
        /// from the caller and from the size of the frame.
        alignment: u32,
    };
};

/// Every call has to be in the list of these, no matter how it was generated. The passes only know from here what a
/// call reads and writes. `Slots` does nothing in a function where one is missing.
pub const Call = struct {
    inst: Mir.Inst.Index,
    /// The general purpose registers with arguments, by `Slots.gpId`.
    reads: u16,
    /// The callee can leave anything in these.
    writes: u16,
    /// Otherwise nothing runs from here into the code behind it, which is often another cold path.
    returns: bool,
};

/// An instruction that writes 1 or 2 bytes of a register leaves the others as they were, so it matters in a loop
/// whether anything reads those.
pub const Set = packed struct(u64) {
    /// The lowest byte of each general purpose register, by `Slots.gpId`.
    first: u16 = 0,
    second: u16 = 0,
    /// All other bytes.
    upper: u16 = 0,
    flags: bool = false,
    _: u15 = 0,

    pub const none: Set = .{};
    pub const all: Set = .{ .first = std.math.maxInt(u16), .second = std.math.maxInt(u16), .upper = std.math.maxInt(u16), .flags = true };

    /// All bytes of these registers.
    pub fn whole(mask: u16) Set {
        return .{ .first = mask, .second = mask, .upper = mask };
    }

    /// The bytes that the name of a register stands for.
    pub fn of(reg: Register) Set {
        return parts[@backingInt(reg)];
    }

    const parts: [256]Set = table: {
        var table: [256]Set = @splat(.none);
        @setEvalBranchQuota(10_000);
        for (std.enums.values(Register)) |reg| {
            const mask = bitOf(reg);
            if (mask == 0) continue;
            table[@backingInt(reg)] = if (reg.class() == .gphi) .{ .second = mask } else switch (Slots.byteSize(reg.size())) {
                1 => .{ .first = mask },
                2 => .{ .first = mask, .second = mask },
                else => .whole(mask),
            };
        }
        break :table table;
    };

    /// The bytes of the register `from` are the same ones of `to` now.
    fn move(set: Set, from: u16, to: u16) Set {
        const moved: Set = .{
            .first = if (set.first & from != 0) to else 0,
            .second = if (set.second & from != 0) to else 0,
            .upper = if (set.upper & from != 0) to else 0,
        };
        return set.without(.whole(from)).merge(moved);
    }

    /// The registers with any bytes in this.
    pub fn regs(set: Set) u16 {
        return set.first | set.second | set.upper;
    }

    /// The registers with all bytes in this.
    fn wholeRegs(set: Set) u16 {
        return set.first & set.second & set.upper;
    }

    pub fn merge(a: Set, b: Set) Set {
        return @bitCast(@as(u64, @bitCast(a)) | @as(u64, @bitCast(b)));
    }

    pub fn without(a: Set, b: Set) Set {
        return @bitCast(@as(u64, @bitCast(a)) & ~@as(u64, @bitCast(b)));
    }

    fn overlaps(a: Set, b: Set) bool {
        return @as(u64, @bitCast(a)) & @as(u64, @bitCast(b)) != 0;
    }
};

pub const Info = struct {
    reads: Set = .none,
    /// All of these are written, without the bytes or flags that can stay as they were.
    writes: Set = .none,
    /// What is read from here on, if this is a label.
    live: Set = .none,
    /// Everything that the instruction can change, if it can go away.
    result: Set = .all,
    effect: Slots.Effect = .unknown,
    /// See `written`.
    changed: u16 = 0,
    /// This is a call that does not return.
    ends: bool = false,
    /// For `SlotRegisters`.
    use: SlotRegisters.Use = .none,

    /// All general purpose registers that are not the same afterwards, even if only some of their bytes change.
    /// `null` if the instruction can do more than that, or the next one does not always run.
    pub fn written(info: *const Info) ?u16 {
        return switch (info.effect) {
            .none, .first, .first_ax_dx, .both => info.changed,
            .call, .end, .unknown => null,
        };
    }
};

/// `infos` has one more entry than there are instructions. `add` has to run for each instruction after this.
pub fn init(slots: *const Slots, table: []const Mir.Inst.Index, interface: Interface, infos: []Info) DeadMoves {
    var dead: DeadMoves = .{
        .tags = slots.tags,
        .ops = slots.ops,
        .datas = slots.datas,
        .extra = slots.extra,
        .ip = slots.ip,
        .labels = slots.labels,
        .table = table,
        .table_ends = slots.table_ends,
        .infos = infos,
        .kept = .whole(Slots.bit(.rsp) | Slots.bit(.rbp)),
        .returned = interface.ret,
        .cc = interface.cc,
        .symbols = interface.symbols,
    };
    for (abi.getCalleePreservedRegs(interface.cc)) |reg| dead.returned |= bitOf(reg);
    @memset(infos, .{});
    for (interface.calls) |call| {
        infos[call.inst].ends = !call.returns;
        infos[call.inst].effect = .call;
    }
    infos[dead.tags.len].live = .all;
    return dead;
}

/// Returns the first call that is not in the list, before `add` runs for it.
pub fn unknownCall(dead: *const DeadMoves) ?Mir.Inst.Index {
    return for (dead.tags, dead.infos[0..dead.tags.len], 0..) |tag, *info, index| {
        if (tag == .call and info.effect != .call) break @intCast(index);
    } else null;
}

/// `add` ran for all instructions.
pub fn run(dead: *DeadMoves, calls: []const Call) error{LoopNeedsMore}!void {
    dead.findNeeded(calls, null);
    try dead.remove();
}

/// Finds out what is needed at each label, and with it where the slots in `registers` are.
pub fn findNeeded(dead: *DeadMoves, calls: []const Call, registers: ?*SlotRegisters) void {
    for (calls) |call| {
        const data = dead.datas[call.inst];
        const callee: u16 = if (dead.ops[call.inst] == .r) bitOf(data.r.r1) else addressOf(dead.extra, dead.ops[call.inst], data);
        dead.infos[call.inst] = .{
            .reads = .whole(call.reads | callee),
            .writes = Set.whole(call.writes).merge(.{ .flags = true }),
            .effect = .call,
            .ends = !call.returns,
        };
    }
    const has_loop = std.mem.findScalar(u32, dead.labels, Slots.opaque_label) != null;
    if (registers) |pass| {
        while (dead.walk(.slots, pass) and has_loop) {}
    } else if (has_loop) while (dead.walk(.registers, {})) {};
}

/// Removes what is not read any more after other instructions went away.
///
/// A jump back only knows what its loop needed when this started. If the loop needs more in the end, something that it
/// needs can be gone already. That would be a mistake in one of the passes, and the function can not be used then.
pub fn remove(dead: *DeadMoves) error{LoopNeedsMore}!void {
    if (dead.walk(.last, {})) return error.LoopNeedsMore;
}

/// Returns whether a label that comes before a jump to it needs more registers than was known at the jump.
fn walk(dead: *DeadMoves, comptime kind: enum { registers, slots, last }, pass: if (kind == .slots) *SlotRegisters else void) bool {
    const is_last = kind == .last;
    if (kind == .slots) pass.restart();
    defer if (kind == .slots) {
        pass.is_first_walk = false;
    };
    var changed = false;
    var live: Set = .all;
    // The registers whose values a label or a jump behind this needs. `Retarget` can not do anything about them.
    var leaving: u16 = 0xffff;
    var index = dead.tags.len;
    while (index > 0) {
        index -= 1;
        const info = &dead.infos[index];
        const op = dead.ops[index];
        const tag = dead.tags[index];
        if (op != .pseudo_dead_none) {
            switch (tag) {
                .ret, .ud => {
                    live = .none;
                    if (kind == .slots) pass.end(false);
                },
                .call => if (info.ends) {
                    live = .none;
                    if (kind == .slots) pass.end(true);
                },
                .j => if (op != .inst) {
                    live = .none;
                    const targets = dead.targetsOf(@intCast(index));
                    for (targets) |target| live = live.merge(dead.infos[target].live);
                    if (kind == .slots) pass.jumpTable(@intCast(index), targets);
                } else if (dead.datas[index].inst.fixes == ._mp) {
                    live = .none;
                    if (kind == .slots) pass.end(false);
                },
                else => {},
            }
            // Nothing gets behind this, except for the targets of a table.
            if (is_last and (info.effect == .end or info.ends)) leaving = live.regs();
            if (isJump(tag, op)) {
                const label = dead.datas[index].inst.inst;
                if (kind == .slots) pass.jump(@intCast(index), label);
                const target = dead.infos[label].live;
                live = live.merge(target);
                if (is_last) leaving |= target.regs();
            }
            if (is_last and tag == .lea) if (Addresses.fold(dead, @intCast(index), live)) |regs| {
                live = live.without(info.writes).merge(.whole(regs));
            };
            if (kind == .slots) pass.step(@intCast(index), info, live);
            var is_needed = info.result.overlaps(live.merge(dead.kept));
            if (is_last and is_needed) {
                if (Extensions.merge(dead, @intCast(index), live)) {
                    is_needed = false;
                } else if (tag == .mov and op == .rr and Retarget.merge(dead, @intCast(index), live, leaving)) {
                    is_needed = false;
                    // What read the source behind the copy reads the target now, and can need more bytes than what read the
                    // target before. With the source still in `live`, an older instruction that writes it would stay,
                    // although what that one reads is already gone.
                    const copy = dead.datas[index].rr;
                    live = live.move(bitOf(copy.r2), bitOf(copy.r1));
                }
            }
            if (is_needed) {
                live = live.without(info.writes).merge(info.reads);
                if (is_last) leaving &= ~info.writes.wholeRegs();
            } else if (is_last) {
                dead.tags[index] = .pseudo;
                dead.ops[index] = .pseudo_dead_none;
                dead.datas[index] = .{ .none = .{} };
            }
        }
        if (dead.labels[index] == Slots.no_label) continue;
        if (dead.labels[index] == Slots.opaque_label and live.without(info.live) != Set.none) changed = true;
        if (kind == .slots) {
            if (pass.label(@intCast(index)) and dead.labels[index] == Slots.opaque_label) changed = true;
        }
        info.live = info.live.merge(live);
        if (is_last) leaving = info.live.regs();
    }
    return changed;
}

/// The labels that a jump through a table can lead to. Without knowing its table, these are those of all tables.
pub fn targetsOf(dead: *const DeadMoves, index: Mir.Inst.Index) []const Mir.Inst.Index {
    const start = Slots.tableStart(dead.tags[index], dead.ops[index], dead.datas[index], dead.extra, dead.table.len) orelse
        return dead.table;
    const end = dead.table_ends[start];
    return if (end == 0) dead.table else dead.table[start..end];
}

/// `effect` is that of the instruction.
pub fn add(dead: *DeadMoves, index: Mir.Inst.Index, effect: Slots.Effect) void {
    const tag = dead.tags[index];
    const op = dead.ops[index];
    const data = dead.datas[index];
    const info = &dead.infos[index];
    info.effect = effect;
    info.changed = writtenBy(tag, op, data, effect);
    if (dead.labels[index] != Slots.no_label) dead.constants = 0;
    const constants = dead.constants;
    dead.constants &= if (info.written()) |regs| ~regs else 0;
    if (tag == .lea and data.rx.r1.size() == .qword and dead.isConstant(op, data, constants)) dead.constants |= bitOf(data.rx.r1);
    if (tag == .pseudo) switch (op) {
        .pseudo_dbg_arg_ro, .pseudo_dbg_var_ro => {
            dead.kept = dead.kept.merge(.whole(bitOf(data.ro.reg)));
            return;
        },
        .pseudo_dbg_arg_m, .pseudo_dbg_var_m => {
            dead.kept = dead.kept.merge(.whole(addressOf(dead.extra, op, data)));
            return;
        },
        .pseudo_j_z_and_np_inst, .pseudo_j_nz_or_p_inst => {
            info.reads.flags = true;
            return;
        },
        .pseudo_pop_reg_list => {
            const regs = abi.getCalleePreservedRegs(dead.cc);
            var it = data.reg_list.iterator(.{});
            var written: u16 = 0;
            while (it.next()) |i| written |= bitOf(regs[i]);
            info.writes = .whole(written);
            // Most functions end with this, so `written` has to know all of them.
            info.effect = .first;
            info.changed = written | Slots.bit(.rsp);
            return;
        },
        else => if (@backingInt(op) >= @backingInt(Mir.Inst.Ops.pseudo_cfi_def_cfa_ri_s) and
            @backingInt(op) <= @backingInt(Mir.Inst.Ops.pseudo_cfi_escape_bytes))
        {
            info.effect = .none;
            return;
        },
    };
    switch (effect) {
        .unknown, .call => {
            info.reads = .all;
            return;
        },
        .end => switch (tag) {
            .ret => {
                info.reads = .whole(dead.returned);
                return;
            },
            .ud => return,
            else => {},
        },
        .none => if (tag == .pseudo) return,
        .both => {
            info.reads = Set.whole(bitOf(data.rr.r1) | bitOf(data.rr.r2)).merge(.{ .flags = true });
            return;
        },
        .first, .first_ax_dx => {},
    }

    var first: Register = .none;
    // An instruction reads no other bytes of its operands than those that they name.
    var reads: Set = .none;
    var payload: ?u32 = null;
    // The name of the instruction has nothing before or after its tag. The others are vector instructions.
    var is_plain = false;
    switch (op) {
        .r => {
            first = data.r.r1;
            is_plain = data.r.fixes == ._;
        },
        .rr => {
            first = data.rr.r1;
            reads = .of(data.rr.r2);
            is_plain = data.rr.fixes == ._;
        },
        .rrr => {
            first = data.rrr.r1;
            reads = Set.of(data.rrr.r2).merge(.of(data.rrr.r3));
        },
        .rrrr => {
            first = data.rrrr.r1;
            reads = Set.of(data.rrrr.r2).merge(.of(data.rrrr.r3)).merge(.of(data.rrrr.r4));
        },
        .rrri => {
            first = data.rrri.r1;
            reads = Set.of(data.rrri.r2).merge(.of(data.rrri.r3));
        },
        .rri_s, .rri_u => {
            first = data.rri.r1;
            reads = .of(data.rri.r2);
        },
        .ri_s, .ri_u, .ri_64 => {
            first = data.ri.r1;
            is_plain = data.ri.fixes == ._;
        },
        .rm, .mr, .rmi_s, .rmi_u => {
            first = data.rx.r1;
            payload = if (op == .rm or op == .mr) data.rx.payload else data.rx.payload + 1;
            is_plain = data.rx.fixes == ._ and (op == .rm or op == .mr);
        },
        .rmr, .rrm, .mrr => {
            first = data.rrx.r1;
            reads = .of(data.rrx.r2);
            payload = data.rrx.payload;
        },
        .rmi, .mri => {
            first = data.rix.r1;
            payload = data.rix.payload;
        },
        .rrmr => {
            first = data.rrrx.r1;
            reads = Set.of(data.rrrx.r2).merge(.of(data.rrrx.r3));
            payload = data.rrrx.payload;
        },
        .rrmi => {
            first = data.rrix.r1;
            reads = .of(data.rrix.r2);
            payload = data.rrix.payload;
        },
        .m, .mi_s, .mi_u => {
            payload = if (op == .m) data.x.payload else data.x.payload + 1;
            is_plain = data.x.fixes == ._;
        },
        .none, .i_s, .i_u, .inst => {},
        else => {
            info.reads = .all;
            return;
        },
    }
    var base: ?bits.Memory.Base.Tag = null;
    if (payload) |at| {
        const mem = Slots.memory(dead.extra, at);
        base = mem.info.base;
        reads = reads.merge(.whole(addressRegs(mem)));
    }
    // Only jumps through a table have known targets.
    if (effect == .end and op != .inst and base != .table) {
        info.reads = .all;
        return;
    }
    if (tag == .j and op == .rm) {
        // The first operand gets the address of the table, which an addition makes that of the target.
        info.reads = reads;
        info.writes = Set.whole(bitOf(first)).merge(.{ .flags = true });
        return;
    }

    switch (tag) {
        .j => info.reads.flags = op == .inst and data.inst.fixes != ._mp,
        .set, .cmov, .adc, .sbb, .rc => info.reads.flags = true,
        .add, .sub, .cmp, .@"and", .@"or", .xor, .neg => info.writes.flags = is_plain,
        .@"test", .comi, .ucomi => info.writes.flags = true,
        else => {},
    }
    if (effect == .first_ax_dx) {
        const ax = Slots.bit(.rax);
        const dx = Slots.bit(.rdx);
        info.reads = info.reads.merge(reads).merge(.whole(bitOf(first) | if (tag == .div) ax | dx else ax));
        const written: u16 = switch (tag) {
            .cdq, .cqo => dx,
            // The other bytes of dx stay after `cwd`.
            .cbw, .cwde, .cdqe, .cwd => 0,
            else => if (operandSize(dead.extra, op, data) >= 4) ax | dx else 0,
        };
        info.writes = info.writes.merge(.whole(written));
        return;
    }
    const first_bit = bitOf(first);
    info.reads = info.reads.merge(reads);
    if (first_bit == 0) return;
    const is_written = effect == .first and !Slots.isMemoryFirst(op);
    const is_whole = Slots.byteSize(first.size()) >= 4;
    if (is_written) info.writes = info.writes.merge(.of(first));
    const is_overwritten = is_written and switch (tag) {
        .mov, .movzx, .movsx, .lea, .set, .pop, .lzcnt, .tzcnt, .popcnt, .andn, .bextr, .bls, .bzhi, .pdep, .pext => true,
        // Zero, whatever it was.
        .xor, .sub => op == .rr and is_plain and first == data.rr.r2 and is_whole,
        // The form with three operands.
        .mul => switch (op) {
            .rri_s, .rri_u => data.rri.fixes == .i_,
            .rmi_s, .rmi_u => data.rx.fixes == .i_,
            .rmi => data.rix.fixes == .i_,
            else => false,
        },
        else => false,
    };
    if (!is_overwritten)
        info.reads = info.reads.merge(.of(first))
    else if (tag == .xor or tag == .sub)
        info.reads = .none;

    if (!is_written or first.class() != .general_purpose) return;
    // Other loads could be meant to fail, or be volatile.
    if (base != null and base != .frame and tag != .lea and !dead.isConstant(op, data, constants)) return;
    const changes_flags = switch (tag) {
        .mov, .not => if (is_plain) false else return,
        .movzx, .movsx, .lea, .set, .cmov => false,
        .add, .sub, .@"and", .@"or", .xor, .neg => if (is_plain) true else return,
        .sh, .sa => if (op == .ri_s or op == .ri_u) true else return,
        else => return,
    };
    info.result = Set.whole(first_bit).merge(.{ .flags = changes_flags });
}

/// For an instruction that changed after `add` ran for all of them. This is not in the order of the code any more, so
/// it does not know which registers have the address of a constant.
pub fn addAgain(dead: *DeadMoves, index: Mir.Inst.Index, effect: Slots.Effect) void {
    dead.constants = 0;
    dead.add(index, effect);
}

/// Whether the memory operand is inside of a constant without a name. A load from there never fails, and nobody can
/// tell whether it happened. `constants`: the registers with the address of one before the instruction.
fn isConstant(dead: *const DeadMoves, op: Mir.Inst.Ops, data: Mir.Inst.Data, constants: u16) bool {
    const mem = Slots.memory(dead.extra, Slots.memoryPayload(op, data) orelse return false);
    if (mem.info.mod != .rm or mem.info.index != .none) return false;
    return switch (mem.info.base) {
        .uav => true,
        .reg => bitOf(@fromBackingInt(@intCast(mem.base))) & constants != 0,
        else => false,
    };
}

/// See `Info.written`.
fn writtenBy(tag: Mir.Inst.Tag, op: Mir.Inst.Ops, data: Mir.Inst.Data, effect: Slots.Effect) u16 {
    var regs: u16 = switch (effect) {
        .none => 0,
        .first, .first_ax_dx => if (Slots.isMemoryFirst(op)) 0 else if (Slots.firstRegister(op, data)) |reg| bitOf(reg) else 0,
        .both => bitOf(data.rr.r1) | bitOf(data.rr.r2),
        .call, .end, .unknown => return 0,
    };
    if (effect == .first_ax_dx) regs |= Slots.bit(.rax) | Slots.bit(.rdx);
    if (tag == .push or tag == .pop) regs |= Slots.bit(.rsp);
    return regs;
}

pub fn bitOf(reg: Register) u16 {
    return Slots.gp_bits[@backingInt(reg)];
}

/// The registers in the address of the instruction's memory operand.
fn addressOf(extra: []const u32, op: Mir.Inst.Ops, data: Mir.Inst.Data) u16 {
    return addressRegs(Slots.memory(extra, Slots.memoryPayload(op, data) orelse return 0));
}

pub fn addressRegs(mem: Mir.Memory) u16 {
    var regs: u16 = 0;
    if (mem.info.base == .reg) regs |= bitOf(@fromBackingInt(@intCast(mem.base)));
    if (mem.info.mod == .rm) regs |= bitOf(mem.info.index);
    return regs;
}

/// 0 if it is not known.
fn operandSize(extra: []const u32, op: Mir.Inst.Ops, data: Mir.Inst.Data) u8 {
    return switch (op) {
        .r => Slots.byteSize(data.r.r1.size()),
        .m => Slots.byteSize(Slots.memory(extra, data.x.payload).info.size),
        else => 0,
    };
}

const abi = @import("abi.zig");
const Addresses = @import("Addresses.zig");
const bits = @import("bits.zig");
const Extensions = @import("Extensions.zig");
const InternPool = @import("../../InternPool.zig");
const isJump = @import("Jumps.zig").isJump;
const Mir = @import("Mir.zig");
const Register = bits.Register;
const Retarget = @import("Retarget.zig");
const SlotRegisters = @import("SlotRegisters.zig");
const Slots = @import("Slots.zig");
const std = @import("std");

test "a write of only some bytes of a register needs the others" {
    const Case = struct { bool, Mir.Inst.Tag, Mir.Inst.Ops, Mir.Inst.Data };
    const none: Mir.Inst.Data = .{ .none = .{} };
    const slot = Mir.Memory.encode(.{ .base = .{ .frame = .stack_frame }, .mod = .{ .rm = .{ .size = .dword } } });
    const extra = [_]u32{ @bitCast(slot.info), slot.base, slot.off, slot.extra };
    // Whether edx is needed before the instruction if rdx is read after it.
    for ([_]Case{
        .{ true, .cwd, .none, none },
        .{ false, .cdq, .none, none },
        .{ false, .cqo, .none, none },
        .{ true, .cbw, .none, none },
        .{ true, .cwde, .none, none },
        .{ true, .cdqe, .none, none },
        .{ true, .mul, .r, .{ .r = .{ .r1 = .cl } } },
        .{ true, .mul, .r, .{ .r = .{ .r1 = .cx } } },
        .{ false, .mul, .r, .{ .r = .{ .r1 = .ecx } } },
        .{ false, .mul, .r, .{ .r = .{ .fixes = .i_, .r1 = .rcx } } },
        .{ false, .mul, .m, .{ .x = .{ .payload = 0 } } },
        .{ true, .mul, .m, .{ .x = .{ .fixes = .f_, .payload = 0 } } },
        .{ true, .mul, .r, .{ .r = .{ .fixes = .f_, .r1 = .st1 } } },
        .{ true, .div, .r, .{ .r = .{ .r1 = .cx } } },
        .{ true, .div, .r, .{ .r = .{ .r1 = .ecx } } },
        .{ true, .mov, .rr, .{ .rr = .{ .r1 = .dl, .r2 = .cl } } },
        .{ true, .mov, .rr, .{ .rr = .{ .r1 = .dh, .r2 = .cl } } },
        .{ true, .mov, .rr, .{ .rr = .{ .r1 = .dx, .r2 = .cx } } },
        .{ false, .mov, .rr, .{ .rr = .{ .r1 = .edx, .r2 = .ecx } } },
        .{ true, .movzx, .rr, .{ .rr = .{ .r1 = .dx, .r2 = .cl } } },
        .{ false, .movzx, .rr, .{ .rr = .{ .r1 = .edx, .r2 = .cl } } },
        .{ true, .xor, .rr, .{ .rr = .{ .r1 = .dx, .r2 = .dx } } },
        .{ false, .xor, .rr, .{ .rr = .{ .r1 = .edx, .r2 = .edx } } },
        .{ true, .add, .rr, .{ .rr = .{ .r1 = .dl, .r2 = .cl } } },
        .{ true, .set, .r, .{ .r = .{ .fixes = ._z, .r1 = .dl } } },
        .{ true, .cmov, .rr, .{ .rr = .{ .fixes = ._z, .r1 = .edx, .r2 = .ecx } } },
        .{ true, .lzcnt, .rr, .{ .rr = .{ .r1 = .dx, .r2 = .cx } } },
        .{ false, .lzcnt, .rr, .{ .rr = .{ .r1 = .edx, .r2 = .ecx } } },
        .{ true, .bs, .rr, .{ .rr = .{ .fixes = ._f, .r1 = .edx, .r2 = .ecx } } },
        .{ true, .cmpxchg, .rr, .{ .rr = .{ .r1 = .edx, .r2 = .ecx } } },
        .{ true, .xadd, .rr, .{ .rr = .{ .r1 = .edx, .r2 = .ecx } } },
    }) |case| {
        const is_needed, const tag, const op, const data = case;
        var tags = [_]Mir.Inst.Tag{ .mov, tag, .ret };
        var ops = [_]Mir.Inst.Ops{ .ri_u, op, .none };
        var datas = [_]Mir.Inst.Data{ .{ .ri = .{ .r1 = .edx, .i = 1 } }, data, none };
        var labels: [4]u32 = @splat(Slots.no_label);
        var infos: [4]Info = undefined;
        var slots: Slots = undefined;
        slots.tags = &tags;
        slots.ops = &ops;
        slots.datas = &datas;
        slots.extra = @constCast(&extra);
        slots.labels = &labels;
        var dead: DeadMoves = .init(&slots, &.{}, .{ .calls = &.{}, .ret = bitOf(.rdx), .cc = .auto }, &infos);
        for (tags, ops, datas, 0..) |t, o, d, i| dead.add(@intCast(i), Slots.effectOf(t, o, d));
        try dead.run(&.{});
        errdefer std.debug.print("{t} {t}\n", .{ tag, op });
        try std.testing.expectEqual(is_needed, tags[0] == .mov);
    }
}

test "an instruction needs only the bytes that it reads" {
    const Case = struct { bool, Register, Register };
    // Whether edx is needed if the first of these is written behind it, and then only the second one is read.
    for ([_]Case{
        .{ false, .dl, .dl },
        .{ false, .dx, .dx },
        .{ false, .dx, .dl },
        .{ true, .dl, .dx },
        .{ true, .dl, .dh },
        .{ true, .dh, .dl },
        .{ false, .dx, .dh },
        .{ true, .dx, .edx },
        .{ false, .edx, .edx },
        .{ false, .edx, .dx },
    }) |case| {
        const is_needed, const written, const read = case;
        var tags = [_]Mir.Inst.Tag{ .mov, .mov, .mov, .ret };
        var ops = [_]Mir.Inst.Ops{ .ri_u, .ri_u, .rr, .none };
        var datas = [_]Mir.Inst.Data{
            .{ .ri = .{ .r1 = .edx, .i = 1 } },
            .{ .ri = .{ .r1 = written, .i = 2 } },
            .{ .rr = .{ .r1 = if (read.size() == .dword) .eax else if (read == .dx) .ax else .al, .r2 = read } },
            .{ .none = .{} },
        };
        var labels: [5]u32 = @splat(Slots.no_label);
        var infos: [5]Info = undefined;
        var slots: Slots = undefined;
        slots.tags = &tags;
        slots.ops = &ops;
        slots.datas = &datas;
        slots.extra = &.{};
        slots.labels = &labels;
        var dead: DeadMoves = .init(&slots, &.{}, .{ .calls = &.{}, .ret = bitOf(.rax), .cc = .auto }, &infos);
        for (tags, ops, datas, 0..) |t, o, d, i| dead.add(@intCast(i), Slots.effectOf(t, o, d));
        try dead.run(&.{});
        errdefer std.debug.print("{t} {t}\n", .{ written, read });
        try std.testing.expectEqual(is_needed, tags[0] == .mov);
        try std.testing.expect(tags[1] == .mov or written.id() != read.id() or written.class() != read.class());
    }
}

test "nothing keeps the source of a copy after its value is computed in the target" {
    const none: Mir.Inst.Data = .{ .none = .{} };
    const Step = struct { Mir.Inst.Tag, Mir.Inst.Ops, Mir.Inst.Data };
    const copy = struct {
        fn of(to: Register, from: Register) Step {
            return .{ .mov, .rr, .{ .rr = .{ .r1 = to, .r2 = from } } };
        }
    }.of;
    const number = struct {
        fn of(tag: Mir.Inst.Tag, reg: Register) Step {
            return .{ tag, .ri_u, .{ .ri = .{ .r1 = reg, .i = 1 } } };
        }
    }.of;
    const Case = struct {
        /// These are between `mov edx, 1; mov eax, edx` and the return.
        steps: [4]Step,
        returned: u16 = bitOf(.r14),
        /// What the copy to r14d becomes.
        is_merged: bool,
        /// Whether something reads what eax holds from before.
        is_older_needed: bool = false,
    };
    for ([_]Case{
        .{ .steps = .{ copy(.eax, .r14d), number(.sub, .eax), copy(.r14d, .eax), number(.cmp, .eax) }, .is_merged = true },
        .{ .steps = .{ copy(.eax, .r14d), number(.sub, .eax), copy(.r14d, .eax), number(.cmp, .al) }, .is_merged = true },
        .{ .steps = .{ copy(.eax, .r14d), number(.sub, .al), copy(.r14d, .eax), number(.cmp, .eax) }, .is_merged = true },
        .{ .steps = .{ copy(.eax, .r14d), number(.sub, .eax), copy(.r14d, .eax), number(.mov, .eax) }, .is_merged = true },
        // Something reads it before the copy.
        .{ .steps = .{ copy(.eax, .r14d), number(.cmp, .eax), copy(.r14d, .eax), number(.cmp, .eax) }, .is_merged = true },
        .{ .steps = .{ copy(.eax, .r14d), number(.cmp, .al), copy(.r14d, .eax), number(.cmp, .eax) }, .is_merged = true },
        // The return reads eax too.
        .{ .steps = .{ copy(.eax, .r14d), number(.sub, .eax), copy(.r14d, .eax), number(.cmp, .eax) }, .returned = bitOf(.r14) | bitOf(.rax), .is_merged = false },
        // Behind the copy, eax changes, or only a part of it.
        .{ .steps = .{ copy(.eax, .r14d), number(.sub, .eax), copy(.r14d, .eax), number(.add, .eax) }, .returned = bitOf(.r14) | bitOf(.rax), .is_merged = false },
        .{ .steps = .{ copy(.eax, .r14d), number(.sub, .eax), copy(.r14d, .eax), number(.mov, .al) }, .returned = bitOf(.r14) | bitOf(.rax), .is_merged = false },
        // The value has some bytes, or its start, from before.
        .{ .steps = .{ copy(.al, .r14b), number(.sub, .eax), copy(.r14d, .eax), number(.cmp, .eax) }, .is_merged = false, .is_older_needed = true },
        .{ .steps = .{ number(.mov, .al), number(.sub, .eax), copy(.r14d, .eax), number(.cmp, .eax) }, .is_merged = true, .is_older_needed = true },
        .{ .steps = .{ number(.@"and", .eax), number(.sub, .eax), copy(.r14d, .eax), number(.cmp, .eax) }, .is_merged = true, .is_older_needed = true },
        .{ .steps = .{ .{ .movzx, .rr, .{ .rr = .{ .r1 = .eax, .r2 = .al } } }, number(.sub, .eax), copy(.r14d, .eax), number(.cmp, .eax) }, .is_merged = true, .is_older_needed = true },
        // The product is always in eax.
        .{ .steps = .{ copy(.eax, .r14d), .{ .mul, .r, .{ .r = .{ .r1 = .ecx } } }, copy(.r14d, .eax), number(.cmp, .eax) }, .is_merged = false },
        // The number of bits is always in cl.
        .{ .steps = .{ copy(.ecx, .r14d), .{ .sh, .r, .{ .r = .{ .fixes = ._l, .r1 = .ecx } } }, copy(.r14d, .ecx), number(.cmp, .ecx) }, .is_merged = false },
    }, 0..) |case, i| {
        const steps = [_]Step{ number(.mov, .edx), copy(.eax, .edx) } ++ case.steps ++ [_]Step{.{ .ret, .none, none }};
        var tags: [steps.len]Mir.Inst.Tag = undefined;
        var ops: [steps.len]Mir.Inst.Ops = undefined;
        var datas: [steps.len]Mir.Inst.Data = undefined;
        for (steps, &tags, &ops, &datas) |step, *tag, *op, *data| tag.*, op.*, data.* = step;
        var labels: [steps.len + 1]u32 = @splat(Slots.no_label);
        var infos: [steps.len + 1]Info = undefined;
        var slots: Slots = undefined;
        slots.tags = &tags;
        slots.ops = &ops;
        slots.datas = &datas;
        slots.extra = &.{};
        slots.labels = &labels;
        var dead: DeadMoves = .init(&slots, &.{}, .{ .calls = &.{}, .ret = case.returned, .cc = .auto }, &infos);
        // A function has to preserve r14.
        dead.returned = case.returned;
        for (tags, ops, datas, 0..) |t, o, d, index| dead.add(@intCast(index), Slots.effectOf(t, o, d));
        try dead.run(&.{});
        errdefer std.debug.print("case {d}: {any} {any}\n", .{ i, tags, ops });
        try std.testing.expectEqual(case.is_merged, tags[4] == .pseudo);
        try std.testing.expectEqual(case.is_older_needed, tags[0] == .mov);
    }
}

test "the target of a copy is needed as far as its source was" {
    const none: Mir.Inst.Data = .{ .none = .{} };
    const Step = struct { Mir.Inst.Tag, Mir.Inst.Ops, Mir.Inst.Data };
    const number = struct {
        fn of(tag: Mir.Inst.Tag, reg: Register) Step {
            return .{ tag, .ri_u, .{ .ri = .{ .r1 = reg, .i = 1 } } };
        }
    }.of;
    // `mov eax, 1; mov al, 1; mov r14d, eax`, then a read of eax and one of r14. Only `mov eax, 1` has the other bytes.
    const Case = struct { source: Register, target: Register, change: Register = .al, is_start_needed: bool };
    for ([_]Case{
        .{ .source = .eax, .target = .r14b, .is_start_needed = true },
        .{ .source = .ax, .target = .r14b, .is_start_needed = true },
        .{ .source = .rax, .target = .r14b, .is_start_needed = true },
        .{ .source = .eax, .target = .r14w, .change = .ax, .is_start_needed = true },
        .{ .source = .al, .target = .r14d, .is_start_needed = true },
        .{ .source = .al, .target = .r14w, .is_start_needed = true },
        .{ .source = .al, .target = .r14b, .is_start_needed = false },
        .{ .source = .ax, .target = .r14b, .change = .ax, .is_start_needed = false },
        .{ .source = .al, .target = .r14w, .change = .ax, .is_start_needed = false },
    }) |case| {
        const steps = [_]Step{
            number(.mov, .eax),
            number(.mov, case.change),
            .{ .mov, .rr, .{ .rr = .{ .r1 = .r14d, .r2 = .eax } } },
            number(.cmp, case.source),
            number(.cmp, case.target),
            .{ .ret, .none, none },
        };
        var tags: [steps.len]Mir.Inst.Tag = undefined;
        var ops: [steps.len]Mir.Inst.Ops = undefined;
        var datas: [steps.len]Mir.Inst.Data = undefined;
        for (steps, &tags, &ops, &datas) |step, *tag, *op, *data| tag.*, op.*, data.* = step;
        var labels: [steps.len + 1]u32 = @splat(Slots.no_label);
        var infos: [steps.len + 1]Info = undefined;
        var slots: Slots = undefined;
        slots.tags = &tags;
        slots.ops = &ops;
        slots.datas = &datas;
        slots.extra = &.{};
        slots.labels = &labels;
        var dead: DeadMoves = .init(&slots, &.{}, .{ .calls = &.{}, .ret = 0, .cc = .auto }, &infos);
        dead.returned = 0;
        for (tags, ops, datas, 0..) |t, o, d, index| dead.add(@intCast(index), Slots.effectOf(t, o, d));
        try dead.run(&.{});
        errdefer std.debug.print("{any}: {any} {any}\n", .{ case, tags, ops });
        try std.testing.expectEqual(.pseudo, tags[2]);
        try std.testing.expectEqual(case.is_start_needed, tags[0] == .mov);
    }
}

test "a loop that needs more than its jumps back knew" {
    for ([_]bool{ true, false }) |is_known| {
        var tags = [_]Mir.Inst.Tag{ .mov, .cmp, .j, .ret };
        var ops = [_]Mir.Inst.Ops{ .ri_u, .ri_u, .inst, .none };
        const number: Mir.Inst.Data = .{ .ri = .{ .r1 = .edx, .i = 1 } };
        var datas = [_]Mir.Inst.Data{ number, number, .{ .inst = .{ .fixes = ._nz, .inst = 1 } }, .{ .none = .{} } };
        var labels: [5]u32 = @splat(Slots.no_label);
        labels[1] = Slots.opaque_label;
        var infos: [5]Info = undefined;
        var slots: Slots = undefined;
        slots.tags = &tags;
        slots.ops = &ops;
        slots.datas = &datas;
        slots.extra = &.{};
        slots.labels = &labels;
        var dead: DeadMoves = .init(&slots, &.{}, .{ .calls = &.{}, .ret = 0, .cc = .auto }, &infos);
        for (tags, ops, datas, 0..) |t, o, d, i| dead.add(@intCast(i), Slots.effectOf(t, o, d));
        dead.findNeeded(&.{}, null);
        if (is_known) try dead.remove() else {
            infos[1].live = .none;
            try std.testing.expectError(error.LoopNeedsMore, dead.remove());
        }
    }
}

test "nothing runs behind a call that does not return" {
    for ([_]bool{ true, false }) |returns| {
        var tags = [_]Mir.Inst.Tag{ .mov, .call, .mov, .ret };
        var ops = [_]Mir.Inst.Ops{ .ri_u, .nav, .rr, .none };
        var datas = [_]Mir.Inst.Data{ .{ .ri = .{ .r1 = .r15d, .i = 1 } }, undefined, .{ .rr = .{ .r1 = .rax, .r2 = .r15 } }, .{ .none = .{} } };
        var labels: [5]u32 = @splat(Slots.no_label);
        var infos: [5]Info = undefined;
        var slots: Slots = undefined;
        slots.tags = &tags;
        slots.ops = &ops;
        slots.datas = &datas;
        slots.extra = &.{};
        slots.labels = &labels;
        const calls = [_]Call{.{ .inst = 1, .reads = 0, .writes = bitOf(.rax), .returns = returns }};
        var dead: DeadMoves = .init(&slots, &.{}, .{ .calls = &calls, .ret = bitOf(.rax), .cc = .auto }, &infos);
        for (tags, ops, datas, 0..) |t, o, d, i| dead.add(@intCast(i), Slots.effectOf(t, o, d));
        try dead.run(&calls);
        try std.testing.expectEqual(returns, tags[0] == .mov);
    }
}

test "a load from a constant whose result is not read goes away" {
    const lea: Mir.Inst.Tag = .lea;
    const address = struct {
        fn of(base: bits.Memory.Base, index: Register, off: i32) Mir.Memory {
            return .encode(.{ .base = base, .mod = .{ .rm = .{ .size = .dword, .index = index, .scale = .@"1", .disp = off } } });
        }
    }.of;
    const uav: bits.Memory.Base = .{ .uav = .{ .val = .none, .orig_ty = .none } };
    const Step = struct { Mir.Inst.Tag, Register, ?Mir.Memory };
    const through_rcx = address(.{ .reg = .rcx }, .none, 4);
    const Case = struct { is_needed: bool, steps: [4]Step, label: ?u32 = null };
    const constant: Step = .{ lea, .rcx, address(uav, .none, 0) };
    const other: Step = .{ .mov, .r8, null };
    const load: Step = .{ .mov, .edx, through_rcx };
    // Whether the load at the end is needed. Only r9 is read later.
    for ([_]Case{
        .{ .is_needed = false, .steps = .{ constant, other, other, load } },
        .{ .is_needed = false, .steps = .{ other, other, constant, .{ .movzx, .edx, through_rcx } } },
        .{ .is_needed = false, .steps = .{ other, other, other, .{ .mov, .edx, address(uav, .none, 4) } } },
        .{ .is_needed = false, .steps = .{ other, other, constant, .{ .mov, .ecx, through_rcx } } },
        .{ .is_needed = true, .steps = .{ other, other, constant, .{ .mov, .r9d, through_rcx } } },
        .{ .is_needed = true, .steps = .{ constant, other, .{ .mov, .rcx, null }, load } },
        .{ .is_needed = true, .steps = .{ constant, other, .{ .mov, .cl, null }, load } },
        .{ .is_needed = true, .steps = .{ constant, other, .{ .mov, .ecx, through_rcx }, load } },
        .{ .is_needed = true, .steps = .{ constant, other, other, load }, .label = 2 },
        .{ .is_needed = true, .steps = .{ other, other, constant, .{ .mov, .edx, address(.{ .reg = .rcx }, .r8, 4) } } },
        .{ .is_needed = true, .steps = .{ other, other, constant, .{ .mov, .edx, address(.{ .reg = .r8 }, .rcx, 4) } } },
        .{ .is_needed = true, .steps = .{ other, other, .{ lea, .rcx, address(.{ .reg = .r8 }, .none, 0) }, load } },
        .{ .is_needed = true, .steps = .{ other, other, .{ .mov, .rcx, address(uav, .none, 0) }, load } },
        .{ .is_needed = true, .steps = .{ other, other, other, .{ .mov, .edx, address(uav, .r8, 4) } } },
    }, 0..) |case, number| {
        var tags: [5]Mir.Inst.Tag = undefined;
        var ops: [5]Mir.Inst.Ops = undefined;
        var datas: [5]Mir.Inst.Data = undefined;
        var extra: [16]u32 = undefined;
        for (case.steps, 0..) |step, i| {
            tags[i], const reg, const memory = step;
            if (memory) |mem| {
                extra[i * 4 ..][0..4].* = .{ @bitCast(mem.info), mem.base, mem.off, mem.extra };
                ops[i] = .rm;
                datas[i] = .{ .rx = .{ .r1 = reg, .payload = @intCast(i * 4) } };
            } else {
                ops[i] = .ri_u;
                datas[i] = .{ .ri = .{ .r1 = reg, .i = 1 } };
            }
        }
        tags[4], ops[4], datas[4] = .{ .ret, .none, .{ .none = .{} } };
        var labels: [6]u32 = @splat(Slots.no_label);
        if (case.label) |label| labels[label] = Slots.opaque_label;
        var infos: [6]Info = undefined;
        var slots: Slots = undefined;
        slots.tags = &tags;
        slots.ops = &ops;
        slots.datas = &datas;
        slots.extra = &extra;
        slots.labels = &labels;
        var dead: DeadMoves = .init(&slots, &.{}, .{ .calls = &.{}, .ret = bitOf(.r9), .cc = .auto }, &infos);
        for (tags, ops, datas, 0..) |t, o, d, i| dead.add(@intCast(i), Slots.effectOf(t, o, d));
        try dead.run(&.{});
        errdefer std.debug.print("case {d}\n", .{number});
        try std.testing.expectEqual(case.is_needed, tags[3] != .pseudo);
    }
}
