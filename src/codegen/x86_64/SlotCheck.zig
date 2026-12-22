//! Proves that `Slots.zig` did not change what a function does.
//!
//! This shares no analysis with the pass. It looks at the machine instructions that MIR is lowered to and
//! numbers the values of registers and slots in the code before the pass, across branches and loops.
//! An instruction may read a register instead of a slot if both have the same value there, and a store may
//! go away if no path from it leads to a load of the bytes. Everything else has to be the same as before.

const SlotCheck = @This();

arena: Allocator,
/// For the state in front of the current instruction, and for the one before the last label.
scratch: [2]std.heap.ArenaAllocator,
current: u1 = 0,
ip: *const InternPool,
before: Mir,
after: Mir,
lower_before: *Lower,
lower_after: *Lower,
/// Slots which can be accessed through a pointer.
addressed: std.array_hash_map.Auto(u32, void) = .empty,
/// The states on all edges to each label.
edges: std.array_hash_map.Auto(Edge, State) = .empty,
/// The jumps to each label.
preds: std.array_hash_map.Auto(Index, std.ArrayList(Index)) = .empty,
/// What the new instructions do with slots, in order.
uses: std.ArrayList(Use) = .empty,
/// The first of `uses` for each instruction and for the end.
first_uses: []u32 = &.{},
/// All loads of each slot.
reads: std.array_hash_map.Auto(u32, std.ArrayList(Mem)) = .empty,

pub const Error = Allocator.Error || error{SlotCheckFailed};

const Use = struct { kind: enum { read, write }, mem: Mem };

const Edge = struct { from: Index, to: Index };
const fallthrough = std.math.maxInt(Index);

/// Identifies a value by where it comes from.
const Value = struct {
    kind: enum { entry, def, phi },
    inst: Index = 0,
    loc: Loc,

    fn key(value: Value) [5]u32 {
        return .{ @backingInt(value.kind), value.inst, value.loc.reg, value.loc.frame, @bitCast(value.loc.off) };
    }

    pub fn format(value: Value, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{t} {d} {d} {d} {d}", .{ value.kind, value.inst, value.loc.reg, value.loc.frame, value.loc.off });
    }
};

const Loc = struct {
    /// The number of a general purpose register or `slot`.
    reg: u8,
    frame: u32 = 0,
    off: i32 = 0,

    const slot = 16;
};

const Reg = struct {
    value: Value,
    /// This many low bytes are those of `value`. 0 if nothing is known.
    size: u8 = 8,
    /// Bits 32 to 63 are zero.
    is_dword: bool = false,

    pub fn format(reg: Reg, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d} bytes of ({f})", .{ reg.size, reg.value });
    }
};

/// A slot can have several of these, for loads of different widths.
const Slot = struct {
    frame: u32,
    off: i32,
    size: u8,
    value: Value,

    pub fn format(slot: Slot, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("slot {d} at {d}: {d} bytes of ({f})", .{ slot.frame, slot.off, slot.size, slot.value });
    }
};

const State = struct {
    regs: [16]Reg,
    slots: std.ArrayList(Slot) = .empty,

    fn eql(a: *const State, b: *const State) bool {
        if (!std.meta.eql(a.regs, b.regs) or a.slots.items.len != b.slots.items.len) return false;
        for (a.slots.items, b.slots.items) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }

    /// Makes all places that still have `value` unknown, because its definition runs again.
    fn retire(state: *State, value: Value) void {
        for (&state.regs) |*reg| if (std.meta.eql(reg.value, value)) {
            reg.size = 0;
        };
        var i: usize = 0;
        while (i < state.slots.items.len) {
            if (std.meta.eql(state.slots.items[i].value, value)) _ = state.slots.swapRemove(i) else i += 1;
        }
    }

    fn define(state: *State, reg: u4, inst: Index) void {
        const value: Value = .{ .kind = .def, .inst = inst, .loc = .{ .reg = reg } };
        state.retire(value);
        state.regs[reg] = .{ .value = value };
    }

    fn overwrite(state: *State, mem: Mem) void {
        var i: usize = 0;
        while (i < state.slots.items.len) {
            const slot = state.slots.items[i];
            if (mem.overlaps(.{ .frame = slot.frame, .off = slot.off, .size = slot.size })) _ = state.slots.swapRemove(i) else i += 1;
        }
    }
};

/// All of the slot if `size` is 0.
const Mem = struct {
    frame: u32,
    off: i32,
    size: u32,

    fn overlaps(a: Mem, b: Mem) bool {
        if (a.frame != b.frame) return false;
        if (a.size == 0 or b.size == 0) return true;
        return a.off < b.off + @as(i32, @intCast(b.size)) and b.off < a.off + @as(i32, @intCast(a.size));
    }

    fn contains(a: Mem, b: Mem) bool {
        return a.frame == b.frame and a.size != 0 and b.size != 0 and
            a.off <= b.off and a.off + @as(i32, @intCast(a.size)) >= b.off + @as(i32, @intCast(b.size));
    }
};

/// `mir.frame_locs` has to be empty in both, so that slots keep their names.
pub fn run(
    gpa: Allocator,
    ip: *const InternPool,
    target: *const std.Target,
    cc: std.lang.CallingConvention,
    before: Mir,
    after: Mir,
) Error!void {
    var changed = false;
    for (0..before.instructions.len) |index| {
        if (isChanged(before, after, @intCast(index))) changed = true;
    }
    if (!changed) return;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var lower_before: Lower = .{ .target = target, .allocator = gpa, .mir = before, .cc = cc, .src_loc = .unneeded };
    var lower_after: Lower = .{ .target = target, .allocator = gpa, .mir = after, .cc = cc, .src_loc = .unneeded };
    var check: SlotCheck = .{
        .arena = arena_state.allocator(),
        .scratch = .{ .init(gpa), .init(gpa) },
        .ip = ip,
        .before = before,
        .after = after,
        .lower_before = &lower_before,
        .lower_after = &lower_after,
    };
    defer for (&check.scratch) |*scratch| scratch.deinit();
    try check.findAddressed();
    try check.findPreds();
    try check.findUses();
    var rounds: u32 = 0;
    while (try check.walk(false)) {
        rounds += 1;
        if (rounds == 200) return check.fail(0, "the values do not settle");
    }
    _ = try check.walk(true);
}

fn temp(check: *SlotCheck) Allocator {
    return check.scratch[check.current].allocator();
}

/// Makes room for the next state. The last one stays until this runs again.
fn swap(check: *SlotCheck) void {
    check.current ^= 1;
    _ = check.scratch[check.current].reset(.retain_capacity);
}

fn fail(check: *const SlotCheck, index: Index, reason: []const u8) Error {
    print("stack slot check: {s} at MIR instruction {d}\n", .{ reason, index });
    for (index -| 12..@min(index + 4, check.before.instructions.len)) |i| {
        for ([_]*Lower{ check.lower_before, check.lower_after }, [_][]const u8{ "before", " after" }) |lower, name| {
            const result = lower.lowerMir(@intCast(i)) catch continue;
            for (result.insts) |inst| print("{d:6} {s}: {f}\n", .{ i, name, inst });
        }
    }
    return error.SlotCheckFailed;
}

fn isChanged(before: Mir, after: Mir, index: Index) bool {
    return before.instructions.items(.tag)[index] != after.instructions.items(.tag)[index] or
        before.instructions.items(.ops)[index] != after.instructions.items(.ops)[index];
}

/// The slot that an operand accesses. `null` for other memory.
fn slotOf(check: *const SlotCheck, op: Operand) ?Mem {
    _ = check;
    const mem = switch (op) {
        .mem => |mem| mem,
        else => return null,
    };
    switch (mem) {
        .sib => |sib| switch (sib.base) {
            .frame => |frame| return .{
                .frame = @backingInt(frame),
                .off = sib.disp,
                .size = if (sib.scale_index.scale != 0) 0 else switch (sib.ptr_size) {
                    .none, .ptr, .gpr => 0,
                    .low_byte, .high_byte, .byte => 1,
                    .word => 2,
                    .dword => 4,
                    .qword => 8,
                    .tbyte => 10,
                    .xword => 16,
                    .yword => 32,
                    .zword => 64,
                },
            },
            else => return null,
        },
        else => return null,
    }
}

fn isThreadLocal(check: *const SlotCheck, op: Operand) bool {
    return switch (op) {
        .mem => |mem| switch (mem.base()) {
            .nav => |nav| check.ip.getNav(nav).resolved.?.@"threadlocal",
            else => false,
        },
        else => false,
    };
}

fn lowered(check: *SlotCheck, lower: *Lower, index: Index) Error![]const Instruction {
    return if (lower.lowerMir(index)) |result| result.insts else |_| check.fail(index, "can not lower");
}

fn findAddressed(check: *SlotCheck) Error!void {
    for (0..check.before.instructions.len) |index| {
        for (try check.lowered(check.lower_before, @intCast(index))) |inst| {
            const is_address = inst.encoding.mnemonic == .lea;
            for (inst.ops) |op| if (check.slotOf(op)) |mem| {
                if (is_address or mem.frame != 0 and mem.frame < bits.FrameIndex.named_count) try check.addressed.put(check.arena, mem.frame, {});
            };
        }
    }
}

fn findPreds(check: *SlotCheck) Error!void {
    const insts = check.before.instructions;
    var tables: std.ArrayList(Index) = .empty;
    for (insts.items(.tag), insts.items(.ops), insts.items(.data), 0..) |tag, op, data, index| {
        if (jumpTarget(tag, op, data)) |label| try check.addPred(label, @intCast(index));
        if (Slots.memoryPayload(op, data)) |payload| {
            if (Slots.memory(check.before.extra, payload).info.base == .table) try tables.append(check.arena, @intCast(index));
        }
    }
    // Any use of a jump table can lead to all of its labels.
    for (check.before.table) |label| for (tables.items) |index| try check.addPred(label, index);
}

fn addPred(check: *SlotCheck, label: Index, from: Index) Error!void {
    const gop = try check.preds.getOrPut(check.arena, label);
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    if (std.mem.findScalar(Index, gop.value_ptr.items, from) == null) try gop.value_ptr.append(check.arena, from);
}

fn jumpTarget(tag: Mir.Inst.Tag, op: Mir.Inst.Ops, data: Mir.Inst.Data) ?Index {
    return switch (op) {
        .inst => if (tag == .j) data.inst.inst else null,
        .pseudo_j_z_and_np_inst, .pseudo_j_nz_or_p_inst => data.inst.inst,
        else => null,
    };
}

/// Goes through the code once. Returns whether the state of an edge changed.
fn walk(check: *SlotCheck, verify: bool) Error!bool {
    var changed = false;
    check.swap();
    var state: ?State = .{ .regs = undefined };
    for (&state.?.regs, 0..) |*reg, id| reg.* = .{ .value = .{ .kind = .entry, .loc = .{ .reg = @intCast(id) } } };

    for (0..check.before.instructions.len) |i| {
        const index: Index = @intCast(i);
        if (check.preds.get(index)) |preds| {
            if (state) |s| changed = try check.setEdge(.{ .from = fallthrough, .to = index }, s) or changed;
            check.swap();
            state = try check.join(index, preds.items);
        }
        if (state == null) {
            // Not reachable, so it does not matter what is here.
            continue;
        }
        const is_changed = isChanged(check.before, check.after, index);
        if (verify and is_changed) try check.verifyInst(index, &state.?);

        const op = check.before.instructions.items(.ops)[index];
        const tag = check.before.instructions.items(.tag)[index];
        const data = check.before.instructions.items(.data)[index];
        for (try check.lowered(check.lower_before, index)) |inst| {
            for (inst.ops) |inst_op| if (check.isThreadLocal(inst_op)) {
                // Becomes more instructions and maybe a call when it is emitted.
                for (0..16) |id| state.?.define(@intCast(id), index);
            };
            try check.step(index, &state.?, inst);
        }
        const uses_table = if (Slots.memoryPayload(op, data)) |payload|
            Slots.memory(check.before.extra, payload).info.base == .table
        else
            false;
        if (uses_table) {
            for (check.before.table) |label| changed = try check.setEdge(.{ .from = index, .to = label }, state.?) or changed;
        }
        if (jumpTarget(tag, op, data)) |label| changed = try check.setEdge(.{ .from = index, .to = label }, state.?) or changed;
        switch (tag) {
            .ret, .ud => state = null,
            .j => if (op != .inst or data.inst.fixes == ._mp) {
                state = null;
            },
            else => {},
        }
    }
    return changed;
}

fn setEdge(check: *SlotCheck, edge: Edge, state: State) Error!bool {
    const gop = try check.edges.getOrPut(check.arena, edge);
    if (gop.found_existing and gop.value_ptr.eql(&state)) return false;
    if (!gop.found_existing) gop.value_ptr.* = .{ .regs = undefined };
    gop.value_ptr.regs = state.regs;
    gop.value_ptr.slots.clearRetainingCapacity();
    try gop.value_ptr.slots.appendSlice(check.arena, state.slots.items);
    return true;
}

/// Two places have the same value at a label if they do so on every edge that leads there.
fn join(check: *SlotCheck, label: Index, preds: []const Index) Error!?State {
    var states: std.ArrayList(*const State) = .empty;
    if (check.edges.getPtr(.{ .from = fallthrough, .to = label })) |s| try states.append(check.temp(), s);
    for (preds) |from| if (check.edges.getPtr(.{ .from = from, .to = label })) |s| try states.append(check.temp(), s);
    if (states.items.len == 0) return null;

    const Class = struct { values: []const Value, value: Value };
    var classes: std.ArrayList(Class) = .empty;
    const Namer = struct {
        fn name(c: *SlotCheck, list: *std.ArrayList(Class), at: Index, values: []const Value, loc: Loc) Error!Value {
            for (list.items) |class| {
                for (class.values, values) |a, b| {
                    if (!std.meta.eql(a, b)) break;
                } else return class.value;
            }
            const is_same = for (values[1..]) |value| {
                if (!std.meta.eql(value, values[0])) break false;
            } else values[0].kind != .phi or values[0].inst != at;
            const value: Value = if (is_same) values[0] else .{ .kind = .phi, .inst = at, .loc = loc };
            try list.append(c.temp(), .{ .values = try c.temp().dupe(Value, values), .value = value });
            return value;
        }
    };

    const values = try check.temp().alloc(Value, states.items.len);
    var result: State = .{ .regs = undefined };
    for (&result.regs, 0..) |*reg, id| {
        var size: u8 = 8;
        var is_dword = true;
        for (values, states.items) |*value, s| {
            value.* = s.regs[id].value;
            size = @min(size, s.regs[id].size);
            is_dword = is_dword and s.regs[id].is_dword;
        }
        reg.* = .{
            .value = try Namer.name(check, &classes, label, values, .{ .reg = @intCast(id) }),
            .size = size,
            .is_dword = is_dword,
        };
    }
    next: for (states.items[0].slots.items) |first| {
        var slot = first;
        for (values, states.items) |*value, s| {
            var best: ?Slot = null;
            for (s.slots.items) |other| {
                if (other.frame != first.frame or other.off != first.off) continue;
                const size = @min(other.size, first.size);
                const best_size = if (best) |b| @min(b.size, first.size) else 0;
                if (size > best_size or (size == best_size and std.meta.eql(other.value, first.value))) best = other;
            }
            const other = best orelse continue :next;
            value.* = other.value;
            slot.size = @min(slot.size, other.size);
        }
        slot.value = try Namer.name(check, &classes, label, values, .{ .reg = Loc.slot, .frame = slot.frame, .off = slot.off });
        for (result.slots.items) |other| {
            if (std.meta.eql(other, slot)) break;
        } else try result.slots.append(check.temp(), slot);
    }
    std.mem.sortUnstable(Slot, result.slots.items, {}, struct {
        fn lessThan(_: void, a: Slot, b: Slot) bool {
            if (a.frame != b.frame) return a.frame < b.frame;
            if (a.off != b.off) return a.off < b.off;
            if (a.size != b.size) return a.size < b.size;
            return std.mem.order(u32, &a.value.key(), &b.value.key()) == .lt;
        }
    }.lessThan);
    return result;
}

const Kind = enum { nothing, reads, writes_first, writes_first_ax_dx, writes_ax_dx, call, anything };

/// What an instruction writes, from the description of each one in the Intel manual.
fn kindOf(inst: Instruction) Kind {
    if (inst.prefix == .directive) return .nothing;
    if (inst.prefix != .none and inst.prefix != .lock) return .anything;
    const name = @tagName(inst.encoding.mnemonic);
    const ops_len = for (inst.ops, 0..) |op, i| {
        if (op == .none) break i;
    } else inst.ops.len;
    switch (inst.encoding.mnemonic) {
        .call => return .call,
        .cmp, .@"test", .bt, .ucomiss, .ucomisd, .vucomiss, .vucomisd, .comiss, .comisd, .vcomiss, .vcomisd, .ptest, .vptest => return .reads,
        .push => return .reads,
        .pop => return .writes_first,
        .nop => return .nothing,
        .cbw, .cwde, .cdqe, .cwd, .cdq, .cqo => return .writes_ax_dx,
        .mul, .div, .idiv => return .writes_ax_dx,
        .imul => return if (ops_len == 1) .writes_ax_dx else .writes_first,
        .xchg, .xadd, .cmpxchg, .cmpxchg8b, .cmpxchg16b, .cpuid, .xgetbv, .rdtsc, .rdtscp, .syscall => return .anything,
        else => {},
    }
    if (name[0] == 'j') return .nothing;
    if (ops_len == 0) return .anything;
    const exact = [_]Instruction.Mnemonic{
        .mov,   .movzx, .movsx, .movsxd, .lea,   .add,   .adc,    .sub,  .sbb,   .@"and", .@"or", .xor,    .not,  .neg,  .inc,  .dec,
        .shl,   .shr,   .sal,   .sar,    .rol,   .ror,   .rcl,    .rcr,  .shld,  .shrd,   .shlx,  .shrx,   .sarx, .rorx, .bsf,  .bsr,
        .bswap, .btc,   .btr,   .bts,    .lzcnt, .tzcnt, .popcnt, .andn, .bextr, .blsi,   .blsr,  .blsmsk, .bzhi, .pdep, .pext, .movd,
        .movq,  .vmovd, .vmovq,
    };
    if (std.mem.findScalar(Instruction.Mnemonic, &exact, inst.encoding.mnemonic) != null) return .writes_first;
    if (std.mem.startsWith(u8, name, "cmov") or std.mem.startsWith(u8, name, "set")) return .writes_first;
    // Vector instructions write their first operand, with few exceptions.
    const vector = name[if (name[0] == 'v') 1 else 0..];
    for ([_][]const u8{ "pcmpestr", "pcmpistr", "maskmov", "pmaskmov", "gather", "pgather", "zero", "ldmxcsr", "stmxcsr", "cmpxchg" }) |odd|
        if (std.mem.startsWith(u8, vector, odd)) return .anything;
    for (inst.ops[0..ops_len]) |op| switch (op) {
        .reg => |reg| if (reg.class() == .sse) return .writes_first,
        else => {},
    };
    return .anything;
}

fn regId(op: Operand) ?u4 {
    const reg = switch (op) {
        .reg => |reg| reg,
        else => return null,
    };
    return switch (reg.class()) {
        .general_purpose, .gphi => @intCast(reg.to64().id()),
        else => null,
    };
}

/// The width of a general purpose register.
fn regBytes(reg: Register) u8 {
    return switch (reg.size()) {
        .byte, .low_byte, .high_byte => 1,
        .word => 2,
        .dword => 4,
        else => 8,
    };
}

fn step(check: *SlotCheck, index: Index, state: *State, inst: Instruction) Error!void {
    const kind = kindOf(inst);
    switch (kind) {
        .nothing, .reads => return,
        .call => {
            for (0..12) |id| if (id != Register.rsp.id() and id != Register.rbp.id()) state.define(@intCast(id), index);
            return;
        },
        .anything => {
            for (0..16) |id| state.define(@intCast(id), index);
            for (inst.ops) |op| if (check.slotOf(op)) |mem| state.overwrite(.{ .frame = mem.frame, .off = 0, .size = 0 });
            return;
        },
        .writes_first, .writes_ax_dx, .writes_first_ax_dx => {},
    }
    if (kind == .writes_ax_dx) {
        state.define(@intCast(Register.rax.id()), index);
        state.define(@intCast(Register.rdx.id()), index);
        return;
    }
    const mnemonic = inst.encoding.mnemonic;
    if (check.slotOf(inst.ops[0])) |mem_first| {
        var mem = mem_first;
        switch (mnemonic) {
            // The bit offset can be larger than the operand.
            .btc, .btr, .bts => mem.size = 0,
            else => {},
        }
        state.overwrite(mem);
        if (mnemonic != .mov or mem.size == 0 or mem.size > 8 or check.addressed.contains(mem.frame)) return;
        const id = regId(inst.ops[1]) orelse return;
        const reg = &state.regs[id];
        if (inst.ops[1].reg.class() == .gphi) return;
        if (reg.size < mem.size) {
            // Name all of the register, and keep that its low bytes are the same as in other places.
            const old = reg.value;
            const old_size = reg.size;
            const value: Value = .{ .kind = .phi, .inst = index, .loc = .{ .reg = id, .off = 1 } };
            state.retire(value);
            // Another register can have the old name too, with other bytes above these.
            for (0..state.slots.items.len) |i| {
                var other = state.slots.items[i];
                if (!std.meta.eql(other.value, old) or other.size > old_size) continue;
                other.value = value;
                try state.slots.append(check.temp(), other);
            }
            if (old_size > 0) try state.slots.append(check.temp(), .{ .frame = mem.frame, .off = mem.off, .size = old_size, .value = old });
            reg.value = value;
            reg.size = 8;
        }
        try state.slots.append(check.temp(), .{ .frame = mem.frame, .off = mem.off, .size = @intCast(mem.size), .value = reg.value });
        return;
    }
    const id = regId(inst.ops[0]) orelse return;
    const dest = inst.ops[0].reg;
    const dest_size = regBytes(dest);

    var copy: ?Reg = null;
    if (dest.class() == .general_purpose and (mnemonic == .mov or mnemonic == .movzx)) {
        if (regId(inst.ops[1])) |source| {
            if (inst.ops[1].reg.class() == .general_purpose) {
                copy = state.regs[source];
                copy.?.size = @min(copy.?.size, regBytes(inst.ops[1].reg));
            }
        } else if (check.slotOf(inst.ops[1])) |mem| {
            if (mem.size > 0 and mem.size <= 8 and !check.addressed.contains(mem.frame)) {
                const known = for (state.slots.items) |slot| {
                    if (slot.frame == mem.frame and slot.off == mem.off and slot.size >= mem.size) break slot;
                } else null;
                if (known) |slot| {
                    copy = .{ .value = slot.value, .size = @intCast(mem.size) };
                } else {
                    state.define(id, index);
                    try state.slots.append(check.temp(), .{ .frame = mem.frame, .off = mem.off, .size = @intCast(mem.size), .value = state.regs[id].value });
                    copy = state.regs[id];
                }
            }
        }
    }
    if (copy) |reg| {
        // Writing the low bytes that a register has already leaves the ones above them, too.
        const old = state.regs[id];
        if (mnemonic == .mov and std.meta.eql(old.value, reg.value) and
            @min(reg.size, old.size) >= dest_size and (dest_size != 4 or old.is_dword)) return;
    }
    if (copy) |reg| state.regs[id] = reg else state.define(id, index);
    state.regs[id].is_dword = dest_size == 4 and switch (mnemonic) {
        .mov, .movzx, .lea, .add, .sub, .@"and", .@"or", .xor, .movd, .vmovd => true,
        else => false,
    };
}

/// Checks an instruction that the pass changed, with the state in front of it.
fn verifyInst(check: *SlotCheck, index: Index, state: *const State) Error!void {
    const before = try check.temp().dupe(Instruction, try check.lowered(check.lower_before, index));
    const after = try check.temp().dupe(Instruction, try check.lowered(check.lower_after, index));
    if (before.len != 1) return check.fail(index, "a changed pseudo instruction");
    const old = before[0];
    if (after.len == 0) {
        if (old.encoding.mnemonic != .mov and kindOf(old) != .writes_first) return check.fail(index, "a missing instruction");
        if (check.slotOf(old.ops[0])) |mem| {
            if (check.addressed.contains(mem.frame)) return check.fail(index, "a missing store to memory with an address");
            if (mem.frame < bits.FrameIndex.named_count) return check.fail(index, "a missing store to a named frame");
            const name = @tagName(old.encoding.mnemonic);
            if (std.mem.find(u8, name, "mov") == null and !std.mem.startsWith(u8, name, "set"))
                return check.fail(index, "a missing instruction that does more than to store");
            return check.verifyDeadStore(index, mem);
        }
        // Loads what the register holds already.
        const mem = check.slotOf(old.ops[1]) orelse return check.fail(index, "a missing instruction");
        const id = regId(old.ops[0]) orelse return check.fail(index, "a missing instruction");
        if (old.encoding.mnemonic != .mov or regBytes(old.ops[0].reg) != mem.size) return check.fail(index, "a missing instruction");
        try check.verifySame(index, state, id, mem);
        if (mem.size == 4 and !state.regs[id].is_dword) return check.fail(index, "the upper half of the register is not zero");
        return;
    }
    const new = after[0];
    if (after.len != 1 or old.encoding.mnemonic != new.encoding.mnemonic or old.prefix != new.prefix)
        return check.fail(index, "another instruction");
    for (old.ops, new.ops, 0..) |old_op, new_op, i| {
        if (std.meta.activeTag(old_op) == std.meta.activeTag(new_op)) {
            const same = switch (old_op) {
                .none => true,
                .reg => |reg| reg == new_op.reg,
                .imm => |imm| std.meta.eql(imm, new_op.imm),
                else => false,
            };
            if (!same) return check.fail(index, "another operand");
            continue;
        }
        const mem = check.slotOf(old_op) orelse return check.fail(index, "a different kind of operand");
        if (new_op != .reg or new_op.reg.class() != .general_purpose or regBytes(new_op.reg) != mem.size)
            return check.fail(index, "a register of another size");
        if (i == 0 and kindOf(old) != .reads) return check.fail(index, "a write to a register instead of memory");
        try check.verifySame(index, state, regId(new_op).?, mem);
    }
}

fn verifySame(check: *const SlotCheck, index: Index, state: *const State, id: u4, mem: Mem) Error!void {
    if (check.addressed.contains(mem.frame)) return check.fail(index, "memory with an address is read from a register");
    const reg = state.regs[id];
    for (state.slots.items) |slot| {
        if (slot.frame != mem.frame or slot.off != mem.off or slot.size < mem.size) continue;
        if (std.meta.eql(slot.value, reg.value) and reg.size >= mem.size) return;
    }
    print("register {d}: {f}\n", .{ id, reg });
    for (state.slots.items) |slot| if (slot.frame == mem.frame) print("{f}\n", .{slot});
    // The closest label shows where they became different.
    var label = index;
    while (label > 0 and !check.preds.contains(label)) label -= 1;
    var it = check.edges.iterator();
    while (it.next()) |entry| if (entry.key_ptr.to == label) {
        print("edge to {d} from {d}: register {f}\n", .{ label, entry.key_ptr.from, entry.value_ptr.regs[id] });
        for (entry.value_ptr.slots.items) |slot| if (slot.frame == mem.frame) print("  {f}\n", .{slot});
    };
    return check.fail(index, "the register does not hold the value of the slot");
}

/// Follows all paths in the new code from a store that is gone, up to where the bytes are written again.
fn verifyDeadStore(check: *SlotCheck, start: Index, mem: Mem) Error!void {
    const reads = check.reads.get(mem.frame) orelse return;
    for (reads.items) |read| {
        if (read.overlaps(mem)) break;
    } else return;

    var seen: std.array_hash_map.Auto(Index, void) = .empty;
    var todo: std.ArrayList(Index) = .empty;
    try todo.append(check.temp(), start + 1);
    const insts = check.after.instructions;
    while (todo.pop()) |first| {
        var index = first;
        while (index < insts.len) : (index += 1) {
            if ((try seen.getOrPut(check.temp(), index)).found_existing) break;
            const uses = check.uses.items[check.first_uses[index]..check.first_uses[index + 1]];
            for (uses) |use| if (use.kind == .read and use.mem.overlaps(mem))
                return check.fail(start, "a missing store whose value is read");
            const op = insts.items(.ops)[index];
            const tag = insts.items(.tag)[index];
            const data = insts.items(.data)[index];
            const is_overwritten = for (uses) |use| {
                if (use.kind == .write and use.mem.contains(mem)) break true;
            } else false;
            if (is_overwritten) break;
            if (jumpTarget(tag, op, data)) |label| try todo.append(check.temp(), label);
            if (Slots.memoryPayload(op, data)) |payload| {
                if (Slots.memory(check.after.extra, payload).info.base == .table) try todo.appendSlice(check.temp(), check.after.table);
            }
            if (tag == .ret or tag == .ud or tag == .j and (op != .inst or data.inst.fixes == ._mp)) break;
        }
    }
}

fn findUses(check: *SlotCheck) Error!void {
    const insts = check.after.instructions;
    check.first_uses = try check.arena.alloc(u32, insts.len + 1);
    for (insts.items(.ops), insts.items(.data), 0..) |op, data, index| {
        check.first_uses[index] = @intCast(check.uses.items.len);
        switch (op) {
            .pseudo_dbg_arg_fa, .pseudo_dbg_var_fa => {
                try check.addRead(.{ .frame = @backingInt(data.fa.index), .off = 0, .size = 0 });
                continue;
            },
            .pseudo_dbg_arg_m, .pseudo_dbg_var_m => {
                const read = Slots.memory(check.after.extra, data.x.payload);
                if (read.info.base == .frame) try check.addRead(.{ .frame = read.base, .off = 0, .size = 0 });
                continue;
            },
            else => {},
        }
        for (try check.lowered(check.lower_after, @intCast(index))) |inst| for (inst.ops, 0..) |inst_op, i| {
            const mem = check.slotOf(inst_op) orelse continue;
            const name = @tagName(inst.encoding.mnemonic);
            const writes = i == 0 and inst.prefix == .none and kindOf(inst) == .writes_first and mem.size > 0;
            const is_store = writes and
                (std.mem.find(u8, name, "mov") != null and !std.mem.startsWith(u8, name, "cmov") or std.mem.startsWith(u8, name, "set"));
            if (!is_store) try check.addRead(mem);
            if (writes) try check.uses.append(check.arena, .{ .kind = .write, .mem = mem });
        };
    }
    check.first_uses[insts.len] = @intCast(check.uses.items.len);
}

fn addRead(check: *SlotCheck, mem: Mem) Error!void {
    try check.uses.append(check.arena, .{ .kind = .read, .mem = mem });
    const gop = try check.reads.getOrPut(check.arena, mem.frame);
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    try gop.value_ptr.append(check.arena, mem);
}

const Index = Mir.Inst.Index;
const Instruction = encoder.Instruction;
const Operand = Instruction.Operand;
const Register = bits.Register;

const Allocator = std.mem.Allocator;
const bits = @import("bits.zig");
const encoder = @import("encoder.zig");
const InternPool = @import("../../InternPool.zig");
const Lower = @import("Lower.zig");
const Mir = @import("Mir.zig");
const Slots = @import("Slots.zig");
const std = @import("std");
const print = std.debug.print;
