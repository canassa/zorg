//! Removes instructions whose result nothing reads, on finished MIR.
//!
//! `Slots.reuse` lets instructions read values from other registers, so many copies and loads are not needed any
//! more. This goes over the code backwards and follows which registers are read later. An instruction that writes
//! only a register or flags that nothing reads goes away, and what it reads is not needed because of it either.
//! Without loops, going through the code once is enough. With loops, it repeats that until the registers which are
//! read at the start of each loop do not change any more.
//!
//! Registers that debug info names keep all their values. `SlotCheck.zig` proves the result with an implementation
//! of its own.

const DeadMoves = @This();

tags: []Mir.Inst.Tag,
ops: []Mir.Inst.Ops,
datas: []Mir.Inst.Data,
extra: []const u32,
/// `Slots.no_label` for each instruction that no jump leads to.
labels: []const u32,
table: []const Mir.Inst.Index,
infos: []Info,
/// These are always read.
kept: Set,
/// A return reads these: the result, and what the caller expects back.
returned: u16,
cc: std.lang.CallingConvention,

/// What codegen knows about the registers of calls and of the function.
pub const Interface = struct {
    calls: []const Call,
    /// Hold the result when the function returns.
    ret: u16,
    cc: std.lang.CallingConvention,
};

pub const Call = struct {
    inst: Mir.Inst.Index,
    /// The general purpose registers with arguments, by `Slots.gpId`.
    reads: u16,
    /// The callee can leave anything in these.
    writes: u16,
    /// Otherwise nothing runs from here into the code behind it, which is often another cold path.
    returns: bool,
};

const Set = packed struct(u32) {
    regs: u16 = 0,
    flags: bool = false,
    _: u15 = 0,

    const none: Set = .{};
    const all: Set = .{ .regs = std.math.maxInt(u16), .flags = true };

    fn merge(a: Set, b: Set) Set {
        return @bitCast(@as(u32, @bitCast(a)) | @as(u32, @bitCast(b)));
    }

    fn without(a: Set, b: Set) Set {
        return @bitCast(@as(u32, @bitCast(a)) & ~@as(u32, @bitCast(b)));
    }

    fn overlaps(a: Set, b: Set) bool {
        return @as(u32, @bitCast(a)) & @as(u32, @bitCast(b)) != 0;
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
    /// This is a call that does not return.
    ends: bool = false,
};

/// `infos` has one more entry than there are instructions. `add` has to run for each instruction after this.
pub fn init(slots: *const Slots, table: []const Mir.Inst.Index, interface: Interface, infos: []Info) DeadMoves {
    var dead: DeadMoves = .{
        .tags = slots.tags,
        .ops = slots.ops,
        .datas = slots.datas,
        .extra = slots.extra,
        .labels = slots.labels,
        .table = table,
        .infos = infos,
        .kept = .{ .regs = Slots.bit(.rsp) | Slots.bit(.rbp) },
        .returned = interface.ret,
        .cc = interface.cc,
    };
    for (abi.getCalleePreservedRegs(interface.cc)) |reg| dead.returned |= bitOf(reg);
    @memset(infos, .{});
    for (interface.calls) |call| infos[call.inst].ends = !call.returns;
    infos[dead.tags.len].live = .all;
    return dead;
}

pub fn run(dead: *DeadMoves, calls: []const Call) void {
    for (calls) |call| {
        const data = dead.datas[call.inst];
        const callee: u16 = if (dead.ops[call.inst] == .r) bitOf(data.r.r1) else addressOf(dead.extra, dead.ops[call.inst], data);
        dead.infos[call.inst] = .{
            .reads = .{ .regs = call.reads | callee },
            .writes = .{ .regs = call.writes, .flags = true },
            .ends = !call.returns,
        };
    }
    if (std.mem.findScalar(u32, dead.labels, Slots.opaque_label) != null) while (dead.walk(false)) {};
    dead.remove();
}

/// Removes what is not read any more after other instructions went away.
pub fn remove(dead: *DeadMoves) void {
    _ = dead.walk(true);
}

/// Returns whether a label that comes before a jump to it needs more registers than was known at the jump.
fn walk(dead: *DeadMoves, comptime is_last: bool) bool {
    var changed = false;
    var live: Set = .all;
    var index = dead.tags.len;
    while (index > 0) {
        index -= 1;
        const info = &dead.infos[index];
        const op = dead.ops[index];
        const tag = dead.tags[index];
        if (op != .pseudo_dead_none) {
            switch (tag) {
                .ret, .ud => live = .none,
                .call => if (info.ends) {
                    live = .none;
                },
                .j => if (op != .inst) {
                    live = .none;
                    for (dead.table) |target| live = live.merge(dead.infos[target].live);
                } else if (dead.datas[index].inst.fixes == ._mp) {
                    live = .none;
                },
                else => {},
            }
            if (isJump(tag, op)) live = live.merge(dead.infos[dead.datas[index].inst.inst].live);
            if (info.result.overlaps(live.merge(dead.kept))) {
                live = live.without(info.writes).merge(info.reads);
            } else if (is_last) {
                dead.tags[index] = .pseudo;
                dead.ops[index] = .pseudo_dead_none;
                dead.datas[index] = .{ .none = .{} };
            }
        }
        if (dead.labels[index] == Slots.no_label) continue;
        if (dead.labels[index] == Slots.opaque_label and @as(u32, @bitCast(live.without(info.live))) != 0) changed = true;
        info.live = info.live.merge(live);
    }
    return changed;
}

/// `effect` is that of the instruction.
pub fn add(dead: *DeadMoves, index: Mir.Inst.Index, effect: Slots.Effect) void {
    const tag = dead.tags[index];
    const op = dead.ops[index];
    const data = dead.datas[index];
    const info = &dead.infos[index];
    if (tag == .pseudo) switch (op) {
        .pseudo_dbg_arg_ro, .pseudo_dbg_var_ro => {
            dead.kept.regs |= bitOf(data.ro.reg);
            return;
        },
        .pseudo_dbg_arg_m, .pseudo_dbg_var_m => {
            dead.kept.regs |= addressOf(dead.extra, op, data);
            return;
        },
        .pseudo_j_z_and_np_inst, .pseudo_j_nz_or_p_inst => {
            info.reads.flags = true;
            return;
        },
        .pseudo_pop_reg_list => {
            const regs = abi.getCalleePreservedRegs(dead.cc);
            var it = data.reg_list.iterator(.{});
            while (it.next()) |i| info.writes.regs |= bitOf(regs[i]);
            return;
        },
        else => if (@backingInt(op) >= @backingInt(Mir.Inst.Ops.pseudo_cfi_def_cfa_ri_s) and
            @backingInt(op) <= @backingInt(Mir.Inst.Ops.pseudo_cfi_escape_bytes)) return,
    };
    switch (effect) {
        .unknown, .call => {
            info.reads = .all;
            return;
        },
        .end => switch (tag) {
            .ret => {
                info.reads.regs = dead.returned;
                return;
            },
            .ud => return,
            else => {},
        },
        .none => if (tag == .pseudo) return,
        .both => {
            info.reads = .{ .regs = bitOf(data.rr.r1) | bitOf(data.rr.r2), .flags = true };
            return;
        },
        .first, .first_ax_dx => {},
    }

    var first: Register = .none;
    var reads: u16 = 0;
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
            reads = bitOf(data.rr.r2);
            is_plain = data.rr.fixes == ._;
        },
        .rrr => {
            first = data.rrr.r1;
            reads = bitOf(data.rrr.r2) | bitOf(data.rrr.r3);
        },
        .rrrr => {
            first = data.rrrr.r1;
            reads = bitOf(data.rrrr.r2) | bitOf(data.rrrr.r3) | bitOf(data.rrrr.r4);
        },
        .rrri => {
            first = data.rrri.r1;
            reads = bitOf(data.rrri.r2) | bitOf(data.rrri.r3);
        },
        .rri_s, .rri_u => {
            first = data.rri.r1;
            reads = bitOf(data.rri.r2);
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
            reads = bitOf(data.rrx.r2);
            payload = data.rrx.payload;
        },
        .rmi, .mri => {
            first = data.rix.r1;
            payload = data.rix.payload;
        },
        .rrmr => {
            first = data.rrrx.r1;
            reads = bitOf(data.rrrx.r2) | bitOf(data.rrrx.r3);
            payload = data.rrrx.payload;
        },
        .rrmi => {
            first = data.rrix.r1;
            reads = bitOf(data.rrix.r2);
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
        reads |= addressRegs(mem);
    }
    // Only jumps through a table have known targets.
    if (effect == .end and op != .inst and base != .table) {
        info.reads = .all;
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
        info.reads.regs = reads | bitOf(first) | if (tag == .div) ax | dx else ax;
        info.writes.regs = switch (tag) {
            .cdq, .cqo => dx,
            // The other bytes of dx stay after `cwd`.
            .cbw, .cwde, .cdqe, .cwd => 0,
            else => if (operandSize(dead.extra, op, data) >= 4) ax | dx else 0,
        };
        return;
    }
    const first_bit = bitOf(first);
    info.reads.regs = reads;
    if (first_bit == 0) return;
    const is_written = effect == .first and !Slots.isMemoryFirst(op);
    const is_whole = Slots.byteSize(first.size()) >= 4;
    if (is_written and is_whole) info.writes.regs = first_bit;
    const is_overwritten = is_written and switch (tag) {
        .mov, .movzx, .movsx, .lea, .set, .pop, .lzcnt, .tzcnt, .popcnt, .andn, .bextr, .bls, .bzhi, .pdep, .pext => true,
        // Zero, whatever it was.
        .xor, .sub => op == .rr and is_plain and first == data.rr.r2 and is_whole,
        // The form with three operands.
        .mul => switch (op) {
            .rri_s, .rri_u => data.rri.fixes == .i_,
            .rmi_s, .rmi_u => data.rx.fixes == .i_,
            else => false,
        },
        else => false,
    };
    if (!is_overwritten) info.reads.regs |= first_bit else if (tag == .xor or tag == .sub) info.reads.regs = 0;

    if (!is_written or first.class() != .general_purpose) return;
    // Other loads could be meant to fail.
    if (base != null and base != .frame and tag != .lea) return;
    const changes_flags = switch (tag) {
        .mov, .not => if (is_plain) false else return,
        .movzx, .movsx, .lea, .set, .cmov => false,
        .add, .sub, .@"and", .@"or", .xor, .neg => if (is_plain) true else return,
        .sh, .sa => if (op == .ri_s or op == .ri_u) true else return,
        else => return,
    };
    info.result = .{ .regs = first_bit, .flags = changes_flags };
}

pub fn bitOf(reg: Register) u16 {
    return Slots.gp_bits[@backingInt(reg)];
}

/// The registers in the address of the instruction's memory operand.
fn addressOf(extra: []const u32, op: Mir.Inst.Ops, data: Mir.Inst.Data) u16 {
    return addressRegs(Slots.memory(extra, Slots.memoryPayload(op, data) orelse return 0));
}

fn addressRegs(mem: Mir.Memory) u16 {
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
const bits = @import("bits.zig");
const isJump = @import("Jumps.zig").isJump;
const Mir = @import("Mir.zig");
const Register = bits.Register;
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
        dead.run(&.{});
        errdefer std.debug.print("{t} {t}\n", .{ tag, op });
        try std.testing.expectEqual(is_needed, tags[0] == .mov);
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
        dead.run(&calls);
        try std.testing.expectEqual(returns, tags[0] == .mov);
    }
}
