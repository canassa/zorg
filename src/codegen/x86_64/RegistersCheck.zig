//! Proves that `SlotRegisters.zig` did not change what a function does.
//!
//! This shares no analysis with the pass. It goes over the machine instructions from before and after it side by side
//! and follows which registers have the same value in both, and which registers of the new code hold the bytes of each
//! slot in the old code. An instruction that is the same in both has to read only registers with the same value. One
//! that uses a register instead of a slot has to find the bytes of this slot there. At a label, only what is true on
//! all edges stays, so a value that is in different registers on two of them is lost. A slot that nothing on the way
//! wrote has no value that anything could depend on, so it is in all registers.
//!
//! The slot itself is not up to date any more in the new code, so nothing else can access any of its bytes.
//!
//! The new code can save more registers at its start. The old code must not use those at all, so in the old code they
//! have the values of the caller all the time. In the new code they have these again behind the pops, and each `ret`
//! needs them. What a call preserves comes from the same list as in the old code.

const RegistersCheck = @This();

arena: Allocator,
/// For what both checks need to know about MIR.
code: *SlotCheck,
edges: std.array_hash_map.Auto(Edge, State) = .empty,
/// The slots that are in registers, with as many bytes as anything accesses.
moved: std.ArrayList(Mem) = .empty,
returned: u16,
returned_vectors: u16,
/// Debug info says that variables are in these registers.
variables: u16 = 0,
/// If the new code saves more registers.
frame: ?Frame = null,

/// The instructions that are different then.
const Frame = struct {
    push: Index,
    alloc: Index,
    pop: ?Index,
    /// The registers that only the new code saves.
    added: u16,
    /// The memory for `lea rsp` in front of the pops.
    restore: u32,

    fn has(frame: Frame, index: Index) bool {
        const pop = frame.pop orelse return index == frame.push or index == frame.alloc;
        return index == frame.push or index == frame.alloc or index == pop or index == pop - 1;
    }
};

const Edge = struct { from: Index, to: Index };
const fallthrough = std.math.maxInt(Index);

/// General purpose registers come first, and then those for vectors.
const regs_len = 32;

fn bitOf(id: u5) u32 {
    return @as(u32, 1) << id;
}

/// Where the bytes of a slot in the old code are.
const Held = struct {
    /// The registers of the new code that have the lowest `size` bytes.
    regs: u32,
    size: u32,

    const unwritten: Held = .{ .regs = std.math.maxInt(u32), .size = std.math.maxInt(u32) };

    fn isUnwritten(held: Held) bool {
        return held.size == unwritten.size;
    }
};

/// As many bytes as any register has.
const whole = 64;

const State = struct {
    /// How many of the low bytes of each register are the same in both codes. For vectors, all or nothing.
    same: [regs_len]u8 = @splat(whole),
    same_flags: bool = true,
    /// For each one of `moved`.
    held: []Held,

    fn clone(state: *const State, arena: Allocator) Allocator.Error!State {
        return .{ .same = state.same, .held = try arena.dupe(Held, state.held) };
    }

    /// Returns whether anything changed.
    fn join(state: *State, other: *const State) bool {
        var is_less = false;
        for (&state.same, other.same) |*same, other_same| {
            if (other_same >= same.*) continue;
            same.* = other_same;
            is_less = true;
        }
        if (state.same_flags and !other.same_flags) {
            state.same_flags = false;
            is_less = true;
        }
        for (state.held, other.held) |*held, other_held| {
            if (other_held.isUnwritten()) continue;
            const joined: Held = if (held.isUnwritten()) other_held else .{
                .regs = held.regs & other_held.regs,
                .size = @min(held.size, other_held.size),
            };
            if (!std.meta.eql(joined, held.*)) is_less = true;
            held.* = joined;
        }
        return is_less;
    }

    /// The result of an instruction that is the same in both codes, in this many low bytes.
    fn write(state: *State, id: u5, size: u8) void {
        // The bytes above stay as they were, but 4 bytes clear them.
        state.change(id, if (size >= 4) whole else @max(size, state.same[id]));
    }

    fn change(state: *State, id: u5, same: u8) void {
        state.same[id] = same;
        for (state.held) |*held| if (!held.isUnwritten()) {
            held.regs &= ~bitOf(id);
        };
    }
};

/// `mir.frame_locs` has to be empty in both, so that slots keep their names.
/// Returns the registers that only the new code saves.
pub fn run(
    gpa: Allocator,
    ip: *const InternPool,
    target: *const std.Target,
    interface: DeadMoves.Interface,
    before: Mir,
    after: Mir,
) SlotCheck.Error!u16 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var lower_before: Lower = .{ .target = target, .allocator = gpa, .mir = before, .cc = interface.cc, .src_loc = .unneeded };
    var lower_after: Lower = .{ .target = target, .allocator = gpa, .mir = after, .cc = interface.cc, .src_loc = .unneeded };
    var code: SlotCheck = try .init(gpa, arena, ip, interface, &lower_before, &lower_after);
    defer code.deinit();
    try code.findPreds();
    code.findVariables();
    var check: RegistersCheck = .{
        .arena = arena,
        .code = &code,
        .returned = code.returned,
        .returned_vectors = interface.ret_vectors,
        .variables = code.variables,
    };
    try check.findFrame(interface);
    try check.findMoved();
    while (try check.walk(false)) {}
    _ = try check.walk(true);
    return if (check.frame) |frame| frame.added else 0;
}

fn fail(check: *const RegistersCheck, index: Index, reason: []const u8) SlotCheck.Error {
    return check.code.fail(index, reason);
}

/// An instruction in the old and in the new code, if it is still there. `null` if this is the same in both.
fn changed(check: *RegistersCheck, index: Index) SlotCheck.Error!?struct { Instruction, ?Instruction } {
    if (!SlotCheck.isChanged(check.code.before, check.code.after, index)) return null;
    const old = (try check.code.lowered(check.code.lower_before, index)).insts;
    const new = (try check.code.lowered(check.code.lower_after, index)).insts;
    const is_gone = check.code.after.instructions.items(.ops)[index] == .pseudo_dead_none;
    if (old.len != 1 or new.len != @intFromBool(!is_gone)) return check.fail(index, "another number of instructions");
    return .{ old[0], if (is_gone) null else new[0] };
}

/// The operand that is a slot in the old instruction, with a register instead in the new one.
fn slotOperand(check: *const RegistersCheck, old: Instruction, index: Index) SlotCheck.Error!usize {
    for (old.ops, 0..) |op, i| if (SlotCheck.slotOf(op) != null) return i;
    return check.fail(index, "a change of an instruction without a slot");
}

fn isFrame(check: *const RegistersCheck, index: Index) bool {
    return if (check.frame) |frame| frame.has(index) else false;
}

/// Checks everything about more pushes and pops but the values of the registers.
fn findFrame(check: *RegistersCheck, interface: DeadMoves.Interface) SlotCheck.Error!void {
    const before = check.code.before;
    const after = check.code.after;
    const ops = before.instructions.items(.ops);
    const new_ops = after.instructions.items(.ops);
    const push: Index = @intCast(std.mem.findScalar(Mir.Inst.Ops, ops, .pseudo_push_reg_list) orelse ops.len);
    if (push == ops.len or !SlotCheck.isChanged(before, after, push)) {
        if (!std.mem.eql(u32, before.extra, after.extra)) return check.fail(0, "other extra data");
        return;
    }
    if (new_ops[push] != .pseudo_push_reg_list) return check.fail(push, "the pushes are gone");
    const known = interface.frame orelse return check.fail(push, "other pushes");

    const list = before.instructions.items(.data)[push].reg_list.bitset;
    const new_list = after.instructions.items(.data)[push].reg_list.bitset;
    if (list.differenceWith(new_list).mask != 0) return check.fail(push, "a register that is not saved any more");
    var added: u16 = 0;
    var it = new_list.differenceWith(list).iterator(.{});
    const preserved = abi.getCalleePreservedRegs(interface.cc);
    while (it.next()) |i| {
        if (i >= preserved.len or !preserved[i].isClass(.general_purpose)) return check.fail(push, "this can not be pushed");
        added |= DeadMoves.bitOf(preserved[i]);
    }
    // Some instructions use one of the others without naming it. `syscall` writes r11, but it does not read it.
    if (added & 0x7ff != 0) return check.fail(push, "a new register that instructions can use without naming it");
    if (added & interface.ret != 0) return check.fail(push, "a register with a result");
    const pop: ?Index = if (std.mem.findScalar(Mir.Inst.Ops, ops, .pseudo_pop_reg_list)) |index| @intCast(index) else null;
    const frame: Frame = .{ .push = push, .alloc = push + 3, .pop = pop, .added = added, .restore = known.restore };
    check.frame = frame;

    // Everything up to here runs once and in this order.
    for (0..frame.alloc + 1) |i| {
        const index: Index = @intCast(i);
        if (check.code.preds.contains(index)) return check.fail(index, "a jump to the start of the function");
        if (!frame.has(index) and SlotCheck.isChanged(before, after, index)) return check.fail(index, "a change at the start of the function");
    }
    const size = try check.allocated(before, frame.alloc);
    const new_size = try check.allocated(after, frame.alloc);
    const is_aligned = ops[push + 1] != .pseudo_dead_none;
    if (is_aligned) {
        if (new_size != size) return check.fail(frame.alloc, "another size of an aligned frame");
    } else {
        // The slots only have the same alignment as before if rsp moved by a multiple of it.
        const more = 8 * @as(u32, @popCount(added));
        if (new_size < size or (more + new_size - size) % known.alignment != 0) return check.fail(frame.alloc, "another alignment of the frame");
    }
    if (new_size > 4096) return check.fail(frame.alloc, "a frame that can jump over the guard page");

    var is_restored = false;
    if (pop) |index| {
        if (std.mem.findScalar(Mir.Inst.Ops, ops[index + 1 ..], .pseudo_pop_reg_list) != null) return check.fail(index, "more than one place with pops");
        if (new_ops[index] != .pseudo_pop_reg_list or after.instructions.items(.data)[index].reg_list.bitset.mask != new_list.mask)
            return check.fail(index, "other pops than pushes");
        if (check.code.preds.contains(index)) return check.fail(index, "a jump to the pops");
        if (new_size > 0 or is_aligned) {
            is_restored = true;
            const insts = (try check.code.lowered(check.code.lower_after, index - 1)).insts;
            const data = after.instructions.items(.data)[index - 1];
            if (insts.len != 1 or insts[0].encoding.mnemonic != .lea or insts[0].ops[0] != .reg or insts[0].ops[0].reg != .rsp or data.rx.payload != known.restore)
                return check.fail(index - 1, "this does not find the pushed registers");
            const mem = Slots.memory(after.extra, known.restore);
            const disp: i32 = @bitCast(after.extra[known.restore + SlotRegisters.restore_offset]);
            if (mem.info.base != .reg or mem.base != @backingInt(Register.rbp) or mem.info.mod != .rm or mem.info.index != .none or
                disp != -8 * @as(i32, @intCast(new_list.count())))
                return check.fail(index - 1, "another address than that of the pushed registers");
        } else if (new_ops[index - 1] != .pseudo_dead_none) return check.fail(index - 1, "a change of rsp in front of the pops");
    }
    for (before.extra, after.extra, 0..) |old, new, i| if (old != new and (!is_restored or i != known.restore + SlotRegisters.restore_offset))
        return check.fail(0, "other extra data");

    for (0..ops.len) |i| {
        const index: Index = @intCast(i);
        if (frame.has(index)) continue;
        if (Slots.memoryPayload(ops[index], before.instructions.items(.data)[index])) |payload|
            if (payload == known.restore) return check.fail(index, "another use of the memory for the end of the function");
        if (check.code.calls.get(index)) |call| if (call.writes & added != 0) return check.fail(index, "a call that changes a new register");
        for ((try check.code.lowered(check.code.lower_before, index)).insts) |inst| for (inst.ops) |op| {
            const used: [2]?Register = switch (op) {
                .reg => |reg| .{ reg, null },
                .mem => |mem| .{ switch (mem.base()) {
                    .reg => |reg| reg,
                    else => null,
                }, if (mem.scaleIndex()) |si| si.index else null },
                else => continue,
            };
            for (used) |maybe_reg| if (maybe_reg) |reg| if (reg.class() == .general_purpose and added & DeadMoves.bitOf(reg) != 0)
                return check.fail(index, "a new register that the old code uses");
        };
    }
}

/// How far the instruction moves rsp down.
fn allocated(check: *const RegistersCheck, mir: Mir, index: Index) SlotCheck.Error!u32 {
    const inst = mir.instructions.get(index);
    if (inst.ops == .pseudo_dead_none) return 0;
    if (inst.tag != .sub or inst.ops != .ri_s or inst.data.ri.fixes != ._ or inst.data.ri.r1 != .rsp) return check.fail(index, "a frame of another kind");
    return inst.data.ri.i;
}

/// The instructions of `frame`. rsp is not the same behind them, but nothing depends on that: slots move with it, and
/// the end of the function takes it from rbp or pops what was pushed. The flags can be others too, but codegen does not
/// know the size of the frame until the end, so nothing can depend on those of the instruction that makes it.
fn stepFrame(check: *RegistersCheck, frame: Frame, index: Index, state: *State, verify: bool) SlotCheck.Error!void {
    if (index == frame.push) {
        for (0..16) |id| if (check.savedRegs(index) & @as(u16, 1) << @intCast(id) != 0) try check.needSame(index, state, @intCast(id), 8, verify);
    } else if (index == frame.pop) {
        for (0..16) |id| if (check.savedRegs(index) & @as(u16, 1) << @intCast(id) != 0) state.change(@intCast(id), whole);
    }
}

/// The registers in the list of the new code.
fn savedRegs(check: *const RegistersCheck, index: Index) u16 {
    var regs: u16 = 0;
    var it = check.code.after.instructions.items(.data)[index].reg_list.iterator(.{});
    while (it.next()) |i| regs |= DeadMoves.bitOf(abi.getCalleePreservedRegs(check.code.lower_after.cc)[i]);
    return regs;
}

fn findMoved(check: *RegistersCheck) SlotCheck.Error!void {
    for (0..check.code.before.instructions.len) |i| {
        const index: Index = @intCast(i);
        if (check.isFrame(index)) continue;
        const insts = try check.changed(index) orelse continue;
        const mem = SlotCheck.slotOf(insts[0].ops[try check.slotOperand(insts[0], index)]).?;
        if (mem.frame < bits.FrameIndex.named_count) return check.fail(index, "a slot that the caller can see");
        if (mem.size == 0 or mem.size > 16) return check.fail(index, "a slot with an unknown size");
        for (check.moved.items) |*other| {
            if (mem.frame == other.frame and mem.off == other.off) {
                other.size = @max(other.size, mem.size);
                break;
            }
        } else try check.moved.append(check.arena, mem);
    }
    for (check.moved.items, 0..) |mem, i| for (check.moved.items[0..i]) |other| {
        if (mem.overlaps(other)) return check.fail(0, "slots that share bytes");
    };
    // Even code that never runs has to leave them alone, as it would not be clear what is reachable.
    for (0..check.code.before.instructions.len) |i| {
        const index: Index = @intCast(i);
        if (check.isFrame(index) or SlotCheck.isChanged(check.code.before, check.code.after, index)) continue;
        const op = check.code.before.instructions.items(.ops)[index];
        const data = check.code.before.instructions.items(.data)[index];
        switch (op) {
            .pseudo_dbg_arg_fa, .pseudo_dbg_var_fa, .pseudo_dbg_arg_pfa, .pseudo_dbg_var_pfa => for (check.moved.items) |mem| {
                if (mem.frame == @backingInt(data.fa.index)) return check.fail(index, "a variable in a slot that is gone");
            },
            else => if (Slots.memoryPayload(op, data)) |payload| {
                const read = Slots.memory(check.code.before.extra, payload);
                if (read.info.base != .frame) continue;
                for (check.moved.items) |mem| {
                    if (mem.frame != read.base) continue;
                    const inst = (try check.code.lowered(check.code.lower_before, index)).insts;
                    // Debug info can have the address of a slot too.
                    if (inst.len == 0) return check.fail(index, "the address of a slot that is gone");
                    for (inst) |one| for (one.ops) |inst_op| if (SlotCheck.slotOf(inst_op)) |other| {
                        if (one.encoding.mnemonic == .lea or other.overlaps(mem)) return check.fail(index, "a slot that is gone");
                    };
                }
            },
        }
    }
}

/// Goes through the code once. Returns whether the state of an edge changed.
fn walk(check: *RegistersCheck, verify: bool) SlotCheck.Error!bool {
    var any = false;
    const held = try check.arena.alloc(Held, check.moved.items.len);
    @memset(held, .unwritten);
    var state: State = .{ .held = held };
    var is_reachable = true;
    const insts = check.code.before.instructions;
    for (0..insts.len) |i| {
        const index: Index = @intCast(i);
        if (check.code.preds.get(index)) |preds| {
            if (is_reachable) any = try check.setEdge(.{ .from = fallthrough, .to = index }, &state) or any;
            is_reachable = false;
            for (0..preds.items.len + 1) |pred| {
                const from = if (pred == 0) fallthrough else preds.items[pred - 1];
                const edge = check.edges.getPtr(.{ .from = from, .to = index }) orelse continue;
                if (is_reachable) {
                    _ = state.join(edge);
                } else {
                    state.same = edge.same;
                    state.same_flags = edge.same_flags;
                    @memcpy(state.held, edge.held);
                }
                is_reachable = true;
            }
        }
        if (!is_reachable) continue;
        try check.step(index, &state, verify);

        const op = insts.items(.ops)[index];
        const tag = insts.items(.tag)[index];
        const data = insts.items(.data)[index];
        for (check.code.tableLabels(index)) |label| any = try check.setEdge(.{ .from = index, .to = label }, &state) or any;
        if (SlotCheck.jumpTarget(tag, op, data)) |label| any = try check.setEdge(.{ .from = index, .to = label }, &state) or any;
        switch (tag) {
            .ret, .ud => is_reachable = false,
            .call => if (!check.code.calls.get(index).?.returns) {
                is_reachable = false;
            },
            .j => if (op != .inst or data.inst.fixes == ._mp) {
                is_reachable = false;
            },
            else => {},
        }
    }
    return any;
}

/// What an edge says only gets less, so this comes to an end.
fn setEdge(check: *RegistersCheck, edge: Edge, state: *const State) SlotCheck.Error!bool {
    const gop = try check.edges.getOrPut(check.arena, edge);
    if (gop.found_existing) return gop.value_ptr.join(state);
    gop.value_ptr.* = try state.clone(check.arena);
    return true;
}

fn idOf(reg: Register) ?u5 {
    return switch (reg.class()) {
        .general_purpose, .gphi => @intCast(reg.to64().id()),
        .sse => @intCast(@as(u6, 16) + reg.enc()),
        else => null,
    };
}

/// Checks the lowest `size` bytes.
fn needSame(check: *const RegistersCheck, index: Index, state: *const State, id: u5, size: u8, verify: bool) SlotCheck.Error!void {
    if (verify and state.same[id] < size) return check.fail(index, "a register with another value");
}

/// How many low bytes of the register this has in it.
fn sizeOf(reg: Register) u8 {
    return switch (reg.class()) {
        .gphi => 2,
        .general_purpose => SlotCheck.regBytes(reg),
        else => whole,
    };
}

/// Whether the registers in the address of an operand are the same.
fn isSameAddress(state: *const State, op: Operand) bool {
    if (op != .mem) return true;
    switch (op.mem.base()) {
        .reg => |reg| if (idOf(reg)) |id| if (state.same[id] < 8) return false,
        else => {},
    }
    if (op.mem.scaleIndex()) |si| if (idOf(si.index)) |id| if (state.same[id] < 8) return false;
    return true;
}

fn isSame(state: *const State, op: Operand) bool {
    if (op != .reg) return true;
    return state.same[idOf(op.reg) orelse return true] >= sizeOf(op.reg);
}

fn step(check: *RegistersCheck, index: Index, state: *State, verify: bool) SlotCheck.Error!void {
    if (verify) for (0..16) |id| if (check.variables & @as(u16, 1) << @intCast(id) != 0)
        try check.needSame(index, state, @intCast(id), 8, true);
    if (check.frame) |frame| if (frame.has(index)) return check.stepFrame(frame, index, state, verify);
    if (try check.changed(index)) |insts| {
        return if (insts[1]) |new|
            check.stepChanged(index, state, insts[0], new, verify)
        else
            check.stepGone(index, state, insts[0], verify);
    }
    for ((try check.code.lowered(check.code.lower_before, index)).insts) |inst| try check.stepSame(index, state, inst, verify);
}

/// The same instruction, so with the same registers it does the same. The last walk of `DeadMoves` did not run yet, so
/// one whose result nothing reads can have something else in its registers. Then the result is not the same either.
fn stepSame(check: *RegistersCheck, index: Index, state: *State, inst: Instruction, verify: bool) SlotCheck.Error!void {
    if (inst.prefix == .directive) return;
    const mnemonic = inst.encoding.mnemonic;
    const kind = SlotCheck.kindOf(inst);
    const is_thread_local = for (inst.ops) |op| {
        if (check.code.isThreadLocal(op)) break true;
    } else false;
    if (mnemonic == .ret) {
        for (0..16) |i| {
            const bit = @as(u16, 1) << @intCast(i);
            if (check.returned & bit != 0) try check.needSame(index, state, @intCast(i), 8, verify);
            if (check.returned_vectors & bit != 0) try check.needSame(index, state, @intCast(16 + i), whole, verify);
        }
        return;
    }
    if (mnemonic == .ud2) return;
    // Emitting the access of a thread local variable makes more instructions of it, and maybe a call.
    if (kind == .anything or is_thread_local) {
        // `findFrame` proved that the old code does not name the new registers, and nothing reads them without that.
        const added: u32 = if (check.frame) |frame| frame.added else 0;
        for (0..regs_len) |id| if (added & @as(u32, 1) << @intCast(id) == 0) try check.needSame(index, state, @intCast(id), if (id < 16) 8 else whole, verify);
        if (verify and !state.same_flags) return check.fail(index, "other flags");
        for (0..regs_len) |id| state.change(@intCast(id), if (added & @as(u32, 1) << @intCast(id) == 0) whole else 0);
        return;
    }
    const flags = SlotCheck.flagsOf(inst);
    var is_same = !flags.reads or state.same_flags;
    const is_zeroing = isZeroing(inst);
    for (inst.ops, 0..) |op, i| {
        if (!isSameAddress(state, op)) {
            // This one reads no memory, so only its result is another one.
            if (mnemonic == .lea) is_same = false else if (verify) return check.fail(index, "another address");
        }
        if (is_zeroing) continue;
        // Only its other bytes stay as they were.
        if (i == 0 and op == .reg and kind == .writes_first and overwritesFirst(inst)) continue;
        if (!isSame(state, op)) is_same = false;
    }
    if (!is_same and verify) switch (kind) {
        .reads => if (mnemonic == .push) return check.fail(index, "a push of another value"),
        .writes_first => if (inst.ops[0] != .reg or idOf(inst.ops[0].reg) == null) return check.fail(index, "a store of another value"),
        else => return check.fail(index, "an instruction with other values"),
    };
    switch (flags.writes) {
        .none => {},
        .some => state.same_flags = state.same_flags and is_same,
        .all => state.same_flags = is_same,
    }
    switch (kind) {
        .nothing, .reads => {},
        .call => {
            const call = check.code.calls.get(index).?;
            for (0..16) |i| {
                const bit = @as(u16, 1) << @intCast(i);
                if (call.reads & bit != 0) try check.needSame(index, state, @intCast(i), 8, verify);
                // Codegen does not say which of these have arguments, but no others can.
                if (i < 8) try check.needSame(index, state, @intCast(16 + i), whole, verify);
            }
            const written = check.code.writtenByCall(index);
            for (0..regs_len) |id| {
                if (id >= 16 or written & @as(u16, 1) << @intCast(id) != 0) state.change(@intCast(id), whole);
            }
        },
        .writes_ax_dx => {
            const ax = idOf(.rax).?;
            const dx = idOf(.rdx).?;
            const size = if (inst.ops[0] == .none) 8 else SlotCheck.operandBytes(inst.ops[0]);
            if (size == 0) return check.fail(index, "an operand of unknown size");
            const is_division = mnemonic == .div or mnemonic == .idiv;
            // One of 1 byte uses the second byte of rax instead of rdx.
            const reads_ax: u8, const writes_ax: u8, const reads_dx: u8, const writes_dx: u8 = switch (mnemonic) {
                .cbw => .{ 1, 2, 0, 0 },
                .cwde => .{ 2, 4, 0, 0 },
                .cdqe => .{ 4, 8, 0, 0 },
                .cwd => .{ 2, 0, 0, 2 },
                .cdq => .{ 4, 0, 0, 4 },
                .cqo => .{ 8, 0, 0, 8 },
                else => if (size == 1)
                    .{ if (is_division) 2 else 1, 2, 0, 0 }
                else
                    .{ size, size, if (is_division) size else 0, size },
            };
            try check.needSame(index, state, ax, reads_ax, verify);
            try check.needSame(index, state, dx, reads_dx, verify);
            if (writes_ax > 0) state.write(ax, writes_ax);
            if (writes_dx > 0) state.write(dx, writes_dx);
        },
        .writes_first => switch (inst.ops[0]) {
            .reg => |reg| if (idOf(reg)) |id| switch (mnemonic) {
                // They can leave all of it as it was.
                .bsf, .bsr => {
                    const size = sizeOf(reg);
                    if (state.same[id] < @as(u8, if (size >= 4) 8 else size)) is_same = false;
                    if (is_same) state.write(id, size) else state.change(id, 0);
                },
                // The first byte stays as it was.
                else => if (!is_same) state.change(id, 0) else if (reg.class() != .gphi or state.same[id] > 0) state.write(id, sizeOf(reg)) else state.change(id, 0),
            },
            else => {},
        },
        .anything => unreachable,
    }
}

/// A move between a slot and the register that has its bytes.
fn stepGone(check: *RegistersCheck, index: Index, state: *State, old: Instruction, verify: bool) SlotCheck.Error!void {
    const slot = try check.slotOperand(old, index);
    const mem = SlotCheck.slotOf(old.ops[slot]).?;
    const is_move = old.prefix == .none and (old.encoding.mnemonic == .mov or isVectorMove(old.encoding.mnemonic));
    if (!is_move or old.ops[2] != .none or old.ops[1 - slot] != .reg) return check.fail(index, "an instruction that is gone");
    const other = old.ops[1 - slot].reg;
    const id = idOf(other) orelse return check.fail(index, "a move of a special register that is gone");
    if (other.class() == .gphi) return check.fail(index, "a move of a second byte that is gone");
    if (slot == 0) {
        try check.needSame(index, state, id, sizeOf(other), verify);
        check.heldOf(state, mem).* = .{ .regs = bitOf(id), .size = mem.size };
    } else {
        // Any other load changes the bytes above, and with AVX even one of 16 bytes does.
        if (mem.size != 8 or other.class() == .sse) return check.fail(index, "a narrow load that is gone");
        try check.needHeld(index, state, id, mem, verify);
        state.same[id] = whole;
    }
}

/// A register instead of a slot.
fn stepChanged(check: *RegistersCheck, index: Index, state: *State, old: Instruction, new: Instruction, verify: bool) SlotCheck.Error!void {
    const slot = try check.slotOperand(old, index);
    const mem = SlotCheck.slotOf(old.ops[slot]).?;
    if (old.prefix != .none or new.prefix != .none) return check.fail(index, "a slot in an instruction with a prefix");
    if (old.encoding.mnemonic == .mov and new.encoding.mnemonic == .movzx) {
        // The bytes above those of the slot do not matter.
        const is_right = slot == 0 and old.ops[1] == .reg and std.meta.eql(old.ops[1], new.ops[1]) and
            new.ops[0] == .reg and new.ops[0].reg.class() == .general_purpose and SlotCheck.regBytes(new.ops[0].reg) >= mem.size;
        if (!is_right) return check.fail(index, "this does not store the same");
        try check.needSame(index, state, idOf(old.ops[1].reg).?, sizeOf(old.ops[1].reg), verify);
        return check.hold(state, idOf(new.ops[0].reg).?, mem);
    }
    const is_vector_move = isVectorMove(old.encoding.mnemonic) or
        old.encoding.mnemonic == .mov and new.encoding.mnemonic != .mov;
    if (is_vector_move) {
        if (old.ops[2] != .none or old.ops[1 - slot] != .reg) return check.fail(index, "a move of another kind");
        const other = old.ops[1 - slot].reg;
        if (slot == 0) {
            const id = storedTo(old, new, other, @intCast(mem.size)) orelse return check.fail(index, "this does not store the same");
            try check.needSame(index, state, idOf(other).?, if (other.class() == .sse) whole else SlotCheck.regBytes(other), verify);
            return check.hold(state, id, mem);
        }
        const id = loadedFrom(old, new, other, @intCast(mem.size)) orelse return check.fail(index, "this does not load the same");
        try check.needHeld(index, state, id, mem, verify);
        state.change(idOf(other).?, whole);
        return;
    }
    if (old.encoding.mnemonic != new.encoding.mnemonic) return check.fail(index, "another instruction");
    if (new.ops[slot] != .reg) return check.fail(index, "no register instead of a slot");
    const reg = new.ops[slot].reg;
    const id = idOf(reg) orelse return check.fail(index, "a slot in a special register");
    if (reg.class() == .gphi) return check.fail(index, "a slot in the second byte of a register");
    const is_store = old.encoding.mnemonic == .mov and slot == 0;
    // What a store leaves in the bytes behind those of the slot does not matter, as nothing reads them.
    if (id >= 16) {
        if (reg.size() != .xword) return check.fail(index, "a vector register of another size");
    } else if (SlotCheck.regBytes(reg) != mem.size and (!is_store or SlotCheck.regBytes(reg) < mem.size))
        return check.fail(index, "a register of another size than the slot");
    for (old.ops, new.ops, 0..) |old_op, new_op, i| {
        if (i == slot) continue;
        if (is_store and old_op == .reg and new_op == .reg) {
            if (idOf(old_op.reg) != idOf(new_op.reg) or old_op.reg.class() != .general_purpose or new_op.reg.class() != .general_purpose)
                return check.fail(index, "another register is stored");
        } else if (is_store and old_op == .imm and new_op == .imm) {
            const unused: u6 = @intCast(64 - 8 * mem.size);
            if (old_op.imm.asUnsigned(64) << unused != new_op.imm.asUnsigned(64) << unused) return check.fail(index, "another number is stored");
        } else if (!std.meta.eql(old_op, new_op)) return check.fail(index, "another operand");
    }
    const kind = SlotCheck.kindOf(old);
    if (kind == .call or kind == .anything) return check.fail(index, "a slot in an instruction that can do anything");
    const is_written = slot == 0 and kind == .writes_first;
    if (id >= 16 and is_written) return check.fail(index, "a change of a slot in a vector register");
    if (!is_written or !overwritesFirst(old)) try check.needHeld(index, state, id, mem, verify);
    // A slot is no register, so this is only about the other operands. What is in it always has to be the same.
    if (verify and is_written) for (old.ops) |op| {
        if (!isSame(state, op)) return check.fail(index, "a change with another value");
    };
    try check.stepSame(index, state, old, verify);
    if (is_written) check.hold(state, id, mem);
}

fn isVectorMove(mnemonic: Instruction.Mnemonic) bool {
    return switch (mnemonic) {
        // zig fmt: off
        .movss, .movsd, .movd, .movq, .movaps, .movapd, .movups, .movupd, .movdqa, .movdqu,
        .vmovss, .vmovsd, .vmovd, .vmovq, .vmovaps, .vmovapd, .vmovups, .vmovupd, .vmovdqa, .vmovdqu,
        // zig fmt: on
        => true,
        else => false,
    };
}

fn heldOf(check: *const RegistersCheck, state: *const State, mem: Mem) *Held {
    for (check.moved.items, state.held) |moved, *held| if (moved.frame == mem.frame and moved.off == mem.off) return held;
    unreachable;
}

fn needHeld(check: *const RegistersCheck, index: Index, state: *const State, id: u5, mem: Mem, verify: bool) SlotCheck.Error!void {
    const held = check.heldOf(state, mem);
    if (verify and (held.regs & bitOf(id) == 0 or held.size < mem.size))
        return check.fail(index, "a register that does not hold the bytes of the slot");
}

/// Only this register has these bytes now.
fn hold(check: *const RegistersCheck, state: *State, id: u5, mem: Mem) void {
    state.change(id, 0);
    check.heldOf(state, mem).* = .{ .regs = bitOf(id), .size = mem.size };
}

/// The register that gets the low `size` bytes of `source`.
fn storedTo(old: Instruction, new: Instruction, source: Register, size: u8) ?u5 {
    if (new.ops[0] != .reg or new.ops[1] != .reg or new.ops[2] != .none) return null;
    const is_plain = switch (old.encoding.mnemonic) {
        .mov => source.class() == .general_purpose,
        .movss, .vmovss, .movsd, .vmovsd, .movd, .vmovd, .movq, .vmovq => source.class() == .sse,
        .movaps, .movapd, .movdqa, .movups, .movupd, .movdqu => size == 16,
        .vmovaps, .vmovapd, .vmovdqa, .vmovups, .vmovupd, .vmovdqu => size == 16,
        else => false,
    };
    if (!is_plain) return null;
    const read = new.ops[1].reg;
    if (idOf(read) != idOf(source)) return null;
    const bytes: u8 = switch (new.encoding.mnemonic) {
        .movd, .vmovd => 4,
        .movq, .vmovq => 8,
        .movaps, .vmovaps => 16,
        else => return null,
    };
    if (bytes < size) return null;
    const id = idOf(new.ops[0].reg) orelse return null;
    return if (new.ops[0].reg.class() == .gphi) null else id;
}

/// The register whose low `size` bytes get into `dest`, if all others there are as after the old instruction.
fn loadedFrom(old: Instruction, new: Instruction, dest: Register, size: u8) ?u5 {
    if (new.ops[0] != .reg or new.ops[0].reg != dest or new.ops[1] != .reg) return null;
    const source = new.ops[1].reg;
    const id = idOf(source) orelse return null;
    // They clear what is above the lowest 16 bytes, and others leave it as it was.
    const is_vex = @tagName(old.encoding.mnemonic)[0] == 'v';
    if (dest.class() == .sse and is_vex != (@tagName(new.encoding.mnemonic)[0] == 'v')) return null;
    const expected: enum { zeros_above, all } = switch (old.encoding.mnemonic) {
        // The upper half of a register is zero after a load of 4 bytes.
        .mov => if (dest.class() == .general_purpose and size >= 4) .zeros_above else return null,
        .movss, .vmovss, .movsd, .vmovsd, .movd, .vmovd, .movq, .vmovq => .zeros_above,
        .movaps, .movapd, .movdqa, .movups, .movupd, .movdqu, .vmovaps, .vmovapd, .vmovdqa, .vmovups, .vmovupd, .vmovdqu => .all,
        else => return null,
    };
    return switch (expected) {
        .zeros_above => switch (new.encoding.mnemonic) {
            .movd, .vmovd => if (size == 4 and new.ops[2] == .none) id else null,
            .movq, .vmovq => if (size == 8 and new.ops[2] == .none) id else null,
            // The mask leaves only the first of 4 numbers, which is that of the source.
            .insertps => if (size == 4 and isFirstNumber(new.ops[2])) id else null,
            .vinsertps => if (size == 4 and new.ops[2] == .reg and new.ops[2].reg == source and isFirstNumber(new.ops[3])) id else null,
            else => null,
        },
        .all => switch (new.encoding.mnemonic) {
            .movaps, .vmovaps => if (size == 16 and new.ops[2] == .none and source.size() == .xword) id else null,
            else => null,
        },
    };
}

fn isFirstNumber(op: Operand) bool {
    return op == .imm and op.imm.asUnsigned(8) == 0b1110;
}

/// Whether the result is zero, whatever is in the register.
fn isZeroing(inst: Instruction) bool {
    if (SlotCheck.isZeroing(inst)) return true;
    return switch (inst.encoding.mnemonic) {
        .xorps, .xorpd, .pxor => inst.ops[1] == .reg and inst.ops[0].reg == inst.ops[1].reg,
        .vxorps, .vxorpd, .vpxor => inst.ops[1] == .reg and inst.ops[2] == .reg and inst.ops[1].reg == inst.ops[2].reg,
        else => false,
    };
}

/// Whether the old value of the first operand does not matter.
fn overwritesFirst(inst: Instruction) bool {
    if (inst.ops[0] != .reg or inst.ops[0].reg.class() != .sse) return SlotCheck.overwritesFirst(inst);
    return switch (inst.encoding.mnemonic) {
        // zig fmt: off
        .movd, .movq, .movaps, .movapd, .movups, .movupd, .movdqa, .movdqu,
        .vmovd, .vmovq, .vmovaps, .vmovapd, .vmovups, .vmovupd, .vmovdqa, .vmovdqu,
        // zig fmt: on
        => true,
        // Between two registers, these leave the upper bytes as they were.
        .movss, .movsd, .vmovss, .vmovsd => inst.ops[1] == .mem,
        // With AVX, their operands name everything that they read.
        .vaddss, .vaddsd, .vaddps, .vaddpd, .vsubss, .vsubsd, .vsubps, .vsubpd => true,
        .vmulss, .vmulsd, .vmulps, .vmulpd, .vpmuldq, .vpmuludq, .vdivss, .vdivsd, .vdivps, .vdivpd => true,
        .vsqrtss, .vsqrtsd, .vsqrtps, .vsqrtpd => true,
        .vmaxss, .vmaxsd, .vmaxps, .vmaxpd, .vminss, .vminsd, .vminps, .vminpd => true,
        .vxorps, .vxorpd, .vpxor, .vandps, .vandpd, .vpand, .vorps, .vorpd, .vpor, .vandnps, .vandnpd, .vpandn => true,
        .vpaddb, .vpaddw, .vpaddd, .vpaddq, .vpsubb, .vpsubw, .vpsubd, .vpsubq => true,
        .vpmaxsb, .vpmaxsw, .vpmaxsd, .vpmaxub, .vpmaxuw, .vpmaxud, .vpminsb, .vpminsw, .vpminsd, .vpminub, .vpminuw, .vpminud => true,
        else => false,
    };
}

const abi = @import("abi.zig");
const Allocator = std.mem.Allocator;
const bits = @import("bits.zig");
const DeadMoves = @import("DeadMoves.zig");
const Index = Mir.Inst.Index;
const Instruction = encoder.Instruction;
const encoder = @import("encoder.zig");
const InternPool = @import("../../InternPool.zig");
const Lower = @import("Lower.zig");
const Mem = SlotCheck.Mem;
const Mir = @import("Mir.zig");
const Operand = Instruction.Operand;
const Register = bits.Register;
const SlotCheck = @import("SlotCheck.zig");
const SlotRegisters = @import("SlotRegisters.zig");
const Slots = @import("Slots.zig");
const std = @import("std");

const Test = SlotCheck.Test;
const Line = Test.Line;

const cell = Test.qword(.{ .frame = Test.slot }, 0);
const cell4 = Test.at(.{ .frame = Test.slot }, 0, .dword);
const cell1 = Test.at(.{ .frame = Test.slot }, 0, .byte);
const other_cell = Test.qword(.{ .frame = Test.other_slot }, 0);
const cell16 = Test.at(.{ .frame = Test.slot }, 0, .xword);

/// The code before the pass, and what replaces some of its lines.
const Case = struct {
    name: []const u8,
    before: []const Line,
    changes: []const struct { Index, Line },
    is_right: bool = false,

    fn check(case: *const Case) !void {
        const gpa = std.testing.allocator;
        errdefer std.debug.print("{s}\n", .{case.name});
        var before: Test = try .init(case.before);
        defer before.deinit();
        var after: Test = try .init(case.before);
        defer after.deinit();
        for (case.changes) |change| {
            var new: Test = try .init(&.{change[1]});
            defer new.deinit();
            // The pass writes no extra data.
            if (new.extra.items.len > 0) return error.LineWithMemory;
            after.insts.set(change[0], new.insts.get(0));
        }
        // Encoding the same address twice can give other unused bits, so both have the same data, as in `Slots`.
        var after_mir = after.mir(&.{});
        after_mir.extra = before.extra.items;
        const calls = try Test.callsOf(case.before);
        defer gpa.free(calls);
        const interface: DeadMoves.Interface = .{ .calls = calls, .ret = DeadMoves.bitOf(.rax), .ret_vectors = 1, .cc = .auto };
        const result = run(gpa, undefined, &encoder.test_target, interface, before.mir(&.{}), after_mir);
        if (case.is_right) _ = try result else try std.testing.expectError(error.SlotCheckFailed, result);
    }
};

test "the register of a slot" {
    const spill: []const Line = &.{ .{ .store = .{ cell, .rdi } }, .{ .number = .{ .mov, .edi, 1 } }, .{ .load = .{ .rax, cell } }, .{ .two = .{ .add, .rax, .rdi } }, .ret };
    for ([_]Case{
        .{ .name = "a free register", .before = spill, .changes = &.{ .{ 0, .{ .move = .{ .rcx, .rdi } } }, .{ 2, .{ .move = .{ .rax, .rcx } } } }, .is_right = true },
        .{ .name = "the one that it comes from", .before = &.{ .{ .store = .{ cell, .rdi } }, .{ .load = .{ .rax, cell } }, .{ .two = .{ .add, .rax, .rdi } }, .ret }, .changes = &.{ .{ 0, .dead }, .{ 1, .{ .move = .{ .rax, .rdi } } } }, .is_right = true },
        .{ .name = "the one that it comes from, which changes", .before = spill, .changes = &.{ .{ 0, .dead }, .{ 2, .{ .move = .{ .rax, .rdi } } } } },
        .{ .name = "the one where it goes to", .before = spill, .changes = &.{ .{ 0, .{ .move = .{ .rax, .rdi } } }, .{ 2, .dead } }, .is_right = true },
        .{ .name = "a load that is only gone", .before = spill, .changes = &.{ .{ 0, .{ .move = .{ .rcx, .rdi } } }, .{ 2, .dead } } },
        .{ .name = "a load of 4 bytes that is gone", .before = &.{ .{ .store = .{ cell, .rdi } }, .{ .load = .{ .eax, cell4 } }, .ret }, .changes = &.{ .{ 0, .{ .move = .{ .rax, .rdi } } }, .{ 1, .dead } } },
        .{ .name = "a change that is gone", .before = &.{ .{ .store = .{ cell, .rdi } }, .{ .add_store = .{ ._, cell, .rsi } }, .{ .load = .{ .rax, cell } }, .ret }, .changes = &.{ .{ 0, .{ .move = .{ .rcx, .rdi } } }, .{ 1, .dead }, .{ 2, .{ .move = .{ .rax, .rcx } } } } },
        .{ .name = "one that is not free", .before = spill, .changes = &.{ .{ 0, .{ .move = .{ .rdi, .rdi } } }, .{ 2, .{ .move = .{ .rax, .rdi } } } } },
        .{ .name = "one that is needed later", .before = &.{ .{ .number = .{ .mov, .ecx, 1 } }, .{ .store = .{ cell, .rdi } }, .{ .load = .{ .rax, cell } }, .{ .two = .{ .add, .rax, .rcx } }, .ret }, .changes = &.{ .{ 1, .{ .move = .{ .rcx, .rdi } } }, .{ 2, .{ .move = .{ .rax, .rcx } } } } },
        .{ .name = "another one than was stored to", .before = spill, .changes = &.{ .{ 0, .{ .move = .{ .rcx, .rdi } } }, .{ 2, .{ .move = .{ .rax, .rdx } } } } },
        .{ .name = "another one is stored", .before = spill, .changes = &.{ .{ 0, .{ .move = .{ .rcx, .rsi } } }, .{ 2, .{ .move = .{ .rax, .rcx } } } } },
        .{ .name = "another one is loaded", .before = spill, .changes = &.{ .{ 0, .{ .move = .{ .rcx, .rdi } } }, .{ 2, .{ .move = .{ .rdx, .rcx } } } } },
        .{ .name = "only the load", .before = spill, .changes = &.{.{ 2, .{ .move = .{ .rax, .rcx } } }} },
        .{ .name = "only the store", .before = spill, .changes = &.{.{ 0, .{ .move = .{ .rcx, .rdi } } }} },
        .{ .name = "another number", .before = &.{ .{ .fill = .{ cell4, 7 } }, .{ .load = .{ .eax, cell4 } }, .ret }, .changes = &.{ .{ 0, .{ .number = .{ .mov, .ecx, 8 } } }, .{ 1, .{ .move = .{ .eax, .ecx } } } } },
        .{ .name = "the same number", .before = &.{ .{ .fill = .{ cell4, 7 } }, .{ .load = .{ .eax, cell4 } }, .ret }, .changes = &.{ .{ 0, .{ .number = .{ .mov, .ecx, 7 } } }, .{ 1, .{ .move = .{ .eax, .ecx } } } }, .is_right = true },
        // The upper bytes come from what was there before.
        .{ .name = "a wide load of a narrow store", .before = &.{ .{ .store = .{ cell, .rdi } }, .{ .store = .{ cell1, .sil } }, .{ .load = .{ .rax, cell } }, .ret }, .changes = &.{ .{ 0, .{ .move = .{ .rcx, .rdi } } }, .{ 1, .{ .move = .{ .ecx, .esi } } }, .{ 2, .{ .move = .{ .rax, .rcx } } } } },
        .{ .name = "a narrow load of a wide store", .before = &.{ .{ .store = .{ cell, .rdi } }, .{ .load_extended = .{ .movzx, .eax, cell1 } }, .ret }, .changes = &.{ .{ 0, .{ .move = .{ .rcx, .rdi } } }, .{ 1, .{ .extend = .{ .movzx, .eax, .cl } } } }, .is_right = true },
        .{ .name = "a store of a byte", .before = &.{ .{ .store = .{ cell1, .dil } }, .{ .load_extended = .{ .movzx, .eax, cell1 } }, .ret }, .changes = &.{ .{ 0, .{ .extend = .{ .movzx, .ecx, .dil } } }, .{ 1, .{ .extend = .{ .movzx, .eax, .cl } } } }, .is_right = true },
        .{ .name = "a store of another byte", .before = &.{ .{ .store = .{ cell1, .dil } }, .{ .load_extended = .{ .movzx, .eax, cell1 } }, .ret }, .changes = &.{ .{ 0, .{ .extend = .{ .movzx, .ecx, .sil } } }, .{ 1, .{ .extend = .{ .movzx, .eax, .cl } } } } },
        .{ .name = "a store of a byte instead of 8", .before = &.{ .{ .store = .{ cell, .rdi } }, .{ .load = .{ .rax, cell } }, .ret }, .changes = &.{ .{ 0, .{ .extend = .{ .movzx, .ecx, .dil } } }, .{ 1, .{ .move = .{ .rax, .rcx } } } } },
        .{ .name = "a load of a second byte", .before = &.{ .{ .store = .{ cell, .rdi } }, .{ .load_extended = .{ .movzx, .eax, cell1 } }, .ret }, .changes = &.{ .{ 0, .{ .move = .{ .rcx, .rdi } } }, .{ 1, .{ .extend = .{ .movzx, .eax, .ch } } } } },
        .{ .name = "a load of 4 bytes instead of 8", .before = spill, .changes = &.{ .{ 0, .{ .move = .{ .rcx, .rdi } } }, .{ 2, .{ .move = .{ .eax, .ecx } } } } },
        .{ .name = "a store of 4 bytes instead of 8", .before = spill, .changes = &.{ .{ 0, .{ .move = .{ .ecx, .edi } } }, .{ 2, .{ .move = .{ .rax, .rcx } } } } },
        .{ .name = "another value above a byte that is read", .before = &.{ .{ .store = .{ cell, .rdi } }, .{ .load = .{ .rdx, cell } }, .{ .number = .{ .mov, .cl, 1 } }, .{ .extend = .{ .movzx, .eax, .cl } }, .ret }, .changes = &.{ .{ 0, .{ .move = .{ .rcx, .rdi } } }, .{ 1, .{ .move = .{ .rdx, .rcx } } } }, .is_right = true },
        .{ .name = "another value in two bytes that are read", .before = &.{ .{ .store = .{ cell, .rdi } }, .{ .load = .{ .rdx, cell } }, .{ .number = .{ .mov, .cl, 1 } }, .{ .extend = .{ .movzx, .eax, .cx } }, .ret }, .changes = &.{ .{ 0, .{ .move = .{ .rcx, .rdi } } }, .{ 1, .{ .move = .{ .rdx, .rcx } } } } },
        .{ .name = "a change in the register", .before = &.{ .{ .store = .{ cell, .rdi } }, .{ .add_store = .{ ._, cell, .rsi } }, .{ .load = .{ .rax, cell } }, .ret }, .changes = &.{ .{ 0, .{ .move = .{ .rcx, .rdi } } }, .{ 1, .{ .two = .{ .add, .rcx, .rsi } } }, .{ 2, .{ .move = .{ .rax, .rcx } } } }, .is_right = true },
        .{ .name = "a change in another register", .before = &.{ .{ .store = .{ cell, .rdi } }, .{ .add_store = .{ ._, cell, .rsi } }, .{ .load = .{ .rax, cell } }, .ret }, .changes = &.{ .{ 0, .{ .move = .{ .rcx, .rdi } } }, .{ 1, .{ .two = .{ .add, .rdx, .rsi } } }, .{ 2, .{ .move = .{ .rax, .rcx } } } } },
        .{ .name = "another change", .before = &.{ .{ .store = .{ cell, .rdi } }, .{ .add_store = .{ ._, cell, .rsi } }, .{ .load = .{ .rax, cell } }, .ret }, .changes = &.{ .{ 0, .{ .move = .{ .rcx, .rdi } } }, .{ 1, .{ .two = .{ .sub, .rcx, .rsi } } }, .{ 2, .{ .move = .{ .rax, .rcx } } } } },
        // It writes rdx.
        .{ .name = "rdx over a multiplication", .before = &.{ .{ .store = .{ cell, .rdi } }, .{ .multiply = other_cell }, .{ .load = .{ .rax, cell } }, .ret }, .changes = &.{ .{ 0, .{ .move = .{ .rdx, .rdi } } }, .{ 2, .{ .move = .{ .rax, .rdx } } } } },
        .{ .name = "a slot with its address in a register", .before = &.{ .{ .lea = .{ .rsi, cell } }, .{ .store = .{ cell, .rdi } }, .{ .load = .{ .rax, cell } }, .ret }, .changes = &.{ .{ 1, .{ .move = .{ .rcx, .rdi } } }, .{ 2, .{ .move = .{ .rax, .rcx } } } } },
        .{ .name = "a register of a variable", .before = &.{ .{ .variable = .rcx }, .{ .store = .{ cell, .rdi } }, .{ .load = .{ .rax, cell } }, .ret }, .changes = &.{ .{ 1, .{ .move = .{ .rcx, .rdi } } }, .{ 2, .{ .move = .{ .rax, .rcx } } } } },
        .{ .name = "one that the caller needs", .before = spill, .changes = &.{ .{ 0, .{ .move = .{ .r12, .rdi } } }, .{ 2, .{ .move = .{ .rax, .r12 } } } } },
        .{ .name = "a move that has no slot", .before = spill, .changes = &.{.{ 1, .{ .number = .{ .mov, .edi, 2 } } }} },
    }) |case| try case.check();
}

test "an instruction whose result is not read" {
    // Its operand is the register of the slot.
    const dead: []const Line = &.{ .{ .store = .{ cell, .rdi } }, .{ .two = .{ .add, .rsi, .rcx } }, .{ .load = .{ .rax, cell } }, .ret };
    const flags: []const Line = &.{ .{ .store = .{ cell, .rdi } }, .{ .two = .{ .cmp, .rsi, .rcx } }, .{ .set = .dl }, .{ .load = .{ .rax, cell } }, .{ .two = .{ .add, .al, .dl } }, .ret };
    const stored: []const Line = &.{ .{ .store = .{ cell, .rdi } }, .{ .two = .{ .add, .rsi, .rcx } }, .{ .store = .{ Test.qword(.{ .reg = .r8 }, 0), .rsi } }, .{ .load = .{ .rax, cell } }, .ret };
    const jump: []const Line = &.{ .{ .store = .{ cell, .rdi } }, .{ .two = .{ .cmp, .rsi, .rcx } }, .{ .jump = .{ ._z, 3 } }, .{ .load = .{ .rax, cell } }, .ret };
    const address: []const Line = &.{ .{ .store = .{ cell, .rdi } }, .{ .load = .{ .rsi, Test.qword(.{ .reg = .rcx }, 0) } }, .{ .load = .{ .rax, cell } }, .ret };
    const lea: Line = .{ .lea = .{ .rsi, Test.qword(.{ .reg = .rcx }, 8) } };
    const lea_index: Line = .{ .lea = .{ .rsi, .{ .base = .{ .reg = .rdx }, .mod = .{ .rm = .{ .size = .qword, .index = .rcx, .scale = .@"4" } } } } };
    const dead_lea: []const Line = &.{ .{ .store = .{ cell, .rdi } }, lea, .{ .load = .{ .rax, cell } }, .ret };
    const dead_index: []const Line = &.{ .{ .store = .{ cell, .rdi } }, lea_index, .{ .load = .{ .rax, cell } }, .ret };
    const stored_lea: []const Line = &.{ .{ .store = .{ cell, .rdi } }, lea, .{ .store = .{ Test.qword(.{ .reg = .r8 }, 0), .rsi } }, .{ .load = .{ .rax, cell } }, .ret };
    const stored_index: []const Line = &.{ .{ .store = .{ cell, .rdi } }, lea_index, .{ .store = .{ Test.qword(.{ .reg = .r8 }, 0), .rsi } }, .{ .load = .{ .rax, cell } }, .ret };
    const read_lea: []const Line = &.{ .{ .store = .{ cell, .rdi } }, lea, .{ .load = .{ .r9, Test.qword(.{ .reg = .rsi }, 0) } }, .{ .load = .{ .rax, cell } }, .ret };
    const passed_lea: []const Line = &.{ .{ .store = .{ cell, .rdi } }, .{ .lea = .{ .rdi, Test.qword(.{ .reg = .rcx }, 8) } }, .{ .load = .{ .rax, cell } }, .call, .ret };
    const from: Line = .{ .move = .{ .rcx, .rdi } };
    const to: Line = .{ .move = .{ .rax, .rcx } };
    for ([_]Case{
        .{ .name = "nothing reads it", .before = dead, .changes = &.{ .{ 0, from }, .{ 2, to } }, .is_right = true },
        .{ .name = "its flags are read", .before = flags, .changes = &.{ .{ 0, from }, .{ 3, to } } },
        .{ .name = "it is stored", .before = stored, .changes = &.{ .{ 0, from }, .{ 3, to } } },
        .{ .name = "a branch depends on it", .before = jump, .changes = &.{ .{ 0, from }, .{ 3, to } } },
        .{ .name = "a load from another address", .before = address, .changes = &.{ .{ 0, from }, .{ 2, to } } },
        .{ .name = "an address that nothing reads", .before = dead_lea, .changes = &.{ .{ 0, from }, .{ 2, to } }, .is_right = true },
        .{ .name = "one with an index that nothing reads", .before = dead_index, .changes = &.{ .{ 0, from }, .{ 2, to } }, .is_right = true },
        .{ .name = "another address is stored", .before = stored_lea, .changes = &.{ .{ 0, from }, .{ 3, to } } },
        .{ .name = "one with another index is stored", .before = stored_index, .changes = &.{ .{ 0, from }, .{ 3, to } } },
        .{ .name = "a load from another address of a lea", .before = read_lea, .changes = &.{ .{ 0, from }, .{ 3, to } } },
        .{ .name = "another address is an argument", .before = passed_lea, .changes = &.{ .{ 0, from }, .{ 2, to } } },
    }) |case| try case.check();
}

test "two slots in one register" {
    const both: []const Line = &.{ .{ .store = .{ cell, .rdi } }, .{ .store = .{ other_cell, .rsi } }, .{ .load = .{ .rax, cell } }, .{ .add_load = .{ .rax, other_cell } }, .ret };
    const one_by_one: []const Line = &.{ .{ .store = .{ cell, .rdi } }, .{ .load = .{ .rax, cell } }, .{ .store = .{ other_cell, .rsi } }, .{ .add_load = .{ .rax, other_cell } }, .ret };
    for ([_]Case{
        .{ .name = "at the same time", .before = both, .changes = &.{ .{ 0, .{ .move = .{ .rcx, .rdi } } }, .{ 1, .{ .move = .{ .rcx, .rsi } } }, .{ 2, .{ .move = .{ .rax, .rcx } } }, .{ 3, .{ .two = .{ .add, .rax, .rcx } } } } },
        .{ .name = "two registers", .before = both, .changes = &.{ .{ 0, .{ .move = .{ .rcx, .rdi } } }, .{ 1, .{ .move = .{ .rdx, .rsi } } }, .{ 2, .{ .move = .{ .rax, .rcx } } }, .{ 3, .{ .two = .{ .add, .rax, .rdx } } } }, .is_right = true },
        .{ .name = "in the wrong order", .before = both, .changes = &.{ .{ 0, .{ .move = .{ .rcx, .rdi } } }, .{ 1, .{ .move = .{ .rdx, .rsi } } }, .{ 2, .{ .move = .{ .rax, .rdx } } }, .{ 3, .{ .two = .{ .add, .rax, .rcx } } } } },
        .{ .name = "one after the other", .before = one_by_one, .changes = &.{ .{ 0, .{ .move = .{ .rcx, .rdi } } }, .{ 1, .{ .move = .{ .rax, .rcx } } }, .{ 2, .{ .move = .{ .rcx, .rsi } } }, .{ 3, .{ .two = .{ .add, .rax, .rcx } } } }, .is_right = true },
    }) |case| try case.check();
}

test "a register over a call" {
    const before: []const Line = &.{ .{ .store = .{ cell, .rsi } }, .call, .{ .load = .{ .rax, cell } }, .ret };
    const vector: []const Line = &.{ .{ .vector_store = .{ .mova, ._ps, cell16, .xmm9 } }, .call, .{ .load_fixed = .{ .mova, ._ps, .xmm0, cell16 } }, .ret };
    for ([_]Case{
        .{ .name = "one that the call changes", .before = before, .changes = &.{ .{ 0, .{ .move = .{ .rcx, .rsi } } }, .{ 2, .{ .move = .{ .rax, .rcx } } } } },
        .{ .name = "one that every call changes for vectors", .before = vector, .changes = &.{ .{ 0, .{ .vector_two = .{ .mova, ._ps, .xmm12, .xmm9 } } }, .{ 2, .{ .vector_two = .{ .mova, ._ps, .xmm0, .xmm12 } } } } },
        .{ .name = "an argument", .before = &.{ .{ .store = .{ cell, .rsi } }, .{ .load = .{ .rax, cell } }, .call, .ret }, .changes = &.{ .{ 0, .{ .move = .{ .rdi, .rsi } } }, .{ 1, .{ .move = .{ .rax, .rdi } } } } },
        .{ .name = "the function that is called", .before = &.{ .{ .store = .{ cell, .rsi } }, .{ .load = .{ .rax, cell } }, .call, .ret }, .changes = &.{ .{ 0, .{ .move = .{ .r12, .rsi } } }, .{ 1, .{ .move = .{ .rax, .r12 } } } } },
    }) |case| try case.check();
}

test "registers of slots over branches and loops" {
    // Stores on both sides, and a load where they meet.
    const merge: []const Line = &.{
        .{ .two = .{ .@"test", .rdi, .rdi } },
        .{ .jump = .{ ._z, 4 } },
        .{ .store = .{ cell, .rsi } },
        .{ .jump = .{ ._mp, 5 } },
        .{ .store = .{ cell, .rdi } },
        .{ .load = .{ .rax, cell } },
        .ret,
    };
    // The slot is stored to at the end of each round, and loaded in the next one.
    const loop: []const Line = &.{
        .{ .number = .{ .mov, .eax, 0 } },
        .{ .store = .{ cell, .rsi } },
        .{ .add_load = .{ .rax, cell } },
        .{ .store = .{ cell, .rdi } },
        .{ .number = .{ .sub, .edi, 1 } },
        .{ .jump = .{ ._nz, 2 } },
        .{ .add_load = .{ .rax, cell } },
        .ret,
    };
    // Only one side stores, and what is there otherwise is not known.
    const one_side: []const Line = &.{
        .{ .two = .{ .@"test", .rdi, .rdi } },
        .{ .jump = .{ ._z, 3 } },
        .{ .store = .{ cell, .rsi } },
        .{ .number = .{ .mov, .ecx, 1 } },
        .{ .load = .{ .rax, cell } },
        .{ .two = .{ .add, .rax, .rcx } },
        .ret,
    };
    // Only the second round changes rcx before the load.
    const loop_with_use: []const Line = &.{
        .{ .number = .{ .mov, .eax, 0 } },
        .{ .store = .{ cell, .rsi } },
        .{ .add_load = .{ .rax, cell } },
        .{ .number = .{ .mov, .ecx, 1 } },
        .{ .two = .{ .sub, .rdi, .rcx } },
        .{ .jump = .{ ._nz, 2 } },
        .ret,
    };
    for ([_]Case{
        .{ .name = "one register on both sides", .before = merge, .changes = &.{ .{ 2, .{ .move = .{ .rcx, .rsi } } }, .{ 4, .{ .move = .{ .rcx, .rdi } } }, .{ 5, .{ .move = .{ .rax, .rcx } } } }, .is_right = true },
        .{ .name = "another register on each side", .before = merge, .changes = &.{ .{ 2, .{ .move = .{ .rcx, .rsi } } }, .{ 4, .{ .move = .{ .rdx, .rdi } } }, .{ 5, .{ .move = .{ .rax, .rcx } } } } },
        .{ .name = "the register of the other side", .before = merge, .changes = &.{ .{ 2, .{ .move = .{ .rcx, .rsi } } }, .{ 4, .{ .move = .{ .rdx, .rdi } } }, .{ 5, .{ .move = .{ .rax, .rdx } } } } },
        .{ .name = "a slot that only one side stores to", .before = one_side, .changes = &.{ .{ 2, .{ .move = .{ .rdx, .rsi } } }, .{ 4, .{ .move = .{ .rax, .rdx } } } }, .is_right = true },
        .{ .name = "another register than the one of this side", .before = one_side, .changes = &.{ .{ 2, .{ .move = .{ .rdx, .rsi } } }, .{ 4, .{ .move = .{ .rax, .r8 } } } } },
        .{ .name = "one that changes behind this side", .before = one_side, .changes = &.{ .{ 2, .{ .move = .{ .rcx, .rsi } } }, .{ 4, .{ .move = .{ .rax, .rcx } } } } },
        .{ .name = "around a loop", .before = loop, .changes = &.{ .{ 1, .{ .move = .{ .rcx, .rsi } } }, .{ 2, .{ .two = .{ .add, .rax, .rcx } } }, .{ 3, .{ .move = .{ .rcx, .rdi } } }, .{ 6, .{ .two = .{ .add, .rax, .rcx } } } }, .is_right = true },
        .{ .name = "another register in front of a loop", .before = loop, .changes = &.{ .{ 1, .{ .move = .{ .rdx, .rsi } } }, .{ 2, .{ .two = .{ .add, .rax, .rdx } } }, .{ 3, .{ .move = .{ .rcx, .rdi } } }, .{ 6, .{ .two = .{ .add, .rax, .rcx } } } } },
        .{ .name = "one that the next round changes", .before = loop_with_use, .changes = &.{ .{ 1, .{ .move = .{ .rcx, .rsi } } }, .{ 2, .{ .two = .{ .add, .rax, .rcx } } } } },
        .{ .name = "one that no round changes", .before = loop_with_use, .changes = &.{ .{ 1, .{ .move = .{ .rdx, .rsi } } }, .{ 2, .{ .two = .{ .add, .rax, .rdx } } } }, .is_right = true },
    }) |case| try case.check();
}

test "vector registers of slots" {
    const vector: []const Line = &.{ .{ .vector_store = .{ .mova, ._ps, cell16, .xmm1 } }, .{ .load_fixed = .{ .mova, ._ps, .xmm0, cell16 } }, .ret };
    const single: []const Line = &.{ .{ .vector_store = .{ .mov, ._ss, cell4, .xmm1 } }, .{ .load_fixed = .{ .mov, ._ss, .xmm0, cell4 } }, .ret };
    const double: []const Line = &.{ .{ .vector_store = .{ .mov, ._sd, cell, .xmm1 } }, .{ .load_fixed = .{ .mov, ._sd, .xmm0, cell } }, .ret };
    const to_free: Line = .{ .vector_two = .{ .mova, ._ps, .xmm9, .xmm1 } };
    for ([_]Case{
        .{ .name = "16 bytes", .before = vector, .changes = &.{ .{ 0, to_free }, .{ 1, .{ .vector_two = .{ .mova, ._ps, .xmm0, .xmm9 } } } }, .is_right = true },
        .{ .name = "8 of 16 bytes", .before = vector, .changes = &.{ .{ 0, to_free }, .{ 1, .{ .vector_two = .{ .mov, ._q, .xmm0, .xmm9 } } } } },
        .{ .name = "8 of 16 bytes stored", .before = vector, .changes = &.{ .{ 0, .{ .vector_two = .{ .mov, ._q, .xmm9, .xmm1 } } }, .{ 1, .{ .vector_two = .{ .mova, ._ps, .xmm0, .xmm9 } } } } },
        .{ .name = "8 bytes with zeros above", .before = double, .changes = &.{ .{ 0, to_free }, .{ 1, .{ .vector_two = .{ .mov, ._q, .xmm0, .xmm9 } } } }, .is_right = true },
        .{ .name = "8 bytes with others above", .before = double, .changes = &.{ .{ 0, to_free }, .{ 1, .{ .vector_two = .{ .mova, ._ps, .xmm0, .xmm9 } } } } },
        // Between two registers this leaves the upper bytes as they were.
        .{ .name = "8 bytes with old ones above", .before = double, .changes = &.{ .{ 0, to_free }, .{ 1, .{ .vector_two = .{ .mov, ._sd, .xmm0, .xmm9 } } } } },
        .{ .name = "4 bytes with zeros above", .before = single, .changes = &.{ .{ 0, to_free }, .{ 1, .{ .insert = .{ .xmm0, .xmm9, 0b1110 } } } }, .is_right = true },
        .{ .name = "4 bytes with a part of the old ones", .before = single, .changes = &.{ .{ 0, to_free }, .{ 1, .{ .insert = .{ .xmm0, .xmm9, 0b0110 } } } } },
        .{ .name = "the second 4 bytes", .before = single, .changes = &.{ .{ 0, to_free }, .{ 1, .{ .insert = .{ .xmm0, .xmm9, 0b0100_1110 } } } } },
        .{ .name = "4 bytes with others above", .before = single, .changes = &.{ .{ 0, to_free }, .{ 1, .{ .vector_two = .{ .mova, ._ps, .xmm0, .xmm9 } } } } },
        .{ .name = "8 bytes instead of 4", .before = single, .changes = &.{ .{ 0, to_free }, .{ 1, .{ .vector_two = .{ .mov, ._q, .xmm0, .xmm9 } } } } },
        .{ .name = "a general purpose register", .before = single, .changes = &.{ .{ 0, .{ .vector_two = .{ .mov, ._d, .ecx, .xmm1 } } }, .{ 1, .{ .vector_two = .{ .mov, ._d, .xmm0, .ecx } } } }, .is_right = true },
        .{ .name = "4 bytes over a general purpose register for 8", .before = double, .changes = &.{ .{ 0, .{ .vector_two = .{ .mov, ._d, .ecx, .xmm1 } } }, .{ 1, .{ .vector_two = .{ .mov, ._q, .xmm0, .rcx } } } } },
        .{ .name = "one that has an argument of a call", .before = &.{ .{ .vector_store = .{ .mova, ._ps, cell16, .xmm9 } }, .{ .load_fixed = .{ .mova, ._ps, .xmm8, cell16 } }, .call, .ret }, .changes = &.{ .{ 0, .{ .vector_two = .{ .mova, ._ps, .xmm3, .xmm9 } } }, .{ 1, .{ .vector_two = .{ .mova, ._ps, .xmm8, .xmm3 } } } } },
    }) |case| try case.check();
}

/// A function that has a value in a slot over a call, before and after this value moves to a register that the function
/// did not save.
const saved_before: []const Line = &.{
    .{ .push = .rbp },            .{ .move = .{ .rbp, .rsp } }, .{ .push_all = 0 },            .dead,
    .dead,                        .{ .alloc = 32 },             .{ .store = .{ cell, .rdi } }, .call_r10,
    .{ .load = .{ .rax, cell } }, .{ .move = .{ .rsp, .rbp } }, .{ .pop_all = 0 },             .{ .pop = .rbp },
    .ret,
};
/// The value is not needed behind the call.
const call_at_end = saved_before[0..7] ++ .{ saved_before[8], saved_before[7] } ++ saved_before[9..];
const r12_list = 1 << std.mem.findScalar(Register, abi.getCalleePreservedRegs(.auto), .r12).?;
const r13_list = 1 << std.mem.findScalar(Register, abi.getCalleePreservedRegs(.auto), .r13).?;

test "more registers that the function saves" {
    const gpa = std.testing.allocator;
    const Change = struct { Index, Line };
    // What the pass does.
    const right = [_]Change{
        .{ 2, .{ .push_all = r12_list } },    .{ 5, .{ .alloc = 40 } },
        .{ 6, .{ .move = .{ .r12, .rdi } } }, .{ 8, .{ .move = .{ .rax, .r12 } } },
        .{ 10, .{ .pop_all = r12_list } },
    };
    for ([_]struct {
        name: []const u8,
        before: []const Line = saved_before,
        /// Changes both codes.
        both: []const Change = &.{},
        /// Goes over what is right.
        changes: []const Change = &.{},
        disp: i32 = -8,
        alignment: u32 = 16,
        written: u16 = 0,
        is_right: bool = false,
    }{
        .{ .name = "one", .is_right = true },
        .{ .name = "no pop", .changes = &.{.{ 10, .{ .pop_all = 0 } }} },
        .{ .name = "no push", .changes = &.{.{ 2, .{ .push_all = 0 } }} },
        .{ .name = "another pop", .changes = &.{.{ 10, .{ .pop_all = r13_list } }} },
        .{ .name = "more pushes than pops", .changes = &.{ .{ 2, .{ .push_all = r12_list | r13_list } }, .{ 5, .{ .alloc = 32 } } } },
        .{ .name = "another one is used", .changes = &.{ .{ 6, .{ .move = .{ .r13, .rdi } } }, .{ 8, .{ .move = .{ .rax, .r13 } } } } },
        .{ .name = "one that the function saves already", .both = &.{ .{ 2, .{ .push_all = r12_list } }, .{ 10, .{ .pop_all = r12_list } } }, .changes = &.{ .{ 2, .{ .push_all = r13_list } }, .{ 10, .{ .pop_all = r13_list } } } },
        .{ .name = "a frame that is not aligned", .changes = &.{.{ 5, .{ .alloc = 32 } }} },
        .{ .name = "a frame that is too small", .changes = &.{.{ 5, .{ .alloc = 24 } }} },
        .{ .name = "less alignment than the caller gives", .alignment = 32 },
        .{ .name = "as much alignment as the caller gives", .alignment = 32, .changes = &.{.{ 5, .{ .alloc = 56 } }}, .is_right = true },
        .{ .name = "an aligned frame", .both = &.{.{ 3, .{ .align_stack = 32 } }}, .changes = &.{.{ 5, .{ .alloc = 32 } }}, .alignment = 32, .is_right = true },
        .{ .name = "another size of an aligned frame", .both = &.{.{ 3, .{ .align_stack = 32 } }}, .alignment = 32 },
        .{ .name = "a frame of more than a page", .both = &.{.{ 5, .{ .alloc = 4096 } }}, .changes = &.{.{ 5, .{ .alloc = 4104 } }} },
        .{ .name = "another address of the pushed registers", .disp = -16 },
        .{ .name = "rsp above the pushed registers", .disp = 0 },
        .{ .name = "a call that changes it", .written = DeadMoves.bitOf(.r12) },
        .{ .name = "in front of an instruction that uses what it does not name", .before = call_at_end, .both = &.{.{ 8, .cpuid }}, .changes = &.{ .{ 7, .{ .move = .{ .rax, .r12 } } }, .{ 8, .cpuid } }, .is_right = true },
        .{ .name = "over an instruction that uses what it does not name", .both = &.{.{ 7, .cpuid }} },
        .{ .name = "a return without the pop", .both = &.{.{ 7, .ret }} },
        .{ .name = "the old code writes it", .both = &.{.{ 7, .{ .number = .{ .mov, .r12d, 1 } } }} },
        .{ .name = "the old code reads it", .both = &.{.{ 7, .{ .move = .{ .rcx, .r12 } } }} },
        .{ .name = "a jump to the start", .both = &.{.{ 7, .{ .jump = .{ ._mp, 2 } } }} },
        .{ .name = "a jump to the pops", .both = &.{.{ 7, .{ .jump = .{ ._mp, 10 } } }} },
        .{ .name = "a jump to the end", .both = &.{.{ 7, .{ .jump = .{ ._mp, 9 } } }}, .is_right = true },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.name});
        var before: Test = try .init(case.before);
        defer before.deinit();
        const restore = try before.add(Test.qword(.{ .reg = .rbp }, 0));
        var after: Test = try .init(case.before);
        defer after.deinit();
        // Both have the same data, as in `Slots`, but for the one offset that the pass writes.
        const after_extra = try gpa.dupe(u32, before.extra.items);
        defer gpa.free(after_extra);
        after_extra[restore + SlotRegisters.restore_offset] = @bitCast(case.disp);
        const calls = try Test.callsOf(case.before);
        defer gpa.free(calls);
        calls[0].writes |= case.written;
        var has_call = true;
        for (right) |change| try after.set(change[0], change[1]);
        for (case.both) |change| {
            if (change[0] == calls[0].inst) has_call = false;
            try before.set(change[0], change[1]);
            // Even the bytes that mean nothing are the same.
            after.insts.set(change[0], before.insts.get(change[0]));
        }
        for (case.changes) |change| try after.set(change[0], change[1]);
        after.insts.set(9, .{ .tag = .lea, .ops = .rm, .data = .{ .rx = .{ .r1 = .rsp, .payload = restore } } });
        const interface: DeadMoves.Interface = .{
            .calls = if (has_call) calls else &.{},
            .ret = DeadMoves.bitOf(.rax),
            .ret_vectors = 1,
            .cc = .auto,
            .frame = .{ .restore = restore, .alignment = case.alignment },
        };
        var after_mir = after.mir(&.{});
        after_mir.extra = after_extra;
        const result = run(gpa, undefined, &encoder.test_target, interface, before.mir(&.{}), after_mir);
        if (case.is_right) _ = try result else try std.testing.expectError(error.SlotCheckFailed, result);
    }
}
