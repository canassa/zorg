//! Uses registers instead of stack slots where both hold the same bytes, on finished MIR.
//!
//! Code generation stores a value when it needs the register for something else, and loads it again at
//! every later use, even if the register was not written since. `reuse` follows which registers hold
//! the bytes of a slot and lets instructions read the register.
//!
//! Only slots which nothing takes the address of take part: no store through a pointer and no call can
//! change them. An instruction that is not listed in `effectOf` may write any register.
//!
//! On the way, it lets instructions read registers from where they were copied, see `Copies.zig`.
//! Loads from a slot that is a copy of another one read the other one, see `SlotCopies.zig`.
//!
//! `DeadMoves.zig` removes the instructions that nothing needs any more.
//!
//! `SlotRegisters.zig` then gives slots registers that nothing else uses at the same time.
//!
//! `dropStores` removes the stores of bytes that nothing loads, in any part of the function. Slots that
//! debug info refers to are left alone by both, so a debugger can read and write variables.
//!
//! `SlotCheck.zig` and `RegistersCheck.zig` prove the result with implementations of their own.

/// `--debug-slots`
pub const Mode = enum { off, on, verify };

const Slots = @This();

gpa: Allocator,
ip: *const InternPool,
tags: []Mir.Inst.Tag,
ops: []Mir.Inst.Ops,
datas: []Mir.Inst.Data,
extra: []u32,
/// Whether the address of a slot is used other than for direct accesses, by `FrameIndex`.
excluded: std.bit_set.Dynamic,
/// For each instruction, `no_label`, `opaque_label` or an index into `states` for a label
/// which only later code than all of its jumps can follow.
labels: []u32,
/// See `findTables`.
table_ends: []u32,
states: std.ArrayList(State),
/// The instructions that access a slot directly, in order. All but the index is only known after `findAccesses`.
accesses: std.ArrayList(Direct) = .empty,

pub const no_label = std.math.maxInt(u32);
pub const opaque_label = no_label - 1;
/// A forward label before the first jump to it was seen.
const new_label = no_label - 2;

/// Neither inline assembly nor volatile memory accesses can be told apart from others in MIR, and both
/// have to stay as they are, so functions with them are left alone.
pub fn isSupported(air: *const Air, zcu: *const Zcu) bool {
    for (air.instructions.items(.tag), air.instructions.items(.data)) |tag, data| switch (tag) {
        .assembly => return false,
        .load => if (air.typeOf(data.ty_op.operand, &zcu.intern_pool).isVolatilePtr(zcu)) return false,
        .store, .store_safe => if (air.typeOf(data.bin_op.lhs, &zcu.intern_pool).isVolatilePtr(zcu)) return false,
        else => {},
    };
    return true;
}

/// The bytes of a slot that are loaded, in 64 parts of the same size.
const Loaded = struct {
    parts: u64 = 0,
    log2_part: u5,

    fn init(size: u32) Loaded {
        return .{ .log2_part = @intCast(std.math.log2_int_ceil(u32, @max(size, 1)) -| 6) };
    }

    fn mask(loaded: Loaded, access: Access) u64 {
        const all = std.math.maxInt(u64);
        if (access.size == 0 or access.off < 0) return all;
        const first = @as(u32, @intCast(access.off)) >> loaded.log2_part;
        const last = (@as(u32, @intCast(access.off)) + access.size - 1) >> loaded.log2_part;
        if (last > 63) return all;
        return (@as(u64, all) >> @intCast(63 - (last - first))) << @intCast(first);
    }
};

/// Returns whether any went away.
fn dropStores(slots: *Slots, frame_sizes: []const u31) Allocator.Error!bool {
    const loaded = try slots.gpa.alloc(Loaded, frame_sizes.len);
    defer slots.gpa.free(loaded);
    for (loaded, frame_sizes) |*frame, size| frame.* = .init(size);

    var any = false;
    for (slots.accesses.items) |direct| {
        // `DeadMoves` can have removed it since `findAccesses`.
        if (slots.ops[direct.index] == .pseudo_dead_none) continue;
        if (slots.isDroppable(direct)) any = true else {
            const frame = &loaded[direct.access.frame];
            frame.parts |= frame.mask(direct.access);
        }
    }
    if (!any) return false;
    any = false;
    for (slots.accesses.items) |direct| {
        if (!slots.isDroppable(direct)) continue;
        const frame = &loaded[direct.access.frame];
        if (frame.parts & frame.mask(direct.access) != 0) continue;
        slots.kill(direct.index);
        any = true;
    }
    return any;
}

/// Finds out what the instructions in `accesses` do now. Some do not access a slot any more.
fn findAccesses(slots: *Slots) void {
    var len: usize = 0;
    for (slots.accesses.items) |direct| {
        const index = direct.index;
        const access = slots.accessOf(slots.tags[index], slots.ops[index], slots.datas[index]) orelse continue;
        slots.accesses.items[len] = .{ .index = index, .access = access };
        len += 1;
    }
    slots.accesses.shrinkRetainingCapacity(len);
}

/// Whether the instruction does nothing but to write bytes that only direct accesses can load.
fn isDroppable(slots: *const Slots, direct: Direct) bool {
    const op = slots.ops[direct.index];
    const access = direct.access;
    switch (slots.tags[direct.index]) {
        .mov, .mova, .movu => switch (op) {
            .mr, .mi_s, .mi_u => {},
            else => return false,
        },
        .set => if (op != .m) return false,
        else => return false,
    }
    // The caller wrote the arguments, and its frame ends elsewhere.
    return access.size > 0 and !slots.excluded.isSet(access.frame) and access.frame >= bits.FrameIndex.named_count;
}

/// Runs the pass, and `SlotCheck` and `RegistersCheck` for what it did.
pub fn runVerified(
    gpa: Allocator,
    ip: *const InternPool,
    insts: Slice,
    extra: []u32,
    table: []const Mir.Inst.Index,
    frame_sizes: []const u31,
    interface: DeadMoves.Interface,
    registers: ?SlotRegisters.Target,
    target: *const std.Target,
) SlotCheck.Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var stages: Stages = .{ .arena = arena_state.allocator(), .insts = insts, .extra = extra, .table = table };
    const before = try stages.copy();
    try SlotCheck.checkCalls(before, interface.calls);
    try SlotCheck.checkStores(gpa, ip, target, interface, before, frame_sizes);
    runStages(gpa, ip, insts, extra, table, frame_sizes, interface, registers, &stages) catch |err| switch (err) {
        error.LoopNeedsMore => {
            std.debug.print("stack slot check: a loop needs more registers than its jumps back knew\n", .{});
            return error.SlotCheckFailed;
        },
        else => |e| return e,
    };
    if (stages.moved) |moved| {
        try SlotCheck.run(gpa, ip, target, interface, before, moved[0]);
        var moved_interface = interface;
        moved_interface.unnamed = try RegistersCheck.run(gpa, ip, target, interface, moved[0], moved[1]);
        try SlotCheck.run(gpa, ip, target, moved_interface, moved[1], stages.now());
    } else try SlotCheck.run(gpa, ip, target, interface, before, stages.now());
}

/// The code between two passes.
const Stages = struct {
    arena: Allocator,
    insts: Slice,
    extra: []const u32,
    table: []const Mir.Inst.Index,
    /// Before and after `SlotRegisters`, if it did anything.
    moved: ?[2]Mir = null,

    fn now(stages: *const Stages) Mir {
        return .{
            .instructions = stages.insts,
            .extra = stages.extra,
            .string_bytes = &.{},
            .locals = &.{},
            .table = stages.table,
            .frame_locs = .empty,
        };
    }

    fn copy(stages: *const Stages) Allocator.Error!Mir {
        var mir = stages.now();
        var list = stages.insts.toMultiArrayList();
        list = try list.clone(stages.arena);
        mir.instructions = list.slice();
        mir.extra = try stages.arena.dupe(u32, stages.extra);
        return mir;
    }
};

/// After `error.LoopNeedsMore`, the code can not be used.
pub const Error = Allocator.Error || error{LoopNeedsMore};

/// `registers` is `null` if no slot should move to a register.
pub fn run(gpa: Allocator, ip: *const InternPool, insts: Slice, extra: []u32, table: []const Mir.Inst.Index, frame_sizes: []const u31, interface: DeadMoves.Interface, registers: ?SlotRegisters.Target) Error!void {
    return runStages(gpa, ip, insts, extra, table, frame_sizes, interface, registers, null);
}

fn runStages(
    gpa: Allocator,
    ip: *const InternPool,
    insts: Slice,
    extra: []u32,
    table: []const Mir.Inst.Index,
    frame_sizes: []const u31,
    interface: DeadMoves.Interface,
    registers: ?SlotRegisters.Target,
    stages: ?*Stages,
) Error!void {
    var slots: Slots = .{
        .gpa = gpa,
        .ip = ip,
        .tags = insts.items(.tag),
        .ops = insts.items(.ops),
        .datas = insts.items(.data),
        .extra = extra,
        .excluded = try .initEmpty(gpa, frame_sizes.len),
        .labels = &.{},
        .table_ends = &.{},
        .states = .empty,
    };
    defer {
        slots.excluded.deinit(gpa);
        gpa.free(slots.labels);
        gpa.free(slots.table_ends);
        slots.states.deinit(gpa);
        slots.accesses.deinit(gpa);
    }
    if (!try slots.excludeAddressed()) return;
    slots.labels = try gpa.alloc(u32, insts.len + 1);
    slots.findLabels(table);
    slots.table_ends = try gpa.alloc(u32, table.len);
    if (table.len > 0) slots.findTables();
    const infos = try gpa.alloc(DeadMoves.Info, insts.len + 1);
    defer gpa.free(infos);
    var dead: DeadMoves = .init(&slots, table, interface, infos);
    if (dead.unknownCall() != null) return;
    try slots.reuse(&dead);
    slots.findAccesses();
    if (registers) |target| {
        var pass: SlotRegisters = .{ .slots = &slots, .dead = &dead, .infos = infos, .returned_vectors = interface.ret_vectors, .saved = slots.savedRegisters(interface.cc) };
        defer pass.deinit();
        const has_cells = try pass.init(frame_sizes.len, target);
        dead.findNeeded(interface.calls, if (has_cells) &pass else null);
        if (has_cells) {
            const before = if (stages) |s| try s.copy() else null;
            if (pass.apply(&dead, target, interface.frame)) if (stages) |s| {
                s.moved = .{ before.?, try s.copy() };
            };
        }
        try dead.remove();
    } else try dead.run(interface.calls);
    if (try slots.dropStores(frame_sizes)) try dead.remove();
}

pub const Direct = struct {
    index: Mir.Inst.Index,
    access: Access = undefined,
    /// For `SlotRegisters`.
    cell: u32 = undefined,
    use: SlotRegisters.Use = undefined,
};

/// Where the function saves registers. `SlotRegisters` relies on what is behind it.
pub fn findPushes(slots: *const Slots) ?Mir.Inst.Index {
    const start = @min(slots.ops.len, 32);
    return @intCast(std.mem.findScalar(Mir.Inst.Ops, slots.ops[0..start], .pseudo_push_reg_list) orelse return null);
}

/// The registers that the function saves at its start.
fn savedRegisters(slots: *const Slots, cc: std.lang.CallingConvention.Tag) u16 {
    const index = slots.findPushes() orelse return 0;
    const regs = abi.getCalleePreservedRegs(cc);
    var saved: u16 = 0;
    var it = slots.datas[index].reg_list.iterator(.{});
    while (it.next()) |i| saved |= DeadMoves.bitOf(regs[i]);
    return saved;
}

/// Collects the accesses of slots. Returns whether there is any, or a copy, extension or `lea`.
fn excludeAddressed(slots: *Slots) Allocator.Error!bool {
    for ([_]bits.FrameIndex{ .ret_addr, .base_ptr, .stack_frame, .call_frame }) |frame|
        slots.excluded.set(@backingInt(frame));
    var any = false;
    for (slots.tags, slots.ops, slots.datas, 0..) |tag, op, data, index| {
        switch (op) {
            .pseudo_dbg_arg_fa, .pseudo_dbg_var_fa, .pseudo_dbg_arg_pfa, .pseudo_dbg_var_pfa => slots.excluded.set(@backingInt(data.fa.index)),
            .rr => switch (tag) {
                .mov, .movzx, .movsx => any = true,
                else => {},
            },
            else => if (memoryPayload(op, data)) |payload| {
                if (tag == .lea) any = true;
                const mem = memory(slots.extra, payload);
                if (mem.info.base != .frame) continue;
                try slots.accesses.append(slots.gpa, .{ .index = @intCast(index) });
                if (tag == .lea or tag == .pseudo) slots.excluded.set(mem.base) else any = true;
            },
        }
    }
    return any;
}

fn findLabels(slots: *Slots, table: []const Mir.Inst.Index) void {
    @memset(slots.labels, no_label);
    for (slots.tags, slots.ops, slots.datas, 0..) |tag, op, data, index| {
        if (!isJump(tag, op)) continue;
        const label = &slots.labels[data.inst.inst];
        if (data.inst.inst <= index) label.* = opaque_label else if (label.* == no_label) label.* = new_label;
    }
    for (table) |target| slots.labels[target] = opaque_label;
}

/// The tables of all switches are behind each other. Finds the end of each one, for the index of its first entry.
/// All others are 0. A table ends where the next one starts that a jump uses. If no jump uses the next one any
/// more, the end is too far behind, which only adds targets.
fn findTables(slots: *Slots) void {
    const ends = slots.table_ends;
    @memset(ends, 0);
    for (slots.tags, slots.ops, slots.datas) |tag, op, data| {
        if (tableStart(tag, op, data, slots.extra, ends.len)) |start| ends[start] = 1;
    }
    var end: u32 = @intCast(ends.len);
    var start = end;
    while (start > 0) {
        start -= 1;
        if (ends[start] == 0) continue;
        ends[start] = end;
        end = start;
    }
}

/// The index of the first entry of the table that this jumps through. `null` if this is anything else, or if it is
/// not certain where the table starts.
pub fn tableStart(tag: Mir.Inst.Tag, op: Mir.Inst.Ops, data: Mir.Inst.Data, extra: []const u32, table_len: usize) ?u32 {
    if (tag != .j or op != .m and op != .rm) return null;
    const mem = memory(extra, memoryPayload(op, data).?);
    if (mem.info.base != .table or mem.info.mod != .rm or mem.info.index == .none) return null;
    // The index counts entries. A negative offset is larger than any table.
    const entry_size = mem.info.scale.toFactor();
    if (mem.off % entry_size != 0 or mem.off / entry_size >= table_len) return null;
    return mem.off / entry_size;
}

/// `size` bytes of the slot `frame` at `off`, where `size` is 0 for no slot.
const Bytes = packed struct(u64) {
    off: i32 = 0,
    size: u4 = 0,
    frame: u28 = 0,

    const none: Bytes = .{};
};

const State = struct {
    /// The low bytes of each general purpose register are the same as these.
    held: [16][2]Bytes = @splat(@splat(.none)),
    /// Has the bit of each register that holds any.
    holders: u16 = 0,
    /// Whether bits 32 to 63 of each register are zero.
    is_dword: u16 = 0,
    copies: Copies.State = .{},
    slot_copies: SlotCopies = .{},

    fn forget(state: *State, reg: Register) void {
        if (reg == .none or !isGp(reg)) return;
        state.held[gpId(reg)] = @splat(.none);
        state.holders &= ~bit(reg);
        state.is_dword &= ~bit(reg);
        state.copies.forget(reg);
    }

    fn add(state: *State, reg: Register, bytes: Bytes) void {
        const held = &state.held[gpId(reg)];
        state.holders |= bit(reg);
        for (held) |*entry| if (entry.size == 0) {
            entry.* = bytes;
            return;
        };
        held.* = .{ held[1], bytes };
    }

    fn write(state: *State, written: Access) void {
        state.slot_copies.write(written);
        var it: Holders = .{ .mask = state.holders };
        while (it.next()) |id| for (&state.held[id]) |*entry| {
            if (entry.size > 0 and entry.frame == written.frame and
                (written.size == 0 or entry.off < @as(i64, written.off) + written.size and
                    written.off < @as(i64, entry.off) + entry.size))
                entry.* = .none;
        };
    }

    fn holds(state: *const State, reg: Register, bytes: Bytes) bool {
        for (state.held[gpId(reg)]) |entry| {
            if (entry.frame == bytes.frame and entry.off == bytes.off and entry.size >= bytes.size) return true;
        }
        return false;
    }

    fn find(state: *const State, bytes: Bytes, prefer: Register) ?Register {
        if (isGp(prefer) and state.holds(prefer, bytes)) return prefer.to64();
        var it: Holders = .{ .mask = state.holders };
        while (it.next()) |id| {
            const reg: Register = @fromBackingInt(@intCast(@backingInt(Register.rax) + @as(u8, id)));
            if (state.holds(reg, bytes)) return reg;
        }
        return null;
    }

    fn merge(state: *State, other: *const State) void {
        var it: Holders = .{ .mask = state.holders };
        while (it.next()) |id| for (&state.held[id]) |*entry| {
            if (entry.size == 0) continue;
            const size: u4 = for (other.held[id]) |other_entry| {
                if (other_entry.frame == entry.frame and other_entry.off == entry.off) break @min(entry.size, other_entry.size);
            } else 0;
            if (size == 0) entry.* = .none else entry.size = size;
        };
        state.is_dword &= other.is_dword;
        state.copies.merge(&other.copies);
        state.slot_copies.merge(&other.slot_copies);
    }
};

const Holders = struct {
    mask: u16,

    fn next(it: *Holders) ?u4 {
        if (it.mask == 0) return null;
        const id: u4 = @intCast(@ctz(it.mask));
        it.mask &= it.mask - 1;
        return id;
    }
};

/// The bytes of a slot that an instruction accesses, or all of them if `size` is 0.
const Access = SlotCopies.Range;

fn reuse(slots: *Slots, dead: *DeadMoves) Allocator.Error!void {
    var state: State = .{};
    var reachable = true;
    for (0..slots.tags.len) |index| {
        switch (slots.labels[index]) {
            no_label => {},
            opaque_label => {
                state = .{};
                reachable = true;
            },
            // The jump to it is not reachable.
            new_label => {},
            else => |label| {
                if (reachable) state.merge(&slots.states.items[label]) else state = slots.states.items[label];
                reachable = true;
            },
        }
        if (!reachable) {
            // The passes behind this take what is not added for something that changes every register.
            if (isDebugMarker(slots.ops[index])) dead.add(@intCast(index), .none);
            continue;
        }
        slots.useRegister(@intCast(index), &state);
        if (state.slot_copies.len > 0 and slots.useSource(@intCast(index), &state)) slots.useRegister(@intCast(index), &state);
        const tag = slots.tags[index];
        const op = slots.ops[index];
        const effect: Effect = if (slots.isThreadLocal(op, slots.datas[index])) .unknown else effectOf(tag, op, slots.datas[index]);
        const old = slots.datas[index];
        if (state.copies.copied != 0 and tag != .pseudo) switch (effect) {
            .none, .first, .first_ax_dx, .call => Copies.readOriginals(&state.copies, tag, op, &slots.datas[index], slots.extra),
            .both, .end, .unknown => {},
        };
        const data = slots.datas[index];
        if (Copies.isCopy(tag, op, data) and state.copies.has(data.rr.r1, data.rr.r2, state.is_dword)) {
            slots.kill(@intCast(index));
            continue;
        }
        if (isJump(tag, op)) {
            const label = &slots.labels[data.inst.inst];
            switch (label.*) {
                no_label => unreachable,
                opaque_label => {},
                new_label => {
                    label.* = @intCast(slots.states.items.len);
                    try slots.states.append(slots.gpa, state);
                },
                else => slots.states.items[label.*].merge(&state),
            }
        }
        switch (effect) {
            .none => {},
            .first => slots.writeFirst(&state, tag, op, data, old),
            .first_ax_dx => {
                slots.writeFirst(&state, tag, op, data, old);
                state.forget(.rax);
                state.forget(.rdx);
            },
            .both => {
                state.forget(data.rr.r1);
                state.forget(data.rr.r2);
            },
            .call => for (state.held[0..12], 0..) |*held, id| {
                // The registers which every calling convention preserves: r12 to r15.
                comptime for (.{ .auto, .x86_64_sysv, .x86_64_win }) |cc| for ([_]Register{ .r12, .r13, .r14, .r15 }) |reg|
                    assert(std.mem.findScalar(Register, abi.getCalleePreservedRegs(cc), reg) != null);
                held.* = @splat(.none);
                state.holders &= ~(@as(u16, 1) << @intCast(id));
                state.is_dword &= ~(@as(u16, 1) << @intCast(id));
            },
            .end => reachable = false,
            .unknown => state = .{},
        }
        if (effect == .call) {
            state.copies.call();
            if (dead.infos[index].ends) reachable = false;
        }
        dead.add(@intCast(index), effect);
    }
}

/// Lets the instruction read a register instead of the slot, if one holds the same bytes.
fn useRegister(slots: *Slots, index: Mir.Inst.Index, state: *State) void {
    const tag = slots.tags[index];
    const op = &slots.ops[index];
    // A copy, because the new data must not overlap what it is made from.
    const data = slots.datas[index];
    const reads = switch (tag) {
        .mov, .add, .sub, .@"and", .@"or", .xor, .adc, .sbb, .movzx, .popcnt => op.* == .rm and data.rx.fixes == ._,
        .movsx => op.* == .rm and (data.rx.fixes == ._ or data.rx.fixes == ._d),
        .cmov => op.* == .rm,
        .mul => (op.* == .rm or op.* == .rmi_s or op.* == .rmi_u) and data.rx.fixes == .i_,
        .cmp, .@"test" => switch (op.*) {
            .rm, .mr => data.rx.fixes == ._,
            .mi_s, .mi_u => data.x.fixes == ._,
            else => false,
        },
        else => false,
    };
    if (!reads) return;
    const has_reg = op.* != .mi_s and op.* != .mi_u;
    const reg: Register = if (has_reg) data.rx.r1 else .none;
    if (has_reg and !reg.isClass(.general_purpose)) return;
    const access = slots.accessOf(tag, op.*, data) orelse return;
    const bytes = slots.trackable(access) orelse return;
    // Everything but the extensions reads as much as the register is wide.
    if (has_reg and tag != .movzx and tag != .movsx and byteSize(reg.size()) != bytes.size) return;
    const source = (state.find(bytes, reg) orelse return).toBitSize(8 * @as(u64, bytes.size));

    // `DeadMoves` takes these for ones that do not read the register.
    if ((tag == .xor or tag == .sub) and op.* == .rm and reg == source) return;

    if (tag == .mov and reg.id() == source.id() and (bytes.size != 4 or state.is_dword & bit(reg) != 0)) {
        slots.kill(index);
        return;
    }
    switch (op.*) {
        .rm => {
            op.* = .rr;
            slots.datas[index] = .{ .rr = .{ .fixes = data.rx.fixes, .r1 = reg, .r2 = source } };
        },
        .mr => {
            op.* = .rr;
            slots.datas[index] = .{ .rr = .{ .fixes = data.rx.fixes, .r1 = source, .r2 = reg } };
        },
        .rmi_s, .rmi_u => {
            op.* = if (op.* == .rmi_s) .rri_s else .rri_u;
            slots.datas[index] = .{ .rri = .{ .fixes = data.rx.fixes, .r1 = reg, .r2 = source, .i = slots.extra[data.rx.payload] } };
        },
        .mi_s, .mi_u => {
            op.* = if (op.* == .mi_s) .ri_s else .ri_u;
            slots.datas[index] = .{ .ri = .{ .fixes = data.x.fixes, .r1 = source, .i = slots.extra[data.x.payload] } };
        },
        else => unreachable,
    }
}

/// Lets the instruction read the slot that the one it reads is a copy of.
fn useSource(slots: *Slots, index: Mir.Inst.Index, state: *const State) bool {
    const tag = slots.tags[index];
    const op = slots.ops[index];
    const data = slots.datas[index];
    const access = slots.accessOf(tag, op, data) orelse return false;
    switch (effectOf(tag, op, data)) {
        .none, .first_ax_dx => {},
        .first => if (isMemoryFirst(op)) return false,
        .both, .call, .end, .unknown => return false,
    }
    if (tag == .pseudo or slots.excluded.isSet(access.frame)) return false;
    const source = state.slot_copies.sourceOf(access) orelse return false;
    // See `Mir.Memory`.
    const words = slots.extra[memoryPayload(op, data).?..][1..3];
    words.* = .{ source.frame, @bitCast(source.off) };
    return true;
}

/// Follows an instruction that writes its first operand and no other register or memory.
/// `old` is the instruction before `Copies` changed what it reads. The registers there hold the same bytes, and
/// can do so for longer.
fn writeFirst(slots: *const Slots, state: *State, tag: Mir.Inst.Tag, op: Mir.Inst.Ops, data: Mir.Inst.Data, old: Mir.Inst.Data) void {
    const is_move = tag == .mov and switch (op) {
        .rr => data.rr.fixes == ._,
        .rm, .mr => data.rx.fixes == ._,
        else => false,
    };
    if (isMemoryFirst(op)) {
        const access = slots.accessOf(tag, op, data) orelse return;
        state.write(access);
        if (!is_move or !data.rx.r1.isClass(.general_purpose)) return;
        const bytes = slots.trackable(access) orelse return;
        if (byteSize(data.rx.r1.size()) != bytes.size) return;
        for (state.held[gpId(old.rx.r1)]) |source| if (source.size >= bytes.size) {
            state.slot_copies.add(access, .{ .frame = source.frame, .off = source.off, .size = bytes.size });
            break;
        };
        state.add(data.rx.r1, bytes);
        if (old.rx.r1 != data.rx.r1) state.add(old.rx.r1, bytes);
        return;
    }
    const reg = firstRegister(op, data) orelse return;
    if (!isGp(reg)) return;
    // The low bytes of the result, where they come from a slot or another register.
    var held: [2]Bytes = @splat(.none);
    if (reg.isClass(.general_purpose)) switch (op) {
        .rr => if (is_move and data.rr.r2.isClass(.general_purpose)) {
            held = state.held[gpId(old.rr.r2)];
            const size = byteSize(reg.size());
            for (&held) |*entry| entry.size = @min(entry.size, size);
        } else if (tag == .movzx and data.rr.r2.isClass(.general_purpose)) {
            held = state.held[gpId(old.rr.r2)];
            const size = byteSize(data.rr.r2.size());
            for (&held) |*entry| entry.size = @min(entry.size, size);
        },
        .rm => if (is_move or (tag == .movzx and data.rx.fixes == ._)) {
            if (slots.accessOf(tag, op, data)) |access| if (slots.trackable(access)) |bytes| {
                if (tag == .movzx or byteSize(reg.size()) == bytes.size) held[0] = bytes;
            };
        },
        else => {},
    };
    const is_dword = state.is_dword;
    state.forget(reg);
    if (Copies.isCopy(tag, op, data)) state.copies.copy(reg, data.rr.r2, is_dword);
    for (held) |bytes| if (bytes.size > 0) state.add(reg, bytes);
    switch (tag) {
        // These write the whole register if their result has 32 bits.
        .mov, .movzx, .lea, .add, .sub, .@"and", .@"or", .xor => if (reg.isClass(.general_purpose) and reg.size() == .dword) {
            state.is_dword |= bit(reg);
        },
        else => {},
    }
}

pub const Effect = enum {
    /// Writes neither general purpose registers nor slots.
    none,
    /// Writes at most the first operand.
    first,
    /// Writes at most the first operand, rax and rdx.
    first_ax_dx,
    /// Writes both register operands.
    both,
    call,
    /// Continues elsewhere.
    end,
    /// Can write everything.
    unknown,
};

/// Makes no code.
fn isDebugMarker(op: Mir.Inst.Ops) bool {
    return @backingInt(op) >= @backingInt(Mir.Inst.Ops.pseudo_dbg_prologue_end_none) and
        @backingInt(op) <= @backingInt(Mir.Inst.Ops.pseudo_dbg_var_none);
}

pub fn effectOf(tag: Mir.Inst.Tag, op: Mir.Inst.Ops, data: Mir.Inst.Data) Effect {
    switch (op) {
        .pseudo_dbg_prologue_end_none,
        .pseudo_dbg_line_stmt_line_column,
        .pseudo_dbg_line_line_column,
        .pseudo_dbg_epilogue_begin_line_column,
        .pseudo_dbg_enter_block_none,
        .pseudo_dbg_leave_block_none,
        .pseudo_dbg_enter_inline_func,
        .pseudo_dbg_leave_inline_func,
        .pseudo_dbg_moved_from_i,
        .pseudo_dbg_moved_start_i,
        .pseudo_dbg_moved_end_i,
        .pseudo_dbg_end_none,
        .pseudo_dbg_arg_i_s,
        .pseudo_dbg_arg_i_u,
        .pseudo_dbg_arg_i_64,
        .pseudo_dbg_arg_ro,
        .pseudo_dbg_arg_fa,
        .pseudo_dbg_arg_pfa,
        .pseudo_dbg_arg_m,
        .pseudo_dbg_arg_val,
        .pseudo_dbg_arg_none,
        .pseudo_dbg_var_args_none,
        .pseudo_dbg_var_i_s,
        .pseudo_dbg_var_i_u,
        .pseudo_dbg_var_i_64,
        .pseudo_dbg_var_ro,
        .pseudo_dbg_var_fa,
        .pseudo_dbg_var_pfa,
        .pseudo_dbg_var_m,
        .pseudo_dbg_var_val,
        .pseudo_dbg_var_none,
        .pseudo_dead_none,
        .pseudo_j_z_and_np_inst,
        .pseudo_j_nz_or_p_inst,
        => return .none,
        .pseudo_cmov_z_and_np_rr,
        .pseudo_cmov_nz_or_p_rr,
        .pseudo_set_z_and_np_r,
        .pseudo_set_nz_or_p_r,
        => return .both,
        else => if (tag == .pseudo) return .unknown,
    }
    switch (tag) {
        .call => return .call,
        .j => return if (op == .inst and data.inst.fixes != ._mp) .none else .end,
        .ret, .ud => return .end,
        // In `div` form, these have an operand and write rdx:rax. Those of the x87 have the same tags.
        .mul => return switch (op) {
            .r => if (data.r.fixes == ._ or data.r.fixes == .i_) .first_ax_dx else .unknown,
            .m => if (data.x.fixes == ._ or data.x.fixes == .i_) .first_ax_dx else .unknown,
            .rr, .rm, .rri_s, .rri_u, .rmi_s, .rmi_u => .first,
            .rmi => if (data.rix.fixes == .i_ or data.rix.fixes == .pcl_qdq) .first else .unknown,
            // `mulx` writes two registers, but has three operands like the ones of AVX.
            .rrr => if (isAvxMul(data.rrr.fixes)) .first else .unknown,
            .rrm => if (isAvxMul(data.rrx.fixes)) .first else .unknown,
            .rrri => if (data.rrri.fixes == .vpcl_qdq) .first else .unknown,
            .rrmi => if (data.rrix.fixes == .vpcl_qdq) .first else .unknown,
            else => .unknown,
        },
        .div => return switch (op) {
            .r => if (data.r.fixes == ._ or data.r.fixes == .i_) .first_ax_dx else .unknown,
            .m => if (data.x.fixes == ._ or data.x.fixes == .i_) .first_ax_dx else .unknown,
            .rr, .rm, .rrr, .rrm => .first,
            else => .unknown,
        },
        .cbw, .cwde, .cdqe, .cwd, .cdq, .cqo => return if (op == .none) .first_ax_dx else .unknown,
        else => {},
    }
    // Without operands, these are string instructions.
    if (op == .none) return .unknown;
    return switch (tag) {
        .cmp => switch (op) {
            .rr => if (data.rr.fixes == ._) .none else .first,
            .rm, .mr => if (data.rx.fixes == ._) .none else .first,
            .ri_s, .ri_u, .mi_s, .mi_u => .none,
            else => .first,
        },
        .@"test", .comi, .ucomi, .push => .none,
        .in => if (op == .r and data.r.fixes == ._c or op == .m and data.x.fixes == ._c) .first else .unknown,
        .de => .first,
        // zig fmt: off
        .mov, .movzx, .movsx, .lea, .cmov, .set, .pop, .swap, .bt, .bs, .bls, .andn, .bextr, .bzhi, .pdep, .pext,
        .add, .adc, .sub, .sbb, .@"and", .@"or", .xor, .neg, .not, .sh, .sa, .ro, .rc, .lzcnt, .tzcnt, .popcnt,
        .mova, .movu, .movddup, .movshdup, .movsldup, .movhl, .movlh, .movmsk, .max, .maxs, .maxu, .min, .mins, .minu,
        .sqrt, .round, .shuf, .shufh, .shufl, .unpckh, .unpckl, .unpckhbw, .unpckhdq, .unpckhwd, .unpcklbw, .unpckldq,
        .unpcklwd, .unpckhqdq, .unpcklqdq, .extr, .insr, .extract, .insert, .blend, .blendv, .broadcast, .permil, .perm,
        .perm2, .cmpeq, .cmpgt, .mull, .mulh, .sll, .srl, .sra, .sllv, .srlv, .srav, .fmadd132, .fmadd213, .fmadd231,
        .cvtsi2, .cvtss2si, .cvtsd2si, .cvttss2si, .cvttsd2si, .cvtss2, .cvtsd2, .cvtdq2, .cvtps2, .cvtpd2,
        .cvttps2dq, .cvttpd2dq, .cvtps2dq, .cvtpd2dq, .cvtph2, .cvtps2ph, .movh, .movl,
        // zig fmt: on
        => .first,
        else => .unknown,
    };
}

/// Whether a `mul` with these fixes writes only its first operand, if it has three.
fn isAvxMul(fixes: Mir.Inst.Fixes) bool {
    return switch (fixes) {
        .v_ss, .v_sd, .v_ps, .v_pd, .vp_dq, .vp_udq => true,
        else => false,
    };
}

/// `Emit.zig` turns the access of a thread-local variable into several instructions, which also write rax and rdi
/// or call a function, depending on the object format.
pub fn usesThreadLocal(ip: *const InternPool, extra: []const u32, op: Mir.Inst.Ops, data: Mir.Inst.Data) bool {
    const mem = memory(extra, memoryPayload(op, data) orelse return false);
    if (mem.info.base != .nav) return false;
    const nav: InternPool.Nav.Index = @fromBackingInt(mem.base);
    return ip.getNav(nav).resolved.?.@"threadlocal";
}

fn isThreadLocal(slots: *const Slots, op: Mir.Inst.Ops, data: Mir.Inst.Data) bool {
    return usesThreadLocal(slots.ip, slots.extra, op, data);
}

/// Returns `null` for an instruction without direct access to a slot.
pub fn accessOf(slots: *const Slots, tag: Mir.Inst.Tag, op: Mir.Inst.Ops, data: Mir.Inst.Data) ?Access {
    const mem = memory(slots.extra, memoryPayload(op, data) orelse return null);
    if (mem.info.base != .frame) return null;
    // A bit offset in a register can reach beyond the operand.
    const is_exact = mem.info.mod == .rm and mem.info.index == .none and tag != .bt;
    return .{
        .frame = mem.base,
        .off = @bitCast(mem.off),
        .size = if (is_exact) byteSize(mem.info.size) else 0,
    };
}

/// The bytes if a general purpose register can hold them, and only direct accesses change them.
fn trackable(slots: *const Slots, access: Access) ?Bytes {
    switch (access.size) {
        1, 2, 4, 8 => {},
        else => return null,
    }
    if (slots.excluded.isSet(access.frame)) return null;
    return .{ .frame = @intCast(access.frame), .off = access.off, .size = @intCast(access.size) };
}

pub fn kill(slots: *Slots, index: Mir.Inst.Index) void {
    slots.tags[index] = .pseudo;
    slots.ops[index] = .pseudo_dead_none;
    slots.datas[index] = .{ .none = .{} };
}

pub fn isMemoryFirst(op: Mir.Inst.Ops) bool {
    return switch (op) {
        .m, .mi_s, .mi_u, .mr, .mrr, .mri => true,
        else => false,
    };
}

pub fn firstRegister(op: Mir.Inst.Ops, data: Mir.Inst.Data) ?Register {
    return switch (op) {
        .r => data.r.r1,
        .rr => data.rr.r1,
        .rrr => data.rrr.r1,
        .rrrr => data.rrrr.r1,
        .rrri => data.rrri.r1,
        .rri_s, .rri_u => data.rri.r1,
        .ri_s, .ri_u, .ri_64 => data.ri.r1,
        .rm, .rmi_s, .rmi_u => data.rx.r1,
        .rmr, .rrm => data.rrx.r1,
        .rmi => data.rix.r1,
        .rrmr => data.rrrx.r1,
        .rrmi => data.rrix.r1,
        else => null,
    };
}

/// Where the `Mir.Memory` of an instruction is in `extra`.
pub fn memoryPayload(op: Mir.Inst.Ops, data: Mir.Inst.Data) ?u32 {
    return switch (op) {
        .rm, .mr, .pseudo_cmov_nz_or_p_rm, .pseudo_set_z_and_np_m, .pseudo_set_nz_or_p_m => data.rx.payload,
        .rmi_s, .rmi_u => data.rx.payload + 1,
        .rmr, .rrm, .mrr => data.rrx.payload,
        .rmi, .mri => data.rix.payload,
        .rrmr => data.rrrx.payload,
        .rrmi => data.rrix.payload,
        .m, .pseudo_dbg_arg_m, .pseudo_dbg_var_m => data.x.payload,
        .mi_s, .mi_u => data.x.payload + 1,
        else => null,
    };
}

/// The fields of `Mir.Memory` in order, see `CodeGen.addExtra`.
pub fn memory(extra: []const u32, payload: u32) Mir.Memory {
    const info, const base, const off, const rest = extra[payload..][0..4].*;
    return .{ .info = @bitCast(info), .base = base, .off = off, .extra = rest };
}

/// 0 if it is not known.
pub fn byteSize(size: bits.Memory.Size) u8 {
    return switch (size) {
        .byte, .low_byte => 1,
        .word => 2,
        .dword => 4,
        .qword => 8,
        .tbyte => 10,
        .xword => 16,
        .yword => 32,
        .zword => 64,
        .none, .ptr, .gpr, .high_byte => 0,
    };
}

/// For each register, the bit of the general purpose register that it is or is a part of, or 0.
pub const gp_bits: [256]u16 = table: {
    var table: [256]u16 = @splat(0);
    @setEvalBranchQuota(10_000);
    for (std.enums.values(Register)) |reg| switch (reg) {
        .none => {},
        else => switch (reg.class()) {
            .general_purpose, .gphi => table[@backingInt(reg)] = @as(u16, 1) << @intCast(reg.to64().id()),
            else => {},
        },
    };
    break :table table;
};

pub fn isGp(reg: Register) bool {
    return gp_bits[@backingInt(reg)] != 0;
}

/// ah to bh are parts of rax to rbx.
pub fn gpId(reg: Register) u4 {
    return @intCast(reg.to64().id());
}

pub fn bit(reg: Register) u16 {
    return @as(u16, 1) << gpId(reg);
}

const Slice = std.MultiArrayList(Mir.Inst).Slice;

const abi = @import("abi.zig");
const Air = @import("../../Air.zig");
const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const bits = @import("bits.zig");
const Copies = @import("Copies.zig");
const DeadMoves = @import("DeadMoves.zig");
const InternPool = @import("../../InternPool.zig");
const isJump = @import("Jumps.zig").isJump;
const Mir = @import("Mir.zig");
const Register = bits.Register;
const RegistersCheck = @import("RegistersCheck.zig");
const SlotCheck = @import("SlotCheck.zig");
const SlotCopies = @import("SlotCopies.zig");
const SlotRegisters = @import("SlotRegisters.zig");
const std = @import("std");
const Zcu = @import("../../Zcu.zig");
