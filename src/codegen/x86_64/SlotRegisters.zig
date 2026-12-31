//! Gives stack slots registers that are free for as long as the slot is needed, on finished MIR.
//!
//! Code generation chooses registers without knowing what comes later, so it often spills a value although some other
//! register is never used until the value is needed again. Behind that point, this knows the whole function.
//!
//! A cell is the bytes of a slot that some instructions access, always at the same place. It moves to a register if
//! every access has a form with a register instead, and one register is free everywhere the cell has a value that is
//! still needed. That is the simple case of what `RAGreedy::selectOrSplit` of LLVM does: a value gets one register for
//! all of its life or none, nothing is split or evicted. The cells with the most uses in the deepest loops choose first.
//!
//! A cell that lives across a call needs a register that the call preserves. If the function does not save one of them
//! yet, it does so for a cell with enough uses, which is what `RAGreedy::tryAssignCSRFirstTime` of LLVM decides by the
//! frequency of the blocks. A variable that has to survive a second return from a call has to be volatile, as in C.
//! Functions with volatile accesses of slots never come here, see `Slots.isSupported`.
//!
//! Integers only go to general purpose registers and floats only to vector registers, because the way between the two
//! takes longer than a store and a load.
//!
//! `DeadMoves.zig` calls `step` for each instruction while it finds out which registers are needed, from the last one
//! to the first. `RegistersCheck.zig` proves the result with an implementation of its own.

const SlotRegisters = @This();

slots: *Slots,
infos: []DeadMoves.Info,
dead: *const DeadMoves,
cells: std.ArrayList(Cell) = .empty,
/// What is needed from each label on.
labels: []Live = &.{},
/// What is needed behind the current instruction.
live: Live = .{},
/// The registers that something used since `live.cells` changed.
busy: u16 = 0,
busy_vectors: u16 = 0,
loops: Loops = .{},
is_first_walk: bool = true,
has_vectors: bool = false,
/// The vector registers with the result of the function.
returned_vectors: u16,
/// The registers that the function saves at its start.
saved: u16,

/// More take a wider mask. The ones with the most uses count.
const max_cells = 64;
/// A cell with more uses gets a register that the function has to save for it. The push and the pop are two accesses
/// too. The rest makes up for uses on paths that rarely run, as nothing here knows how often a branch is taken.
const max_unsaved_weight = 4;
/// More places in one slot are left alone, because each access looks for its place.
const max_places = 32;

const Live = struct {
    cells: u64 = 0,
    vectors: u16 = 0,
    loop: Loops.Label = .{},
};

/// Finds out how many loops an instruction is in, from the last one to the first. A path that leaves a loop without
/// coming back is not a part of it, even if its code is between that of the loop.
const Loops = struct {
    /// The loops around the current instruction.
    depth: u8 = 0,
    /// Those whose start the walk did not reach yet.
    open: u8 = 0,
    /// Whether a panic follows on the current instruction in any case.
    is_cold: bool = false,

    const Label = struct {
        /// That of the code which leads here.
        depth: u8 = 0,
        /// If this is the start of a loop that the walk is in, its number from the outside. Otherwise 0.
        level: u8 = 0,
    };

    fn end(loops: *Loops, is_cold: bool) void {
        loops.depth = 0;
        loops.is_cold = is_cold;
    }

    fn jump(loops: *Loops, target: *Label, is_back: bool) void {
        loops.is_cold = false;
        if (is_back and target.level == 0 and loops.open < std.math.maxInt(u8)) {
            loops.open += 1;
            target.level = loops.open;
        }
        loops.depth = @max(loops.depth, target.level, target.depth);
    }

    /// All targets that come before the jump belong to one loop, which starts at the first one.
    fn jumpTable(loops: *Loops, labels: []Live, index: Mir.Inst.Index, targets: []const Mir.Inst.Index) void {
        loops.end(false);
        const first = std.mem.min(Mir.Inst.Index, targets);
        if (first <= index) loops.jump(&labels[first].loop, true);
        for (targets) |target| loops.jump(&labels[target].loop, false);
    }

    fn label(loops: *Loops, at: *Label) void {
        loops.is_cold = false;
        if (at.level > 0) {
            loops.depth = at.level - 1;
            loops.open -= 1;
            at.level = 0;
        }
        at.depth = loops.depth;
    }

    /// How often the current instruction runs, if each loop runs 8 times. `BlockFrequencyInfo` of LLVM takes 32 for
    /// a loop that it knows nothing about.
    fn weight(loops: *const Loops) u32 {
        return if (loops.is_cold) 0 else @as(u32, 1) << 3 * @as(u5, @min(loops.depth, 4));
    }
};

pub const Use = packed struct(u8) {
    /// The number of the cell, or `none`.
    cell: u6 = 0,
    reads: bool = false,
    writes: bool = false,

    pub const none: Use = .{};

    fn isNone(use: Use) bool {
        return !use.reads and !use.writes;
    }
};

const Cell = struct {
    frame: u32,
    off: i32,
    size: u8,
    /// The kinds of registers that all accesses have a form for, and later the one that it can get.
    general: bool = true,
    vector: bool = true,
    vector_uses: u32 = 0,
    /// Some load clears the bytes above the lowest 4 of a vector register.
    inserts: bool = false,
    max_read: u8 = 0,
    min_write: u8 = std.math.maxInt(u8),
    /// Uses by loop depth.
    weight: u32 = 0,
    /// The registers that are used while the cell has a value.
    busy: u16 = 0,
    busy_vectors: u16 = 0,
    /// Cells that have a value at the same time. Only one of both has to know the other one.
    overlaps: u64 = 0,
    /// The next cell in the same slot.
    next: u32 = none,
    reg: Register = .none,

    const none = std.math.maxInt(u32);

    /// Chooses the kind of register that most of the instructions have anyway.
    fn chooseKind(cell: *Cell, target: Target) void {
        const is_vector = cell.vector and (!cell.general or cell.vector_uses * 2 > cell.weight);
        cell.general = !is_vector and cell.allows(.general_purpose, target);
        cell.vector = is_vector and cell.allows(.sse, target);
    }

    /// Whether the CPU has all instructions that a register of this kind needs.
    fn allows(cell: *const Cell, class: Register.Class, target: Target) bool {
        return switch (class) {
            // The moves between both kinds came with SSE2.
            .general_purpose => cell.general and (cell.vector_uses == 0 or target.has_sse2),
            .sse => cell.vector and target.has_sse2 and (!cell.inserts or target.has_insertps),
            else => unreachable,
        };
    }

    /// Adds what an instruction needs.
    fn addForm(cell: *Cell, form: Form, size: u8) void {
        cell.general = cell.general and form.general;
        cell.vector = cell.vector and form.vector;
        if (form.use.reads) cell.max_read = @max(cell.max_read, size);
        if (form.use.writes) cell.min_write = @min(cell.min_write, size);
        cell.weight +|= 1;
        cell.vector_uses += @intFromBool(form.is_vector);
        cell.inserts = cell.inserts or form.inserts;
    }

    fn isMovable(cell: *const Cell) bool {
        // A narrow write leaves the bytes above it as they were, and a wide read would need them.
        return (cell.general or cell.vector) and cell.max_read > 0 and cell.max_read <= cell.min_write and
            cell.min_write != std.math.maxInt(u8);
    }
};

pub fn deinit(pass: *SlotRegisters) void {
    const gpa = pass.slots.gpa;
    pass.cells.deinit(gpa);
    gpa.free(pass.labels);
}

/// Finds the cells. Returns whether there are any.
pub fn init(pass: *SlotRegisters, frames_len: usize, target: Target) Allocator.Error!bool {
    const slots = pass.slots;
    const gpa = slots.gpa;
    const firsts = try gpa.alloc(u32, frames_len);
    defer gpa.free(firsts);
    @memset(firsts, Cell.none);
    for (slots.accesses.items) |*direct| {
        direct.cell = Cell.none;
        const access = direct.access;
        // The caller can see the named ones.
        if (access.frame < bits.FrameIndex.named_count or slots.excluded.isSet(access.frame)) continue;
        if (access.size == 0) {
            pass.exclude(firsts[access.frame]);
            // Later accesses find this one, which is at no real place.
            try pass.cells.append(gpa, .{ .frame = access.frame, .off = std.math.minInt(i32), .size = 0, .general = false, .vector = false, .next = firsts[access.frame] });
            firsts[access.frame] = @intCast(pass.cells.items.len - 1);
            continue;
        }
        const size: u8 = @intCast(access.size);
        const cell = try pass.cellAt(firsts, access.frame, access.off, size) orelse continue;
        if (!cell.general and !cell.vector) continue;
        direct.cell = @intCast(cell - pass.cells.items.ptr);
        const index = direct.index;
        const form = formOf(slots.tags[index], slots.ops[index], slots.datas[index], size);
        direct.use = form.use;
        cell.addForm(form, size);
    }
    for (pass.cells.items) |*cell| cell.chooseKind(target);
    try pass.choose();
    if (pass.cells.items.len == 0) return false;

    pass.labels = try gpa.alloc(Live, slots.tags.len + 1);
    @memset(pass.labels, .{});
    for (slots.accesses.items) |*direct| if (direct.cell != Cell.none) {
        direct.use.cell = @intCast(direct.cell);
        pass.infos[direct.index].use = direct.use;
    };
    return true;
}

fn exclude(pass: *SlotRegisters, first: u32) void {
    var next = first;
    while (next != Cell.none) : (next = pass.cells.items[next].next) {
        pass.cells.items[next].general = false;
        pass.cells.items[next].vector = false;
    }
}

/// Finds or makes the cell at this place. Those that share bytes with another one are not movable.
fn cellAt(pass: *SlotRegisters, firsts: []u32, frame: u32, off: i32, size: u8) Allocator.Error!?*Cell {
    var is_shared = false;
    var places: u32 = 0;
    var next = firsts[frame];
    var found: ?u32 = null;
    while (next != Cell.none) : (next = pass.cells.items[next].next) {
        const other = &pass.cells.items[next];
        places += 1;
        if (other.off == std.math.minInt(i32)) return null;
        if (other.off == off) {
            found = next;
            if (size <= other.size) return other;
        }
    }
    if (found) |same| {
        // It is larger now, and can reach others.
        pass.cells.items[same].size = size;
    } else if (places >= max_places) {
        pass.exclude(firsts[frame]);
        return null;
    }
    next = firsts[frame];
    while (next != Cell.none) : (next = pass.cells.items[next].next) {
        const other = &pass.cells.items[next];
        if (next == found or other.off >= @as(i64, off) + size or off >= @as(i64, other.off) + other.size) continue;
        is_shared = true;
        other.general = false;
        other.vector = false;
    }
    if (found == null) {
        try pass.cells.append(pass.slots.gpa, .{ .frame = frame, .off = off, .size = size, .next = firsts[frame] });
        found = @intCast(pass.cells.items.len - 1);
        firsts[frame] = found.?;
    }
    const cell = &pass.cells.items[found.?];
    if (is_shared) {
        cell.general = false;
        cell.vector = false;
    }
    return cell;
}

/// Leaves only the movable cells, at most `max_cells`, and gives them new numbers.
fn choose(pass: *SlotRegisters) Allocator.Error!void {
    const gpa = pass.slots.gpa;
    const cells = pass.cells.items;
    var count: usize = 0;
    for (cells) |*cell| count += @intFromBool(cell.isMovable());
    if (count > max_cells) {
        for (cells) |*cell| cell.weight = 0;
        try pass.weigh();
        const weights = try gpa.alloc(u32, count);
        defer gpa.free(weights);
        keepHeaviest(cells, weights);
    }
    var len: u32 = 0;
    // `next` is not needed any more, and holds the new number now.
    for (cells) |*cell| {
        const is_movable = cell.isMovable();
        cell.next = if (is_movable) len else Cell.none;
        len += @intFromBool(is_movable);
    }
    for (pass.slots.accesses.items) |*direct| if (direct.cell != Cell.none) {
        direct.cell = cells[direct.cell].next;
    };
    len = 0;
    for (cells) |cell| if (cell.next != Cell.none) {
        cells[len] = cell;
        cells[len].weight = 0;
        if (cell.vector) pass.has_vectors = true;
        len += 1;
    };
    pass.cells.shrinkRetainingCapacity(len);
}

/// Leaves `max_cells` of the movable cells. `weights` is only memory, with one for each of them.
fn keepHeaviest(cells: []Cell, weights: []u32) void {
    var len: usize = 0;
    for (cells) |*cell| if (cell.isMovable()) {
        weights[len] = cell.weight;
        len += 1;
    };
    std.mem.sortUnstable(u32, weights, {}, std.sort.desc(u32));
    const limit = weights[max_cells - 1];
    // The first ones of those at the limit take what is left.
    var left: usize = max_cells;
    for (weights[0..max_cells]) |weight| left -= @intFromBool(weight > limit);
    for (cells) |*cell| if (cell.isMovable() and cell.weight <= limit) {
        if (cell.weight == limit and left > 0) {
            left -= 1;
            continue;
        }
        cell.general = false;
        cell.vector = false;
    };
}

/// Counts the uses, for functions with too many cells. Later, `step` does that on the way.
fn weigh(pass: *SlotRegisters) Allocator.Error!void {
    const slots = pass.slots;
    const labels = try slots.gpa.alloc(Live, slots.tags.len + 1);
    defer slots.gpa.free(labels);
    @memset(labels, .{});
    var loops: Loops = .{};
    var next = slots.accesses.items.len;
    var index = slots.tags.len;
    while (index > 0) {
        index -= 1;
        const tag = slots.tags[index];
        const op = slots.ops[index];
        switch (tag) {
            .ret, .ud => loops.end(false),
            .call => if (pass.infos[index].ends) loops.end(true),
            .j => if (op != .inst) {
                const targets = pass.dead.targetsOf(@intCast(index));
                if (targets.len == 0) loops.end(false) else loops.jumpTable(labels, @intCast(index), targets);
            } else if (slots.datas[index].inst.fixes == ._mp) loops.end(false),
            else => {},
        }
        if (isJump(tag, op)) {
            const target = slots.datas[index].inst.inst;
            loops.jump(&labels[target].loop, target <= index);
        }
        if (next > 0 and slots.accesses.items[next - 1].index == index) {
            next -= 1;
            const cell = slots.accesses.items[next].cell;
            if (cell != Cell.none) pass.cells.items[cell].weight +|= loops.weight();
        }
        if (slots.labels[index] != Slots.no_label) loops.label(&labels[index].loop);
    }
}

/// The walk starts again at the end of the function.
pub fn restart(pass: *SlotRegisters) void {
    pass.live = .{ .vectors = std.math.maxInt(u16) };
    pass.busy = 0;
    pass.busy_vectors = 0;
    pass.loops = .{};
}

fn setCells(pass: *SlotRegisters, cells: u64) void {
    const old = pass.live.cells;
    if (cells == old) return;
    var it: Bits = .{ .mask = old };
    while (it.next()) |id| {
        const cell = &pass.cells.items[id];
        cell.busy |= pass.busy;
        cell.busy_vectors |= pass.busy_vectors;
    }
    pass.busy = 0;
    pass.busy_vectors = 0;
    it.mask = cells & ~old;
    while (it.next()) |id| pass.cells.items[id].overlaps |= cells;
    pass.live.cells = cells;
}

const Bits = struct {
    mask: u64,

    fn next(it: *Bits) ?u6 {
        if (it.mask == 0) return null;
        const id: u6 = @intCast(@ctz(it.mask));
        it.mask &= it.mask - 1;
        return id;
    }
};

/// Goes over an instruction backwards. `live` are the registers that are needed behind it.
///
/// Whatever else is needed at the same time as a cell was there when the cell got its value, or got its own value
/// while the cell had one. So the registers that are needed only count where something writes the cell.
pub fn step(pass: *SlotRegisters, index: Mir.Inst.Index, info: *const DeadMoves.Info, live: DeadMoves.Set) void {
    const use = info.use;
    if (use.isNone()) {
        if (pass.live.cells != 0) pass.busy |= writtenBy(info);
        if (pass.has_vectors) pass.stepVectors(index, info);
        return;
    }
    const bit = @as(u64, 1) << use.cell;
    if (use.writes) {
        // Without a read behind it, this still changes the register.
        pass.setCells(pass.live.cells | bit);
        // A return needs those that a call preserves. If the function does not save one, nothing in it uses it, and it
        // is free as soon as the function does.
        pass.busy |= live.regs() & ~(preserved & ~pass.saved);
        pass.busy_vectors |= pass.live.vectors;
    }
    if (pass.live.cells != 0) pass.busy |= writtenBy(info);
    if (pass.has_vectors) pass.stepVectors(index, info);
    pass.setCells(if (use.reads) pass.live.cells | bit else pass.live.cells & ~bit);
    if (pass.is_first_walk) pass.cells.items[use.cell].weight +|= pass.loops.weight();
}

fn writtenBy(info: *const DeadMoves.Info) u16 {
    return switch (info.effect) {
        .none, .first, .first_ax_dx, .both, .end => info.changed | info.writes.regs(),
        .call => info.writes.regs(),
        .unknown => std.math.maxInt(u16),
    };
}

fn stepVectors(pass: *SlotRegisters, index: Mir.Inst.Index, info: *const DeadMoves.Info) void {
    const slots = pass.slots;
    var written: u16 = 0;
    switch (info.effect) {
        .none, .first, .first_ax_dx, .both => {
            const vectors: Vectors = .init(slots.tags[index], slots.ops[index], slots.datas[index]);
            written = vectors.writes;
            pass.live.vectors = pass.live.vectors & ~vectors.overwrites | vectors.reads;
        },
        .end => if (slots.tags[index] == .ret) {
            pass.live.vectors = pass.returned_vectors;
        },
        .call, .unknown => {
            written = std.math.maxInt(u16);
            pass.live.vectors = if (info.effect == .call) argument_vectors else written;
        },
    }
    if (pass.live.cells != 0) pass.busy_vectors |= written;
}

/// Nothing gets behind the instruction, or only a panic. Goes before `step`, like the other two.
pub fn end(pass: *SlotRegisters, is_cold: bool) void {
    pass.live.vectors = 0;
    pass.setCells(0);
    pass.loops.end(is_cold);
}

/// The instruction can go to the label as well.
pub fn jump(pass: *SlotRegisters, index: Mir.Inst.Index, target: Mir.Inst.Index) void {
    const known = &pass.labels[target];
    pass.live.vectors |= known.vectors;
    pass.setCells(pass.live.cells | known.cells);
    pass.loops.jump(&known.loop, target <= index);
}

/// The instruction goes to one of the labels.
pub fn jumpTable(pass: *SlotRegisters, index: Mir.Inst.Index, targets: []const Mir.Inst.Index) void {
    var cells: u64 = 0;
    pass.live.vectors = 0;
    for (targets) |target| {
        cells |= pass.labels[target].cells;
        pass.live.vectors |= pass.labels[target].vectors;
    }
    pass.setCells(cells);
    if (targets.len == 0) pass.loops.end(false) else pass.loops.jumpTable(pass.labels, index, targets);
}

/// Goes over a label. Returns whether a jump behind it needs to know more than it did.
pub fn label(pass: *SlotRegisters, index: Mir.Inst.Index) bool {
    const known = &pass.labels[index];
    const is_new = pass.live.cells & ~known.cells != 0 or pass.live.vectors & ~known.vectors != 0;
    pass.loops.label(&known.loop);
    known.vectors |= pass.live.vectors;
    pass.live.vectors = known.vectors;
    const cells = known.cells | pass.live.cells;
    known.cells = cells;
    pass.setCells(cells);
    return is_new;
}

/// Moves the cells.
pub fn apply(pass: *SlotRegisters, dead: *DeadMoves, target: Target, interface_frame: ?DeadMoves.Interface.Frame) bool {
    // For the cells that are needed at the start of the function.
    pass.setCells(0);
    const cells = pass.cells.items;
    // These cost nothing.
    var usable: u16 = pass.saved;
    for (abi.getCallerPreservedRegs(.auto)) |reg| usable |= DeadMoves.bitOf(reg);
    usable &= ~(Slots.bit(.rsp) | Slots.bit(.rbp) | dead.kept.regs());
    const frame: ?Frame = if (interface_frame) |frame| .find(pass.slots, frame) else null;
    const unsaved: u16 = if (frame != null) preserved & ~(pass.saved | dead.kept.regs()) else 0;
    var added: u16 = 0;

    var order: [max_cells]u8 = undefined;
    for (order[0..cells.len], 0..) |*id, i| id.* = @intCast(i);
    std.mem.sort(u8, order[0..cells.len], cells, struct {
        fn isHeavier(all: []const Cell, a: u8, b: u8) bool {
            return all[a].weight > all[b].weight;
        }
    }.isHeavier);
    var moved: u64 = 0;
    for (order[0..cells.len]) |id| {
        const cell = &cells[id];
        const is_vector = cell.vector;
        var free = if (is_vector) ~cell.busy_vectors else ~cell.busy &
            (usable | if (cell.weight > max_unsaved_weight) unsaved else added);
        var it: Bits = .{ .mask = moved };
        while (it.next()) |other_id| {
            const other = &cells[other_id];
            const same_time = cell.overlaps & @as(u64, 1) << other_id != 0 or other.overlaps & @as(u64, 1) << @intCast(id) != 0;
            if (same_time and other.reg.isClass(.sse) == is_vector) free &= ~(@as(u16, 1) << @intCast(other.reg.enc()));
        }
        cell.reg = if (is_vector) reg: {
            if (free == 0) continue;
            break :reg @fromBackingInt(@intCast(@backingInt(Register.xmm0) + @as(u16, @ctz(free))));
        } else reg: {
            const without_cost = free & (usable | added);
            if (without_cost != 0) free = without_cost;
            for (preference) |reg| {
                if (free & Slots.bit(reg) != 0) break :reg reg;
            }
            continue;
        };
        if (!is_vector) added |= Slots.bit(cell.reg) & unsaved;
        moved |= @as(u64, 1) << @intCast(id);
    }
    if (moved == 0) return false;
    if (added != 0) for (pass.infos) |*info| {
        // Until now, the return needed them everywhere.
        info.live = info.live.without(.whole(added));
        // Nothing in the function used them, so an instruction that could read any register does not read these. A loop
        // around it would need more in the end than its label says.
        if (info.effect == .unknown) info.reads = info.reads.without(.whole(added));
    };

    const slots = pass.slots;
    var len: usize = 0;
    for (slots.accesses.items) |direct| {
        const index = direct.index;
        if (direct.cell == Cell.none or moved & @as(u64, 1) << @intCast(direct.cell) == 0) {
            slots.accesses.items[len] = direct;
            len += 1;
            continue;
        }
        rewrite(slots, index, cells[direct.cell].reg, @intCast(direct.access.size), target.has_avx);
        // This can be a label too, and what is needed there stays the same.
        pass.infos[index] = .{ .live = pass.infos[index].live };
        dead.addAgain(index, Slots.effectOf(slots.tags[index], slots.ops[index], slots.datas[index]));
    }
    slots.accesses.shrinkRetainingCapacity(len);
    if (added != 0) frame.?.save(pass, dead, added);
    for (pass.labels, pass.infos) |known, *info| {
        var it: Bits = .{ .mask = known.cells & moved };
        while (it.next()) |id| {
            const cell = &cells[id];
            if (!cell.general) continue;
            // Not more than that. A write does not have to change the bytes above, and they would be needed before it.
            info.live = info.live.merge(.of(cell.reg.toBitSize(8 * @as(u64, cell.max_read))));
        }
    }
    return true;
}

/// The general purpose registers that a call of a function with our own convention preserves.
const preserved = regs: {
    var regs: u16 = 0;
    for (abi.getCalleePreservedRegs(.auto)) |reg| {
        if (reg.isClass(.general_purpose)) regs |= DeadMoves.bitOf(reg);
    }
    break :regs regs;
};

/// Where `DeadMoves.Interface.Frame.restore` has the offset from rbp.
pub const restore_offset = std.meta.fieldIndex(Mir.Memory, "off").?;

/// The start and the end of the function, where it saves registers and restores them. Slots have an address from rsp
/// and arguments one from rbp, so more pushes between the two move neither.
const Frame = struct {
    interface: DeadMoves.Interface.Frame,
    push: Mir.Inst.Index,
    /// `null` if the function never returns.
    pop: ?Mir.Inst.Index,

    /// A frame of more than a page touches each of its pages, which this does not change.
    const max_size = 4096;

    /// `CodeGen.gen` makes this one and an instruction for more alignment behind the pushes, and then this.
    fn alignOf(push: Mir.Inst.Index) Mir.Inst.Index {
        return push + 1;
    }

    fn allocOf(push: Mir.Inst.Index) Mir.Inst.Index {
        return push + 3;
    }

    /// `null` if this knows too little about the frame to change it.
    fn find(slots: *const Slots, interface: DeadMoves.Interface.Frame) ?Frame {
        const push = slots.findPushes() orelse return null;
        const alloc = allocOf(push);
        const size: u32 = switch (slots.ops[alloc]) {
            .pseudo_dead_none => 0,
            .ri_s => slots.datas[alloc].ri.i,
            else => return null,
        };
        if (size + interface.alignment > max_size) return null;
        const pop = std.mem.findScalarLast(Mir.Inst.Ops, slots.ops, .pseudo_pop_reg_list);
        return .{ .interface = interface, .push = push, .pop = if (pop) |index| @intCast(index) else null };
    }

    fn save(frame: Frame, pass: *SlotRegisters, dead: *DeadMoves, added: u16) void {
        const slots = pass.slots;
        const all = abi.getCalleePreservedRegs(.auto);
        var list = slots.datas[frame.push].reg_list;
        for (all) |reg| if (added & DeadMoves.bitOf(reg) != 0) list.push(all, reg);
        slots.datas[frame.push].reg_list = list;

        const alloc = allocOf(frame.push);
        const is_aligned = slots.ops[alignOf(frame.push)] != .pseudo_dead_none;
        if (!is_aligned) {
            const pushed = 8 * @as(u32, @popCount(added));
            const padding = std.mem.alignForward(u32, pushed, frame.interface.alignment) - pushed;
            const size = if (slots.ops[alloc] == .pseudo_dead_none) 0 else slots.datas[alloc].ri.i;
            if (padding > 0) frame.replace(pass, dead, alloc, .{
                .tag = .sub,
                .ops = .ri_s,
                .data = .{ .ri = .{ .r1 = .rsp, .i = size + padding } },
            });
        }
        const pop = frame.pop orelse return;
        frame.replace(pass, dead, pop, .{ .tag = .pseudo, .ops = .pseudo_pop_reg_list, .data = .{ .reg_list = list } });
        if (!is_aligned and slots.ops[alloc] == .pseudo_dead_none) return;
        slots.extra[frame.interface.restore + restore_offset] = @bitCast(-8 * @as(i32, @intCast(list.count())));
        // `CodeGen.gen` has a place for this in front of the pops.
        assert(switch (slots.ops[pop - 1]) {
            .pseudo_dead_none => true,
            .rr => slots.datas[pop - 1].rr.r1 == .rsp,
            .rm => slots.datas[pop - 1].rx.r1 == .rsp,
            else => false,
        });
        frame.replace(pass, dead, pop - 1, .{
            .tag = .lea,
            .ops = .rm,
            .data = .{ .rx = .{ .r1 = .rsp, .payload = frame.interface.restore } },
        });
    }

    fn replace(_: Frame, pass: *SlotRegisters, dead: *DeadMoves, index: Mir.Inst.Index, inst: Mir.Inst) void {
        pass.slots.tags[index] = inst.tag;
        pass.slots.ops[index] = inst.ops;
        pass.slots.datas[index] = inst.data;
        pass.infos[index] = .{ .live = pass.infos[index].live };
        dead.addAgain(index, Slots.effectOf(inst.tag, inst.ops, inst.data));
    }
};

pub const Target = struct {
    has_avx: bool,
    has_insertps: bool,
    has_sse2: bool,

    pub fn init(target: *const std.Target) Target {
        return .{
            .has_avx = target.cpu.has(.x86, .avx),
            .has_insertps = target.cpu.has(.x86, .sse4_1),
            .has_sse2 = target.cpu.has(.x86, .sse2),
        };
    }
};

/// Those with short instructions first, and those that calls and divisions need last.
const preference = [_]Register{ .rcx, .rsi, .rdi, .rbx, .r8, .r9, .r10, .rdx, .rax, .r11, .r12, .r13, .r14, .r15 };

/// xmm0 to xmm7. Calls can read these in all conventions, whatever they really have as arguments.
const argument_vectors: u16 = 0xff;

const Form = struct {
    use: Use,
    /// The other operand is a vector register.
    is_vector: bool = false,
    /// There is such an instruction with a general purpose register instead of the slot.
    general: bool = false,
    vector: bool = false,
    /// See `Cell.inserts`.
    inserts: bool = false,

    const load: Use = .{ .reads = true };
    const store: Use = .{ .writes = true };
    const change: Use = .{ .reads = true, .writes = true };
    const none: Form = .{ .use = Form.load };
};

/// How an instruction uses `size` bytes of a slot.
fn formOf(tag: Mir.Inst.Tag, op: Mir.Inst.Ops, data: Mir.Inst.Data, size: u8) Form {
    const first: Register, const fixes: Mir.Inst.Fixes = switch (op) {
        .rm, .mr, .rmi_s, .rmi_u => .{ data.rx.r1, data.rx.fixes },
        .rrm => .{ data.rrx.r1, data.rrx.fixes },
        .m, .mi_s, .mi_u => .{ .none, data.x.fixes },
        else => return .none,
    };
    if (first != .none) switch (first.class()) {
        .sse => {
            var form = vectorFormOf(tag, op, fixes, first, size);
            form.is_vector = true;
            form.inserts = tag == .mov and op == .rm and size == 4;
            return form;
        },
        .general_purpose => {},
        else => return .none,
    };
    if (size > 8) return .none;
    const load: Form = .{ .use = Form.load, .general = true };
    const change: Form = .{ .use = Form.change, .general = true };
    const is_store = op == .mr or op == .mi_s or op == .mi_u;
    switch (tag) {
        .mov => {
            if (fixes != ._ or first != .none and Slots.byteSize(first.size()) != size) return .none;
            return .{ .use = if (is_store) Form.store else Form.load, .general = true, .vector = first != .none and size >= 4 };
        },
        .set => return if (op == .m) .{ .use = Form.store, .general = true } else .none,
        .cmp, .@"test" => return if (fixes == ._ and (is_store or op == .rm)) load else .none,
        .movzx => return if (op == .rm and fixes == ._) load else .none,
        .movsx => return if (op == .rm and (fixes == ._ or fixes == ._d)) load else .none,
        .cmov, .popcnt, .lzcnt, .tzcnt => return if (op == .rm) load else .none,
        .cvttss2si, .cvttsd2si, .cvtss2si, .cvtsd2si => return if (op == .rm) .{ .use = Form.load, .vector = true } else .none,
        .mul => switch (op) {
            .rm, .rmi_s, .rmi_u => return if (fixes == .i_) load else .none,
            .m => return if (size >= 4 and (fixes == ._ or fixes == .i_)) load else .none,
            else => return .none,
        },
        .div => return if (op == .m and size >= 4 and (fixes == ._ or fixes == .i_)) load else .none,
        .add, .sub, .adc, .sbb, .@"and", .@"or", .xor => {
            if (fixes != ._) return .none;
            return if (op == .rm) load else if (is_store) change else .none;
        },
        .neg, .not => return if (op == .m and fixes == ._) change else .none,
        .sh, .sa, .ro => return if (is_store or op == .m) change else .none,
        else => return .none,
    }
}

fn vectorFormOf(tag: Mir.Inst.Tag, op: Mir.Inst.Ops, fixes: Mir.Inst.Fixes, first: Register, size: u8) Form {
    if (Slots.byteSize(first.size()) > 16) return .none;
    const load: Form = .{ .use = Form.load, .vector = true };
    const is_scalar = switch (fixes) {
        ._ss, .v_ss => size == 4,
        ._sd, .v_sd => size == 8,
        else => false,
    };
    if (op == .mr or op == .rm) {
        const use: Use = if (op == .mr) Form.store else Form.load;
        switch (tag) {
            .mov => return switch (fixes) {
                ._ss, .v_ss, ._sd, .v_sd => if (is_scalar) .{ .use = use, .general = true, .vector = true } else .none,
                ._d, .v_d => if (size == 4) .{ .use = use, .general = true, .vector = true } else .none,
                ._q, .v_q => if (size == 8) .{ .use = use, .general = true, .vector = true } else .none,
                else => .none,
            },
            .mova, .movu => return if (size == 16) .{ .use = use, .vector = true } else .none,
            else => if (op == .mr) return .none,
        }
    }
    return switch (tag) {
        .cvtsi2 => if (size == 4 or size == 8) .{ .use = Form.load, .general = true } else .none,
        .add, .sub, .mul, .div, .sqrt, .max, .min, .comi, .ucomi => if (is_scalar or size == 16) load else .none,
        .cvtss2, .cvtsd2 => if (size == 4 or size == 8) load else .none,
        .xor, .@"and", .@"or", .andn => if (size == 16) load else .none,
        else => .none,
    };
}

/// Lets an instruction use `reg` instead of the slot, with exactly the same result.
fn rewrite(slots: *Slots, index: Mir.Inst.Index, reg64: Register, size: u8, has_avx: bool) void {
    const tag = &slots.tags[index];
    const op = &slots.ops[index];
    const datas = &slots.datas[index];
    // A copy, because the new data must not overlap what it is made from.
    const data = datas.*;
    const is_vector = reg64.isClass(.sse);
    const reg = if (is_vector) reg64 else reg64.toBitSize(8 * @as(u64, size));
    if (tag.* == .mova or tag.* == .movu or tag.* == .mov and (op.* == .rm or op.* == .mr)) {
        const first = data.rx.r1;
        const is_load = op.* == .rm;
        const other = if (first.isClass(.sse)) first.to128() else first;
        const dest = if (is_load) other else reg;
        const source = if (is_load) reg else other;
        // Other loads clear the bytes above.
        if (dest.enc() == source.enc() and is_vector == first.isClass(.sse) and (!is_load or size == 8 and !is_vector))
            return slots.kill(index);
        const use_vex = switch (data.rx.fixes) {
            ._ => has_avx,
            else => vex_fixes[@backingInt(data.rx.fixes)],
        };
        op.* = .rr;
        if (!is_vector and !first.isClass(.sse)) {
            datas.* = .{ .rr = .{ .r1 = dest, .r2 = source } };
            if (!is_load and size < 4) {
                // Writing only some bytes would wait for the others.
                tag.* = .movzx;
                datas.rr.r1 = dest.to32();
            }
        } else if (is_vector != first.isClass(.sse) or is_load and size == 8) {
            datas.* = .{ .rr = .{ .fixes = if (size == 4) (if (use_vex) .v_d else ._d) else (if (use_vex) .v_q else ._q), .r1 = dest, .r2 = source } };
        } else if (is_load and size == 4) {
            // Zeros above the lowest 4 bytes, as the load had them.
            tag.* = .insert;
            op.* = if (use_vex) .rrri else .rri_u;
            datas.* = if (use_vex)
                .{ .rrri = .{ .fixes = .v_ps, .r1 = dest, .r2 = source, .r3 = source, .i = 0b1110 } }
            else
                .{ .rri = .{ .fixes = ._ps, .r1 = dest, .r2 = source, .i = 0b1110 } };
        } else {
            tag.* = .mova;
            datas.* = .{ .rr = .{ .fixes = if (use_vex) .v_ps else ._ps, .r1 = dest, .r2 = source } };
        }
        return;
    }
    switch (op.*) {
        .rm => {
            op.* = .rr;
            datas.* = .{ .rr = .{ .fixes = data.rx.fixes, .r1 = data.rx.r1, .r2 = reg } };
        },
        .mr => {
            op.* = .rr;
            datas.* = .{ .rr = .{ .fixes = data.rx.fixes, .r1 = reg, .r2 = data.rx.r1 } };
        },
        .rmi_s, .rmi_u => {
            op.* = if (op.* == .rmi_s) .rri_s else .rri_u;
            datas.* = .{ .rri = .{ .fixes = data.rx.fixes, .r1 = data.rx.r1, .r2 = reg, .i = slots.extra[data.rx.payload] } };
        },
        .rrm => {
            op.* = .rrr;
            datas.* = .{ .rrr = .{ .fixes = data.rrx.fixes, .r1 = data.rrx.r1, .r2 = data.rrx.r2, .r3 = reg } };
        },
        .m => {
            op.* = .r;
            datas.* = .{ .r = .{ .fixes = data.x.fixes, .r1 = reg } };
        },
        .mi_s, .mi_u => {
            const imm = slots.extra[data.x.payload];
            op.* = if (op.* == .mi_s) .ri_s else .ri_u;
            datas.* = .{ .ri = .{ .fixes = data.x.fixes, .r1 = if (tag.* == .mov and size < 4) reg.to32() else reg, .i = imm } };
        },
        else => unreachable,
    }
}

/// Whether an instruction with these is one of AVX, by the index of `Mir.Inst.Fixes`.
const vex_fixes = table: {
    const fixes = std.enums.values(Mir.Inst.Fixes);
    var table: [fixes.len]bool = undefined;
    for (fixes) |value| table[@backingInt(value)] = @tagName(value)[0] == 'v';
    break :table table;
};

/// The vector registers that an instruction uses, by their number.
const Vectors = struct {
    reads: u16 = 0,
    writes: u16 = 0,
    /// The old value does not matter for any byte of these.
    overwrites: u16 = 0,
    fn init(tag: Mir.Inst.Tag, op: Mir.Inst.Ops, data: Mir.Inst.Data) Vectors {
        var others: [3]Register = @splat(.none);
        var fixes: Mir.Inst.Fixes = ._;
        const first: Register = switch (op) {
            .r => data.r.r1,
            .rr => first: {
                others[0] = data.rr.r2;
                fixes = data.rr.fixes;
                break :first data.rr.r1;
            },
            .rrr => first: {
                others[0..2].* = .{ data.rrr.r2, data.rrr.r3 };
                fixes = data.rrr.fixes;
                break :first data.rrr.r1;
            },
            .rrrr => first: {
                others = .{ data.rrrr.r2, data.rrrr.r3, data.rrrr.r4 };
                fixes = data.rrrr.fixes;
                break :first data.rrrr.r1;
            },
            .rrri => first: {
                others[0..2].* = .{ data.rrri.r2, data.rrri.r3 };
                fixes = data.rrri.fixes;
                break :first data.rrri.r1;
            },
            .rri_s, .rri_u => first: {
                others[0] = data.rri.r2;
                fixes = data.rri.fixes;
                break :first data.rri.r1;
            },
            .ri_s, .ri_u, .ri_64 => data.ri.r1,
            .rm, .mr, .rmi_s, .rmi_u => first: {
                fixes = data.rx.fixes;
                break :first data.rx.r1;
            },
            .rmr, .rrm, .mrr => first: {
                others[0] = data.rrx.r2;
                fixes = data.rrx.fixes;
                break :first data.rrx.r1;
            },
            .rmi, .mri => data.rix.r1,
            .rrmr => first: {
                others[0..2].* = .{ data.rrrx.r2, data.rrrx.r3 };
                fixes = data.rrrx.fixes;
                break :first data.rrrx.r1;
            },
            .rrmi => first: {
                others[0] = data.rrix.r2;
                fixes = data.rrix.fixes;
                break :first data.rrix.r1;
            },
            else => .none,
        };
        const bit = bitOf(first);
        var vectors: Vectors = .{};
        for (others) |reg| vectors.reads |= bitOf(reg);
        if (Slots.isMemoryFirst(op)) {
            vectors.reads |= bit;
            return vectors;
        }
        vectors.writes = bit;
        const overwrites = switch (op) {
            .rm => switch (tag) {
                .mov, .mova, .movu => true,
                else => false,
            },
            .rr => switch (tag) {
                .mova, .movu => true,
                .mov => switch (fixes) {
                    ._d, ._q, .v_d, .v_q => true,
                    else => false,
                },
                else => false,
            },
            .rrr, .rrm => vex_fixes[@backingInt(fixes)] and switch (tag) {
                .add, .sub, .mul, .div, .sqrt, .max, .min, .xor, .@"and", .@"or", .andn => true,
                else => false,
            },
            else => false,
        };
        // Zero, whatever it was.
        const is_zero = tag == .xor and (op == .rr and first == others[0] or op == .rrr and others[0] == others[1]);
        if (is_zero) vectors.reads = 0;
        if (overwrites or is_zero) vectors.overwrites = bit else vectors.reads |= bit;
        // Without AVX, xmm0 is not in the instruction.
        if (tag == .blendv) vectors.reads |= 1;
        return vectors;
    }

    fn bitOf(reg: Register) u16 {
        if (reg == .none or !reg.isClass(.sse)) return 0;
        return @as(u16, 1) << @intCast(reg.enc());
    }
};

const abi = @import("abi.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const bits = @import("bits.zig");
const DeadMoves = @import("DeadMoves.zig");
const isJump = @import("Jumps.zig").isJump;
const Mir = @import("Mir.zig");
const Register = bits.Register;
const Slots = @import("Slots.zig");
const std = @import("std");

const SlotCheck = @import("SlotCheck.zig");
const Test = SlotCheck.Test;

/// Runs all passes with the checks. Returns how many accesses of slots are left.
fn accessesAfterPass(lines: []const Test.Line, target: Target) !usize {
    const gpa = std.testing.allocator;
    var code: Test = try .init(lines);
    defer code.deinit();
    const calls = try Test.callsOf(lines);
    defer gpa.free(calls);
    for (calls) |*call| call.writes = ~preserved;
    const sizes: [bits.FrameIndex.named_count + 2]u31 = @splat(64);
    const insts = code.insts.slice();
    const interface: DeadMoves.Interface = .{ .calls = calls, .ret = DeadMoves.bitOf(.rax), .ret_vectors = 1, .cc = .auto };
    try Slots.runVerified(gpa, undefined, insts, code.extra.items, &.{}, &sizes, interface, target, &@import("encoder.zig").test_target);
    var left: usize = 0;
    for (insts.items(.ops), insts.items(.data)) |op, data| {
        const payload = Slots.memoryPayload(op, data) orelse continue;
        left += @intFromBool(Slots.memory(code.extra.items, payload).info.base == .frame);
    }
    return left;
}

test "slots move to free registers" {
    const cell = Test.qword(.{ .frame = Test.slot }, 0);
    const half = Test.at(.{ .frame = Test.slot }, 4, .dword);
    const low = Test.at(.{ .frame = Test.slot }, 0, .byte);
    const single = Test.at(.{ .frame = Test.slot }, 0, .dword);
    const whole = Test.at(.{ .frame = Test.slot }, 0, .xword);
    const sse2: Target = .{ .has_avx = false, .has_insertps = false, .has_sse2 = true };
    const sse4: Target = .{ .has_avx = false, .has_insertps = true, .has_sse2 = true };
    const all_avx: Target = .{ .has_avx = true, .has_insertps = true, .has_sse2 = true };
    // rdi changes, so nothing has the value at the load but the slot.
    const store: Test.Line = .{ .store = .{ cell, .rdi } };
    const change: Test.Line = .{ .number = .{ .add, .rdi, 1 } };
    const load: Test.Line = .{ .load = .{ .rax, cell } };
    const sum: Test.Line = .{ .two = .{ .add, .rax, .rdi } };
    for ([_]struct { []const u8, usize, Target, []const Test.Line }{
        .{ "a spill", 0, sse2, &.{ store, change, load, sum, .ret } },
        .{ "over a call", 2, sse2, &.{ store, change, .call, load, sum, .ret } },
        .{ "a part of it has another access", 3, sse2, &.{ store, .{ .store = .{ half, .esi } }, change, load, sum, .ret } },
        .{ "a wide load of a narrow store", 3, sse2, &.{ store, change, .{ .store = .{ low, .sil } }, load, sum, .ret } },
        .{ "around a loop", 0, sse2, &.{ .{ .number = .{ .mov, .eax, 0 } }, store, .{ .add_load = .{ .rax, cell } }, .{ .add_store = .{ ._, cell, .rsi } }, .{ .number = .{ .sub, .edi, 1 } }, .{ .jump = .{ ._nz, 2 } }, .ret } },
        // It would be in rcx otherwise.
        .{ "with a value in another register", 0, sse2, &.{ .{ .number = .{ .mov, .ecx, 1 } }, store, change, load, sum, .{ .two = .{ .add, .rax, .rcx } }, .ret } },
        .{ "two at the same time", 0, sse2, &.{ store, .{ .store = .{ Test.qword(.{ .frame = Test.other_slot }, 0), .rsi } }, change, .{ .number = .{ .add, .rsi, 1 } }, load, sum, .{ .two = .{ .add, .rax, .rsi } }, .{ .add_load = .{ .rax, Test.qword(.{ .frame = Test.other_slot }, 0) } }, .ret } },
        .{ "in both ways of a branch", 0, sse2, &.{ store, change, .{ .number = .{ .@"test", .edi, 1 } }, .{ .jump = .{ ._z, 7 } }, .{ .number = .{ .mov, .esi, 5 } }, load, .ret, load, sum, .ret } },
        // Only the jump back shows that it is needed where rcx changes.
        .{ "around a loop that uses another register", 0, sse2, &.{ .{ .number = .{ .mov, .eax, 0 } }, store, .{ .add_load = .{ .rax, cell } }, .{ .store = .{ cell, .rsi } }, .{ .number = .{ .mov, .ecx, 1 } }, .{ .two = .{ .sub, .rdi, .rcx } }, .{ .jump = .{ ._nz, 2 } }, .ret } },
        // The load is the start of the loop, and only what is there needs the new rax.
        .{ "a load at the start of a loop", 0, sse2, &.{ .{ .number = .{ .mov, .eax, 0 } }, store, .{ .load = .{ .rdx, cell } }, .{ .two = .{ .add, .rdx, .rax } }, .{ .store = .{ cell, .rdx } }, .{ .move = .{ .rax, .rsi } }, .{ .number = .{ .sub, .edi, 1 } }, .{ .jump = .{ ._nz, 2 } }, .{ .load = .{ .rax, cell } }, .ret } },
        // The register that the inner loop changes shows only in the third round over the code.
        .{ "around an inner loop", 0, sse2, &.{ .{ .number = .{ .mov, .eax, 0 } }, store, .{ .add_load = .{ .rax, cell } }, .{ .two = .{ .sub, .rsi, .rdi } }, .{ .jump = .{ ._z, 8 } }, .{ .number = .{ .mov, .ecx, 1 } }, .{ .two = .{ .add, .rdi, .rcx } }, .{ .jump = .{ ._mp, 3 } }, .{ .number = .{ .sub, .edi, 1 } }, .{ .jump = .{ ._nz, 2 } }, .ret } },
        .{ "around a loop with a call", 3, sse2, &.{ .{ .number = .{ .mov, .eax, 0 } }, store, .call, .{ .add_load = .{ .rax, cell } }, .{ .add_store = .{ ._, cell, .rsi } }, .{ .jump = .{ ._nz, 2 } }, .ret } },
        // Nothing runs the third one.
        .{ "a debug marker behind a jump", 0, sse2, &.{ store, change, .{ .jump = .{ ._mp, 4 } }, .marker, load, sum, .ret } },
        .{ "an instruction behind a jump", 2, sse2, &.{ store, change, .{ .jump = .{ ._mp, 4 } }, .cpuid, load, sum, .ret } },
        .{ "only one side of a branch stores", 0, sse2, &.{ .{ .jump = .{ ._z, 3 } }, store, change, load, sum, .ret } },
        .{ "4 bytes of a float without a move that clears the others", 2, sse2, &.{ .{ .vector_store = .{ .mov, ._ss, single, .xmm1 } }, .{ .load_fixed = .{ .mov, ._ss, .xmm0, single } }, .ret } },
        .{ "4 bytes of a vector without that move", 2, sse2, &.{ .{ .vector_store = .{ .mova, ._ps, whole, .xmm1 } }, .{ .load_fixed = .{ .mov, ._ss, .xmm0, single } }, .ret } },
        .{ "4 bytes of a vector", 0, sse4, &.{ .{ .vector_store = .{ .mova, ._ps, whole, .xmm1 } }, .{ .load_fixed = .{ .mov, ._ss, .xmm0, single } }, .ret } },
        .{ "4 bytes of a float that no load needs alone", 0, sse2, &.{ .{ .vector_store = .{ .mov, ._ss, single, .xmm1 } }, .{ .load_fixed = .{ .add, ._ss, .xmm0, single } }, .ret } },
        .{ "4 bytes of a float", 0, sse4, &.{ .{ .vector_store = .{ .mov, ._ss, single, .xmm1 } }, .{ .load_fixed = .{ .mov, ._ss, .xmm0, single } }, .ret } },
        .{ "8 bytes of a float", 0, sse2, &.{ .{ .vector_store = .{ .mov, ._sd, cell, .xmm1 } }, .{ .load_fixed = .{ .mov, ._sd, .xmm0, cell } }, .ret } },
        .{ "a vector", 0, all_avx, &.{ .{ .vector_store = .{ .mova, .v_ps, whole, .xmm1 } }, .{ .load_fixed = .{ .mova, .v_ps, .xmm0, whole } }, .ret } },
        .{ "4 bytes of a float with AVX", 0, all_avx, &.{ .{ .vector_store = .{ .mov, .v_ss, single, .xmm1 } }, .{ .load_fixed = .{ .mov, .v_ss, .xmm0, single } }, .ret } },
        // It would be in xmm0 otherwise, which the caller reads.
        .{ "with a value in another vector register", 0, sse2, &.{ .{ .vector_store = .{ .mova, ._ps, whole, .xmm1 } }, .{ .vector_two = .{ .mova, ._ps, .xmm1, .xmm2 } }, .{ .load_fixed = .{ .mova, ._ps, .xmm1, whole } }, .ret } },
        // All of these write only their first operand, so the slot can be in a register that they do not name.
        .{ "two floats around multiplications with AVX", 0, all_avx, &.{ .{ .vector_store = .{ .mov, .v_ss, single, .xmm1 } }, .{ .vector_three = .{ .mul, .v_ss, .xmm1, .xmm0, .xmm2 } }, .{ .vector_three = .{ .mul, .v_sd, .xmm1, .xmm1, .xmm2 } }, .{ .vector_three = .{ .mul, .v_ps, .xmm0, .xmm1, .xmm2 } }, .{ .vector_three_load = .{ .add, .v_ss, .xmm0, .xmm0, single } }, .ret } },
        .{ "a slot that a multiplication with AVX reads", 0, all_avx, &.{ .{ .vector_store = .{ .mov, .v_ss, single, .xmm1 } }, .{ .vector_three = .{ .add, .v_ss, .xmm1, .xmm0, .xmm2 } }, .{ .vector_three_load = .{ .mul, .v_ss, .xmm0, .xmm1, single } }, .ret } },
        // The slot can be in xmm0 until then, and the result does not depend on it.
        .{ "a product of integers in the register of the slot", 0, all_avx, &.{ .{ .vector_store = .{ .mova, .v_ps, whole, .xmm1 } }, .{ .vector_two = .{ .mova, .v_ps, .xmm1, .xmm2 } }, .{ .vector_three_load = .{ .add, .v_ps, .xmm1, .xmm1, whole } }, .{ .vector_three = .{ .mul, .vp_udq, .xmm0, .xmm1, .xmm2 } }, .{ .vector_two = .{ .mova, .v_ps, .xmm0, .xmm0 } }, .ret } },
        .{ "a product of polynomials with a slot", 2, all_avx, &.{ .{ .vector_store = .{ .mova, .v_ps, whole, .xmm1 } }, .{ .vector_product_load = .{ .xmm0, .xmm1, whole } }, .ret } },
        // The other half of xmm0 stays as it was, so the slot can not be there before.
        .{ "a load of half a register behind it", 1, all_avx, &.{ .{ .vector_store = .{ .mova, .v_ps, whole, .xmm1 } }, .{ .vector_two = .{ .mova, .v_ps, .xmm1, .xmm2 } }, .{ .load_fixed = .{ .mova, .v_ps, .xmm1, whole } }, .{ .load_fixed = .{ .movh, ._ps, .xmm0, Test.qword(.{ .frame = Test.other_slot }, 0) } }, .ret } },
        // It writes 8 bytes of the slot, and only a load can find them.
        .{ "a store of halves", 3, all_avx, &.{ store, .{ .store_halves = .{ cell, .xmm1 } }, load, sum, .ret } },
        .{ "a store of halves next to it", 2, all_avx, &.{ store, .{ .store_halves = .{ Test.qword(.{ .frame = Test.slot }, 8), .xmm1 } }, load, .{ .add_load = .{ .rax, Test.qword(.{ .frame = Test.slot }, 8) } }, .ret } },
        .{ "a product with a number", 1, sse2, &.{ store, .{ .multiply_number = .{ .rsi, Test.qword(.{ .frame = Test.other_slot }, 0), 5 } }, change, .{ .two = .{ .add, .rdi, .rsi } }, load, sum, .ret } },
        .{ "a vector over a call", 2, sse2, &.{ .{ .vector_store = .{ .mova, ._ps, whole, .xmm1 } }, .call, .{ .load_fixed = .{ .mova, ._ps, .xmm0, whole } }, .ret } },
    }) |case| {
        const name, const left, const target, const lines = case;
        errdefer std.debug.print("{s}\n", .{name});
        try std.testing.expectEqual(left, try accessesAfterPass(lines, target));
    }
}

test "a label needs only the bytes that something reads of a slot" {
    const gpa = std.testing.allocator;
    const low = Test.at(.{ .frame = Test.slot }, 0, .byte);
    const lines = [_]Test.Line{
        .{ .number = .{ .mov, .eax, 0 } },
        // The slot gets ecx. `sete` leaves the bytes above as they were, but nothing reads them.
        .{ .number = .{ .mov, .ecx, 7 } },
        .{ .number = .{ .cmp, .edi, 7 } },
        .{ .set_store = low },
        .{ .load_extended = .{ .movzx, .edx, low } },
        .{ .two = .{ .add, .rax, .rdx } },
        .{ .number = .{ .sub, .esi, 1 } },
        .{ .jump = .{ ._nz, 4 } },
        .ret,
    };
    var code: Test = try .init(&lines);
    defer code.deinit();
    const sizes: [bits.FrameIndex.named_count + 2]u31 = @splat(64);
    const insts = code.insts.slice();
    const sse2: Target = .{ .has_avx = false, .has_insertps = false, .has_sse2 = true };
    const interface: DeadMoves.Interface = .{ .calls = &.{}, .ret = DeadMoves.bitOf(.rax), .cc = .auto };
    try Slots.runVerified(gpa, undefined, insts, code.extra.items, &.{}, &sizes, interface, sse2, &@import("encoder.zig").test_target);
    try std.testing.expectEqual(.r, insts.items(.ops)[3]);
    try std.testing.expectEqual(.cl, insts.items(.data)[3].r.r1);
    try std.testing.expectEqual(.pseudo_dead_none, insts.items(.ops)[1]);
}

test "a loop with an unknown instruction does not need the registers that a function saves for slots" {
    const gpa = std.testing.allocator;
    const cell = Test.qword(.{ .frame = Test.slot }, 0);
    const lines = [_]Test.Line{
        .{ .push = .rbp },
        .{ .move = .{ .rbp, .rsp } },
        .{ .push_all = 0 },
        .dead,
        .dead,
        .{ .alloc = 64 },
        .dead,
        .{ .store = .{ cell, .rdi } },
        // 8: the slot gets a register here.
        .{ .add_load = .{ .rax, cell } },
        .{ .number = .{ .sub, .edi, 1 } },
        .{ .jump = .{ ._nz, 8 } },
        // 11: nothing needs the register here.
        .cpuid,
        .{ .number = .{ .sub, .eax, 1 } },
        .{ .jump = .{ ._nz, 11 } },
        .{ .move = .{ .rsp, .rbp } },
        .{ .pop_all = 0 },
        .{ .pop = .rbp },
        .ret,
    };
    var code: Test = try .init(&lines);
    defer code.deinit();
    const interface: DeadMoves.Interface = .{
        .calls = &.{},
        .ret = DeadMoves.bitOf(.rax),
        .cc = .auto,
        .frame = .{ .restore = try code.add(Test.qword(.{ .reg = .rbp }, 0)), .alignment = 16 },
    };
    const sizes: [bits.FrameIndex.named_count + 2]u31 = @splat(64);
    const insts = code.insts.slice();
    const target: Target = .{ .has_avx = false, .has_insertps = false, .has_sse2 = true };
    try Slots.runVerified(gpa, undefined, insts, code.extra.items, &.{}, &sizes, interface, target, &@import("encoder.zig").test_target);
    try std.testing.expect(insts.items(.data)[2].reg_list.count() == 1);
    try std.testing.expectEqual(.rr, insts.items(.ops)[8]);
}

test "slots move to registers that the function has to save" {
    const gpa = std.testing.allocator;
    const cell = Test.qword(.{ .frame = Test.slot }, 0);
    const store: Test.Line = .{ .store = .{ cell, .rdi } };
    const load: Test.Line = .{ .load = .{ .rax, cell } };
    // `max_unsaved_weight` is less than the weight of what is in a loop.
    const loop: []const Test.Line = &.{ store, .call_r10, .{ .number = .{ .sub, .edi, 1 } }, .{ .add_load = .{ .rax, cell } }, .{ .jump = .{ ._nz, 8 } } };
    const once: []const Test.Line = &.{ store, .call_r10, load };
    const all = abi.getCalleePreservedRegs(.auto);
    const list_r11 = @as(u32, 1) << @intCast(std.mem.findScalar(Register, all, .r11).?);
    const list_r12 = @as(u32, 1) << @intCast(std.mem.findScalar(Register, all, .r12).?);
    for ([_]struct {
        name: []const u8,
        body: []const Test.Line,
        saved: u32 = 0,
        size: u32 = 0,
        aligned: bool = false,
        alignment: u32 = 16,
        returns: bool = true,
        /// What the call changes too.
        written: u16 = 0,
        expected: struct { list: u32, size: u32, disp: ?i32 = null },
    }{
        .{ .name = "in a loop", .body = loop, .size = 64, .expected = .{ .list = list_r11, .size = 72, .disp = -8 } },
        .{ .name = "no frame", .body = loop, .expected = .{ .list = list_r11, .size = 8, .disp = -8 } },
        .{ .name = "too few uses", .body = once, .size = 64, .expected = .{ .list = 0, .size = 64 } },
        .{ .name = "one that is saved already", .body = once, .saved = list_r12, .size = 72, .expected = .{ .list = list_r12, .size = 72 } },
        .{ .name = "the caller aligns to 32", .body = loop, .size = 64, .alignment = 32, .expected = .{ .list = list_r11, .size = 88, .disp = -8 } },
        .{ .name = "the function aligns", .body = loop, .size = 64, .aligned = true, .alignment = 32, .expected = .{ .list = list_r11, .size = 64, .disp = -8 } },
        .{ .name = "a call that changes r11", .body = loop, .size = 64, .written = DeadMoves.bitOf(.r11), .expected = .{ .list = list_r12, .size = 72, .disp = -8 } },
        .{ .name = "it never returns", .body = loop, .size = 64, .returns = false, .expected = .{ .list = list_r11, .size = 72 } },
        .{ .name = "a page", .body = loop, .size = 4096, .expected = .{ .list = 0, .size = 4096 } },
    }) |case| {
        errdefer std.debug.print("{s}\n", .{case.name});
        var lines: std.ArrayList(Test.Line) = .empty;
        defer lines.deinit(gpa);
        try lines.appendSlice(gpa, &.{ .{ .push = .rbp }, .{ .move = .{ .rbp, .rsp } }, .{ .push_all = case.saved } });
        try lines.append(gpa, if (case.aligned) .{ .align_stack = case.alignment } else .dead);
        try lines.appendSlice(gpa, &.{ .dead, if (case.size > 0) .{ .alloc = case.size } else .dead, .dead });
        try lines.appendSlice(gpa, case.body);
        const pop = lines.items.len + 1;
        try lines.appendSlice(gpa, if (case.returns)
            &.{ if (case.size > 0) .{ .move = .{ .rsp, .rbp } } else .dead, .{ .pop_all = case.saved }, .{ .pop = .rbp }, .ret }
        else
            &.{.call_r10});
        var code: Test = try .init(lines.items);
        defer code.deinit();
        const restore = try code.add(Test.qword(.{ .reg = .rbp }, 0));
        const calls = try Test.callsOf(lines.items);
        defer gpa.free(calls);
        for (calls) |*call| call.writes = ~preserved | case.written;
        if (!case.returns) calls[calls.len - 1].returns = false;
        const sizes: [bits.FrameIndex.named_count + 2]u31 = @splat(64);
        const insts = code.insts.slice();
        const interface: DeadMoves.Interface = .{
            .calls = calls,
            .ret = DeadMoves.bitOf(.rax),
            .cc = .auto,
            .frame = .{ .restore = restore, .alignment = case.alignment },
        };
        const target: Target = .{ .has_avx = false, .has_insertps = false, .has_sse2 = true };
        try Slots.runVerified(gpa, undefined, insts, code.extra.items, &.{}, &sizes, interface, target, &@import("encoder.zig").test_target);
        try std.testing.expectEqual(case.expected.list, insts.items(.data)[2].reg_list.bitset.mask);
        const alloc = insts.get(5);
        try std.testing.expectEqual(case.expected.size, if (alloc.ops == .pseudo_dead_none) 0 else alloc.data.ri.i);
        if (case.returns) try std.testing.expectEqual(case.expected.list, insts.items(.data)[pop].reg_list.bitset.mask);
        try std.testing.expectEqual(case.expected.disp orelse 0, @as(i32, @bitCast(code.extra.items[restore + restore_offset])));
        if (case.expected.disp != null) try std.testing.expectEqual(.lea, insts.items(.tag)[pop - 1]);
    }
}

test "every CPU that has an instruction has the one with a register too" {
    const X86 = std.Target.x86.Feature;
    // Without vector registers, with each step of them that a rewrite can depend on, and everything.
    const long_mode = [_]X86{ .@"64bit", .cmov, .cx8 };
    // Finding them takes most of the time, so this only happens once, for a CPU that has all of them.
    var newest = @import("encoder.zig").test_target;
    newest.cpu.features = std.Target.x86.featureSet(std.enums.values(X86));
    const forms = try MovableForm.findAll(std.testing.allocator, &newest);
    defer std.testing.allocator.free(forms);
    for ([_]struct { []const u8, []const X86 }{
        .{ "soft_float", &(long_mode ++ .{X86.soft_float}) },
        .{ "sse", &(long_mode ++ .{X86.sse}) },
        .{ "sse2", &(long_mode ++ .{X86.sse2}) },
        .{ "sse3", &(long_mode ++ .{X86.sse3}) },
        .{ "ssse3", &(long_mode ++ .{X86.ssse3}) },
        .{ "sse4_1", &(long_mode ++ .{X86.sse4_1}) },
        .{ "sse4_2", &(long_mode ++ .{X86.sse4_2}) },
        .{ "avx", &(long_mode ++ .{X86.avx}) },
        .{ "f16c", &(long_mode ++ .{X86.f16c}) },
        .{ "avx2", &(long_mode ++ .{X86.avx2}) },
        .{ "avx512f", &(long_mode ++ .{X86.avx512f}) },
        .{ "all", std.enums.values(X86) },
    }) |case| {
        const name, const features = case;
        var target = @import("encoder.zig").test_target;
        target.cpu.features = std.Target.x86.featureSet(features);
        target.cpu.features.populateDependencies(&std.Target.x86.all_features);
        errdefer std.debug.print("{s}\n", .{name});
        var moved: std.EnumMap(Register.Class, u32) = .init(.{ .general_purpose = 0, .sse = 0 });
        for (forms) |*form| try form.check(&target, &moved);
        try std.testing.expect(moved.get(.general_purpose).? > 0);
        try std.testing.expectEqual(target.cpu.has(.x86, .sse2), moved.get(.sse).? > 0);
    }
}

/// An instruction whose memory can become a register, for the test of all of them.
const MovableForm = struct {
    tag: Mir.Inst.Tag,
    op: Mir.Inst.Ops,
    data: Mir.Inst.Data,
    mem_size: bits.Memory.Size,
    cell: Cell,

    /// Every form of every instruction that `formOf` knows and the target has.
    fn findAll(gpa: Allocator, target: *const std.Target) ![]MovableForm {
        const operands = [_]Register{ .none, .al, .sil, .r8b, .ah, .ax, .r8w, .eax, .r8d, .rax, .r8, .xmm0, .xmm8, .ymm0, .ymm8, .zmm0, .mm0, .st0 };
        var forms: std.ArrayList(MovableForm) = .empty;
        errdefer forms.deinit(gpa);
        for (std.enums.values(Mir.Inst.Tag)) |tag| for (std.enums.values(Mir.Inst.Fixes)) |fixes| {
            for ([_]Mir.Inst.Ops{ .rm, .mr, .rrm, .m, .mi_s, .mi_u, .rmi_s, .rmi_u }) |op| for (operands) |first| {
                const has_first = op != .m and op != .mi_s and op != .mi_u;
                if (has_first != (first != .none)) continue;
                // The number is only there for those with one.
                const payload: u32 = switch (op) {
                    .mi_s, .mi_u, .rmi_s, .rmi_u => 0,
                    else => 1,
                };
                const data: Mir.Inst.Data = switch (op) {
                    .rrm => .{ .rrx = .{ .fixes = fixes, .r1 = first, .r2 = first, .payload = payload } },
                    .m, .mi_s, .mi_u => .{ .x = .{ .fixes = fixes, .payload = payload } },
                    else => .{ .rx = .{ .fixes = fixes, .r1 = first, .payload = payload } },
                };
                for ([_]bits.Memory.Size{ .byte, .word, .dword, .qword, .xword }) |mem_size| {
                    const size = Slots.byteSize(mem_size);
                    var cell: Cell = .{ .frame = 0, .off = 0, .size = size };
                    cell.addForm(formOf(tag, op, data, size), size);
                    if (!cell.general and !cell.vector) continue;
                    const form: MovableForm = .{ .tag = tag, .op = op, .data = data, .mem_size = mem_size, .cell = cell };
                    var code = try form.init();
                    defer code.deinit();
                    if (code.isEncodable(target)) try forms.append(gpa, form);
                }
            };
        };
        return forms.toOwnedSlice(gpa);
    }

    fn init(form: *const MovableForm) !Test {
        return .one(form.tag, form.op, form.data, Test.at(.{ .reg = .rbx }, 0, form.mem_size));
    }

    /// Rewrites it for each kind of register if the target has it.
    fn check(form: *const MovableForm, target: *const std.Target, moved: *std.EnumMap(Register.Class, u32)) !void {
        const pass_target: Target = .init(target);
        for ([_]Register{ .rax, .rcx, .rsi, .r8, .r9, .xmm0, .xmm1, .xmm8, .xmm9 }) |reg| {
            if (!form.cell.allows(reg.class(), pass_target)) continue;
            var code = try form.init();
            defer code.deinit();
            if (!code.isEncodable(target)) return;
            var slots: Slots = undefined;
            const insts = code.insts.slice();
            slots.tags = insts.items(.tag);
            slots.ops = insts.items(.ops);
            slots.datas = insts.items(.data);
            slots.extra = code.extra.items;
            rewrite(&slots, 0, reg, Slots.byteSize(form.mem_size), pass_target.has_avx);
            if (!code.isEncodable(target)) {
                std.debug.print("{t} {t} {t} in {t}\n", .{ form.tag, form.op, form.mem_size, reg });
                return error.NoSuchInstruction;
            }
            moved.getPtr(reg.class()).?.* += 1;
        }
    }
};

test "more cells than the mask has bits" {
    var cells: [max_cells + 10]Cell = undefined;
    var weights: [cells.len]u32 = undefined;
    // Those with a weight of 8 come last, and one can not move at all.
    for ([_]struct { heavy: usize, light_left: usize }{
        .{ .heavy = 0, .light_left = max_cells },
        .{ .heavy = 5, .light_left = max_cells - 5 },
        .{ .heavy = max_cells, .light_left = 0 },
        .{ .heavy = max_cells + 3, .light_left = 0 },
    }) |case| {
        for (&cells, 0..) |*cell, i| cell.* = .{
            .frame = 0,
            .off = 0,
            .size = 8,
            .general = i != 1,
            .vector = false,
            .max_read = 8,
            .min_write = 8,
            .weight = if (i >= cells.len - case.heavy) 8 else 1,
        };
        keepHeaviest(&cells, weights[0 .. cells.len - 1]);
        var left: [2]usize = @splat(0);
        for (&cells, 0..) |*cell, i| if (cell.isMovable()) {
            left[@intFromBool(cell.weight == 8)] += 1;
            // Of equal ones the first stay.
            if (cell.weight == 1) try std.testing.expect(i <= case.light_left);
        };
        try std.testing.expectEqual(case.light_left, left[0]);
        try std.testing.expectEqual(@min(case.heavy, max_cells), left[1]);
    }
}

test "how many loops are around an instruction" {
    // One loop in another, a body in it that returns, and one that panics.
    const Step = union(enum) { label: usize, jump: struct { usize, bool }, ret, panic, depth: u8, cold };
    var labels: [4]Loops.Label = @splat(.{});
    var loops: Loops = .{};
    for ([_]Step{
        .ret,                       .{ .depth = 0 },
        .{ .jump = .{ 0, true } },  .{ .depth = 1 },
        .panic,                     .cold,
        .{ .label = 2 },            .ret,
        .{ .depth = 0 },            .{ .label = 3 },
        .{ .jump = .{ 1, true } },  .{ .depth = 2 },
        .{ .jump = .{ 3, false } }, .{ .depth = 2 },
        .{ .label = 1 },            .{ .depth = 1 },
        .{ .jump = .{ 2, false } }, .{ .depth = 1 },
        .{ .label = 0 },            .{ .depth = 0 },
    }) |step_| switch (step_) {
        .label => |i| loops.label(&labels[i]),
        .jump => |x| loops.jump(&labels[x[0]], x[1]),
        .ret => loops.end(false),
        .panic => loops.end(true),
        .depth => |depth| try std.testing.expectEqual(depth, loops.depth),
        .cold => try std.testing.expectEqual(0, loops.weight()),
    };
}

test "the targets of a jump table are in one loop" {
    // More than a counter of 8 bits could tell apart, and one behind the jump.
    var labels: [400]Live = @splat(.{});
    var targets: [300]Mir.Inst.Index = undefined;
    for (&targets, 0..) |*target, i| target.* = @intCast(i + 10);
    targets[7] = 350;
    var loops: Loops = .{};
    loops.label(&labels[350].loop);
    loops.jumpTable(&labels, 320, &targets);
    try std.testing.expectEqual(1, loops.depth);
    var index: Mir.Inst.Index = 320;
    while (index > 10) {
        index -= 1;
        if (std.mem.findScalar(Mir.Inst.Index, &targets, index) == null) continue;
        loops.label(&labels[index].loop);
        try std.testing.expectEqual(@intFromBool(index > 10), loops.depth);
    }
    try std.testing.expectEqual(0, loops.open);
}

test "more loops than can be counted" {
    var labels: [1000]Loops.Label = @splat(.{});
    var loops: Loops = .{};
    for (&labels) |*label_| loops.jump(label_, true);
    for ([_]u32{ 8, 64, 512, 4096, 4096 }, 1..) |weight, depth| {
        loops.depth = @intCast(depth);
        try std.testing.expectEqual(weight, loops.weight());
    }
    for (0..labels.len) |i| loops.label(&labels[labels.len - 1 - i]);
    try std.testing.expectEqual(0, loops.open);
}
