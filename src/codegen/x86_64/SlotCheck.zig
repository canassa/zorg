//! Proves that `Slots.zig`, `Copies.zig`, `DeadMoves.zig`, `Addresses.zig` and `Retarget.zig` did not
//! change what a function does.
//!
//! This shares no analysis with the passes. It looks at the machine instructions that MIR is lowered to and
//! numbers the values of registers and slots, across branches and loops, for the code before and after the
//! passes at the same time. Every instruction has to read the same values as before, from wherever. This also
//! proves liveness: without an instruction, the register that it wrote has another value in the new code, and
//! any path from there to a read of the register is an error. The same goes for the flags.
//!
//! A store may go away if no path from it leads to a load of the bytes. Calls read the registers with
//! arguments, and all registers where codegen did not say which these are.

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
/// How often `walk` has run.
rounds: u32 = 0,
/// The places at labels that had a new name after `widen_round`.
widened: std.array_hash_map.Auto(struct { Index, Loc }, void) = .empty,
/// What `join` found for each label after `narrow_round`.
narrowed: std.array_hash_map.Auto(Index, State) = .empty,
/// The jumps to each label.
preds: std.array_hash_map.Auto(Index, std.ArrayList(Index)) = .empty,
/// Where the tables start that instructions use, in bytes.
table_starts: std.ArrayList(u32) = .empty,
/// What the new instructions do with slots, in order.
uses: std.ArrayList(Use) = .empty,
/// The first of `uses` for each instruction and for the end.
first_uses: []u32 = &.{},
/// All loads of each slot.
reads: std.array_hash_map.Auto(u32, std.ArrayList(Mem)) = .empty,
/// What codegen knows about the registers of calls. All of them are in here, see `checkCalls`.
calls: std.array_hash_map.Auto(Index, DeadMoves.Call) = .empty,
/// A return reads these.
returned: u16,
/// See `DeadMoves.Interface`.
unnamed: u16,
/// Whether the last instruction wrote what the register held.
is_kept: bool = false,
/// Debug info says that variables are in these registers.
variables: u16 = 0,

pub const Error = Allocator.Error || error{SlotCheckFailed};

const Use = struct { kind: enum { read, write }, mem: Mem };

const Edge = struct { from: Index, to: Index };
const fallthrough = std.math.maxInt(Index);
/// Most functions need fewer than 10 rounds.
const widen_round = 20;
const narrow_round = 40;
const all_regs = std.math.maxInt(u16);

/// Identifies a value by where it comes from.
const Value = struct {
    kind: enum { entry, def, phi, unknown },
    inst: Index = 0,
    loc: Loc,
    /// How it was made from that value: the `extension` of each step, with the last one in the low bits.
    extensions: u32 = 0,

    const unknown: Value = .{ .kind = .unknown, .loc = .{ .reg = 0 } };

    fn key(value: Value) [6]u32 {
        return .{ @backingInt(value.kind), value.inst, value.loc.reg, value.loc.frame, @bitCast(value.loc.off), value.extensions };
    }

    /// Whether this is `other`, or made from it.
    fn isFrom(value: Value, other: Value) bool {
        var all = value;
        all.extensions = other.extensions;
        return std.meta.eql(all, other);
    }

    /// Returns `null` if there were too many steps before.
    fn extend(value: Value, extension: Extension) ?Value {
        if (value.kind == .unknown or @clz(value.extensions) < @bitSizeOf(Extension)) return null;
        var result = value;
        result.extensions = value.extensions << @bitSizeOf(Extension) | @as(u5, @bitCast(extension));
        return result;
    }

    fn lastExtension(value: Value) ?Extension {
        const last: u5 = @truncate(value.extensions);
        return if (last == 0) null else @bitCast(last);
    }

    pub fn format(value: Value, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{t} {d} {d} {d} {d} {x}", .{ value.kind, value.inst, value.loc.reg, value.loc.frame, value.loc.off, value.extensions });
    }
};

const Extension = packed struct(u5) {
    /// This many low bytes stay. Never 0.
    size: u3,
    /// What is in the others. Those above 4 bytes are zero after an extension to 4 bytes.
    fill: enum(u2) { zero, sign_to_4, sign_to_8 },
};

const Loc = struct {
    /// The number of a general purpose register or `slot`.
    reg: u8,
    frame: u32 = 0,
    off: i32 = 0,

    const slot = 16;
    /// The first register of the new code, where it is not the same as in the old code.
    const new = 32;
    /// The first register for `Reg.whole`.
    const whole = 64;
};

const Reg = struct {
    value: Value,
    /// This many low bytes are those of `value`. 0 if nothing is known.
    size: u8 = 8,
    /// The bytes from this one up to `zero_to` are zero.
    zero_from: u8 = 8,
    zero_to: u8 = 8,
    /// All bytes are those of this one, so that they have a name even where only the low ones have a source.
    whole: Value = .unknown,

    fn init(value: Value) Reg {
        return .{ .value = value, .whole = value };
    }

    /// How many low bytes are the same in both.
    fn common(a: Reg, b: Reg) u8 {
        var most: u8 = 0;
        for ([_]Value{ a.value, a.whole }, [_]u8{ a.size, 8 }) |a_value, a_size| {
            if (a_value.kind == .unknown) continue;
            for ([_]Value{ b.value, b.whole }, [_]u8{ b.size, 8 }) |b_value, b_size| {
                if (!std.meta.eql(a_value, b_value)) continue;
                const size = @min(a_size, b_size);
                most = @max(most, if (size >= @max(a.zero_from, b.zero_from)) @max(size, @min(a.zero_to, b.zero_to)) else size);
            }
        }
        return most;
    }

    /// The name of the bytes with a source and zeros above them, if those are the low `size` bytes. `State.copied`
    /// gives it to the whole register where all other bytes are zero.
    fn withZeros(reg: Reg, size: u8) ?Value {
        if (reg.size == 0 or reg.zero_from != reg.size or reg.zero_to < size) return null;
        if (reg.value.lastExtension()) |last| if (last.fill == .zero) return null;
        return reg.value.extend(.{ .size = @intCast(reg.size), .fill = .zero });
    }

    /// Whether the name and the zeros say everything about the low `size` bytes.
    fn covers(reg: Reg, size: u8) bool {
        return reg.size >= size or reg.zero_from <= reg.size and reg.zero_to >= size;
    }

    pub fn format(reg: Reg, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("{d} bytes of ({f}), zero from {d} to {d}, all of ({f})", .{ reg.size, reg.value, reg.zero_from, reg.zero_to, reg.whole });
    }
};

/// What an address is made from, so that it can be compared with one that other instructions compute.
/// All of it wraps around at 64 bits, as the sums of the processor do.
const Address = struct {
    /// The sum of these, sorted, without values that are there twice.
    terms: [4]Term = @splat(.{}),
    /// A slot or a symbol.
    base: Instruction.Memory.Base = .none,
    disp: u64 = 0,
    /// rsp and rbp, if `base` is a slot. `Emit` finds it through one of them.
    frame: [2]Value = @splat(.unknown),

    const Term = struct { value: Value = .unknown, factor: u64 = 0 };

    /// Returns whether there was enough room.
    fn add(address: *Address, value: Value, factor: u64) bool {
        for (&address.terms) |*term| if (term.factor != 0 and std.meta.eql(term.value, value)) {
            term.factor +%= factor;
            if (term.factor == 0) term.* = .{};
            address.sort();
            return true;
        };
        for (&address.terms) |*term| if (term.factor == 0) {
            term.* = .{ .value = value, .factor = factor };
            address.sort();
            return true;
        };
        return false;
    }

    fn sort(address: *Address) void {
        std.mem.sortUnstable(Term, &address.terms, {}, struct {
            fn lessThan(_: void, a: Term, b: Term) bool {
                if ((a.factor == 0) != (b.factor == 0)) return b.factor == 0;
                return std.mem.order(u32, &a.value.key(), &b.value.key()) == .lt;
            }
        }.lessThan);
    }

    /// Whether any part of it is `value`, or made from it.
    fn uses(address: *const Address, value: Value) bool {
        for (address.terms) |term| if (term.factor != 0 and term.value.isFrom(value)) return true;
        for (address.frame) |reg| if (reg.isFrom(value)) return true;
        return false;
    }
};

/// The result of a `lea`.
const Computed = struct { value: Value, address: Address };

/// A slot can have several of these, for loads of different widths.
const Slot = struct {
    frame: u32,
    off: i32,
    /// This many bytes are the low bytes of `value`.
    size: u8,
    /// The bytes from `size` up to this one are zero.
    end: u8,
    value: Value,
    /// `value` is `Reg.whole` of the register that was stored, and the low bytes have another name too.
    is_whole: bool = false,

    /// `Reg.common` with it is never more than `end`, which `isInSlot` needs. A slot without zeros above its bytes has
    /// `size == end`, and with a `zero_from` of 8 `common` adds nothing to them.
    fn toReg(slot: Slot) Reg {
        return .{ .value = slot.value, .size = slot.size, .zero_from = if (slot.end > slot.size) slot.size else 8, .zero_to = if (slot.end > slot.size) slot.end else 8 };
    }

    fn comparePlace(a: Slot, b: Slot) std.math.Order {
        return std.math.order(a.frame, b.frame).differ() orelse std.math.order(a.off, b.off);
    }

    fn lessThan(_: void, a: Slot, b: Slot) bool {
        if (comparePlace(a, b).differ()) |order| return order == .lt;
        if (a.size != b.size) return a.size < b.size;
        if (a.end != b.end) return a.end < b.end;
        if (a.is_whole != b.is_whole) return b.is_whole;
        return std.mem.order(u32, &a.value.key(), &b.value.key()) == .lt;
    }

    pub fn format(slot: Slot, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.print("slot {d} at {d}: {d} bytes of ({f}), zero up to {d}", .{ slot.frame, slot.off, slot.size, slot.value, slot.end });
    }
};

const State = struct {
    regs: [16]Reg,
    /// The registers in the new code. Slots have the same values in both, see `verifyDeadStore`.
    new_regs: [16]Reg,
    /// This many low bytes of each register are the same in both, even where their value has no name.
    same: [16]u8 = @splat(8),
    /// For each register of the old code, a bit for each register of the new code with the same low 4 bytes.
    /// Only labels set these. The bytes can come from values of different widths there, which have no name in common.
    same_dwords: [16]u16 = @splat(0),
    same_flags: bool = true,
    slots: std.ArrayList(Slot) = .empty,
    /// The addresses among the values, as far as what they are made from still has its name.
    computed: std.ArrayList(Computed) = .empty,

    /// How many low bytes of the register `new` in the new code are those of `old` in the old code.
    fn sameBytes(state: *const State, old: u4, new: u4) u8 {
        const by_name = state.regs[old].common(state.new_regs[new]);
        const by_label: u8 = if (state.same_dwords[old] & @as(u16, 1) << new != 0) 4 else 0;
        return @max(by_name, by_label, if (old == new) state.same[old] else 0);
    }

    /// Whether the low bytes of both registers are at the same place in some slot. Bytes that were stored in parts
    /// and loaded together have several names there. A slot can have fewer bytes if both registers have zeros above.
    fn sameInSlot(state: *const State, a: Reg, b: Reg, size: u8) bool {
        const needed = if (@min(a.zero_to, b.zero_to) >= size) @min(size, @max(a.zero_from, b.zero_from)) else size;
        for (state.slots.items) |x| {
            if (x.toReg().common(a) < needed) continue;
            for (state.slots.items) |y| {
                if (x.frame == y.frame and x.off == y.off and y.toReg().common(b) >= needed) return true;
            }
        }
        return false;
    }

    /// Whether all bytes of `mem` are the low bytes of `reg`. One name of the slot can have the bytes, and another one
    /// know that those above are zero. Then they also have to be zero in the register.
    fn isInSlot(state: *const State, reg: Reg, mem: Mem) bool {
        var zero_from: u8 = 8;
        for (state.slots.items) |slot| {
            if (slot.frame == mem.frame and slot.off == mem.off and slot.end >= mem.size) zero_from = @min(zero_from, slot.size);
        }
        for (state.slots.items) |slot| {
            if (slot.frame != mem.frame or slot.off != mem.off) continue;
            const same = reg.common(slot.toReg());
            if (same >= mem.size or same >= zero_from and reg.zero_from <= same and reg.zero_to >= mem.size) return true;
        }
        return false;
    }

    /// Finds out which registers are the same, before their names are lost.
    fn compare(state: *State) void {
        for (&state.same, &state.new_regs, 0..) |*same, *new_reg, id| {
            same.* = state.sameBytes(@intCast(id), @intCast(id));
            if (same.* == 8) new_reg.* = state.regs[id];
        }
    }

    fn eql(a: *const State, b: *const State) bool {
        if (!std.meta.eql(a.regs, b.regs) or !std.meta.eql(a.new_regs, b.new_regs) or
            !std.meta.eql(a.same, b.same) or !std.meta.eql(a.same_dwords, b.same_dwords) or a.same_flags != b.same_flags or a.slots.items.len != b.slots.items.len or
            a.computed.items.len != b.computed.items.len) return false;
        for (a.slots.items, b.slots.items) |x, y| if (!std.meta.eql(x, y)) return false;
        for (a.computed.items, b.computed.items) |x, y| if (!std.meta.eql(x, y)) return false;
        return true;
    }

    /// Makes all places that still have `value` unknown, because its definition runs again.
    fn retire(state: *State, value: Value) void {
        for ([_]*[16]Reg{ &state.regs, &state.new_regs }) |regs| for (regs) |*reg| {
            if (reg.value.isFrom(value)) reg.size = 0;
            if (reg.whole.isFrom(value)) reg.whole = .unknown;
        };
        var i: usize = 0;
        while (i < state.slots.items.len) {
            if (state.slots.items[i].value.isFrom(value)) _ = state.slots.swapRemove(i) else i += 1;
        }
        i = 0;
        while (i < state.computed.items.len) {
            const computed = &state.computed.items[i];
            if (computed.value.isFrom(value) or computed.address.uses(value)) _ = state.computed.swapRemove(i) else i += 1;
        }
    }

    /// Whether a register or a slot has this value.
    fn has(state: *const State, value: Value) bool {
        for ([_]*const [16]Reg{ &state.regs, &state.new_regs }) |regs| for (regs) |reg| {
            if (std.meta.eql(reg.value, value) or std.meta.eql(reg.whole, value)) return true;
        };
        for (state.slots.items) |slot| if (std.meta.eql(slot.value, value)) return true;
        return false;
    }

    /// Forgets the addresses that nothing holds.
    fn dropComputed(state: *State) void {
        var i: usize = 0;
        while (i < state.computed.items.len) {
            if (state.has(state.computed.items[i].value)) i += 1 else _ = state.computed.swapRemove(i);
        }
    }

    /// The parts of an address in the old or in the new code. `off` is that of the symbol.
    fn addressOf(state: *const State, regs: *const [16]Reg, mem: Instruction.Memory, off: i32) ?Address {
        const sib = switch (mem) {
            .sib => |sib| sib,
            else => return null,
        };
        var address: Address = .{ .disp = @bitCast(@as(i64, sib.disp) + off) };
        switch (sib.base) {
            .none => {},
            .reg => |reg| if (!state.addTo(&address, regs, reg, 1)) return null,
            else => {
                address.base = sib.base;
                if (sib.base == .frame) address.frame = frameOf(regs) orelse return null;
            },
        }
        if (sib.scale_index.scale != 0 and !state.addTo(&address, regs, sib.scale_index.index, sib.scale_index.scale)) return null;
        return address;
    }

    fn frameOf(regs: *const [16]Reg) ?[2]Value {
        const values: [2]Value = .{ regs[Register.rsp.id()].whole, regs[Register.rbp.id()].whole };
        for (values) |value| if (value.kind == .unknown) return null;
        return values;
    }

    fn addTo(state: *const State, address: *Address, regs: *const [16]Reg, reg: Register, factor: u64) bool {
        if (reg.class() != .general_purpose or regBytes(reg) != 8) return false;
        const value = regs[regId(.{ .reg = reg }).?].whole;
        if (value.kind == .unknown) return false;
        for (state.computed.items) |*computed| if (std.meta.eql(computed.value, value)) {
            const parts = &computed.address;
            if (parts.base != .none) {
                if (address.base != .none or factor != 1) break;
                address.base = parts.base;
                address.frame = parts.frame;
            }
            for (parts.terms) |term| if (term.factor != 0 and !address.add(term.value, term.factor *% factor)) return false;
            address.disp +%= parts.disp *% factor;
            return true;
        };
        return address.add(value, factor);
    }

    /// The new code wrote the same `size` low bytes to a register as the old code. 8 if none are left as they were.
    fn wrote(state: *State, reg: u4, size: u8) void {
        for (&state.same_dwords) |*news| news.* &= ~(@as(u16, 1) << reg);
        const same = &state.same[reg];
        same.* = @max(same.*, size);
        const old = state.regs[reg];
        const has_zeros = old.zero_from < @min(old.zero_to, same.*);
        state.new_regs[reg] = if (same.* == 8) old else .{
            .value = old.value,
            .size = @min(same.*, old.size),
            .zero_from = if (has_zeros) old.zero_from else 8,
            .zero_to = if (has_zeros) @min(old.zero_to, same.*) else 8,
        };
    }

    fn define(state: *State, reg: u4, inst: Index) void {
        const value: Value = .{ .kind = .def, .inst = inst, .loc = .{ .reg = reg } };
        state.retire(value);
        state.regs[reg] = .init(value);
        state.same_dwords[reg] = 0;
    }

    /// Finds a name for all bytes of a register, if it has none.
    fn nameWhole(state: *State, reg: u4, inst: Index) Value {
        if (state.regs[reg].whole.kind == .unknown) {
            const value: Value = .{ .kind = .phi, .inst = inst, .loc = .{ .reg = reg, .off = 1 } };
            state.retire(value);
            state.regs[reg].whole = value;
            if (state.same[reg] == 8) state.new_regs[reg].whole = value;
        }
        return state.regs[reg].whole;
    }

    /// Finds names for the registers that a memory operand depends on.
    fn nameAddress(state: *State, inst: Index, old: Instruction) void {
        for (old.ops) |op| switch (op) {
            .mem => |mem| {
                switch (mem.base()) {
                    .reg => |reg| if (regId(.{ .reg = reg })) |id| {
                        _ = state.nameWhole(id, inst);
                    },
                    .frame => for ([_]Register{ .rsp, .rbp }) |reg| {
                        _ = state.nameWhole(@intCast(reg.id()), inst);
                    },
                    else => {},
                }
                if (mem.scaleIndex()) |si| if (regId(.{ .reg = si.index })) |id| {
                    _ = state.nameWhole(id, inst);
                };
            },
            else => {},
        };
    }

    /// Writes the low `size` bytes of `source` to a register of `dest_size` bytes.
    fn copy(state: *State, reg: u4, source: Reg, size: u8, dest_size: u8, inst: Index) void {
        // Not the name that `define` uses: the low bytes can still have that one from the last round.
        state.regs[reg] = state.copied(source, size, dest_size, .{ .kind = .def, .inst = inst, .loc = .{ .reg = reg, .off = 1 } });
        state.same_dwords[reg] = 0;
    }

    /// Uses `name` for the whole register if nothing else can name it.
    fn copied(state: *State, source: Reg, size: u8, dest_size: u8, name: Value) Reg {
        // All bytes are copied, with everything that is known about them.
        if (size == 8 and dest_size == 8 and source.whole.kind != .unknown) return source;
        var from = source;
        if (!from.covers(size) and from.whole.kind != .unknown) {
            from.value = from.whole;
            from.size = 8;
        }
        from.size = @min(from.size, size);
        const zero_to = @min(source.zero_to, size);
        if (dest_size >= 4 and (zero_to == size or size < 8)) {
            from.zero_from = if (zero_to == size) @min(source.zero_from, size) else size;
            from.zero_to = 8;
        } else if (source.zero_from < zero_to) {
            from.zero_to = zero_to;
        } else {
            from.zero_from = 8;
            from.zero_to = 8;
        }
        if (dest_size < 4 or size < 8 and (source.zero_from > size or source.zero_to < 8)) from.whole = .unknown;
        if (from.whole.kind == .unknown and from.size > 0 and from.zero_from == from.size and from.zero_to == 8) {
            const last = from.value.lastExtension();
            // Every copy like this has the same name.
            if (last == null or last.?.fill != .zero) from.whole = if (from.size == 8)
                from.value
            else
                from.value.extend(.{ .size = @intCast(from.size), .fill = .zero }) orelse .unknown;
        }
        if (from.whole.kind == .unknown) {
            from.whole = name;
            state.retire(from.whole);
            if (std.meta.eql(from.value, from.whole)) from.size = 0;
            if (from.size == 0) {
                from.value = from.whole;
                from.size = 8;
            }
        }
        return from;
    }

    /// The low `size` bytes of `source` with copies of the sign above them. `null` if there is no name for that.
    fn signExtended(source: Reg, size: u8, dest_size: u8) ?Reg {
        const value = if (source.size >= size) source.value else source.withZeros(size) orelse source.whole;
        const whole = value.extend(.{ .size = @intCast(size), .fill = switch (dest_size) {
            4 => .sign_to_4,
            8 => .sign_to_8,
            else => return null,
        } }) orelse return null;
        return .{ .value = value, .size = size, .zero_from = if (dest_size == 4) 4 else 8, .whole = whole };
    }

    /// The name to use for the first `size` bytes of a slot. It does not depend on how the slot got its names.
    fn find(state: *const State, frame: u32, off: i32, size: u32) ?Slot {
        var best: ?Slot = null;
        for (state.slots.items) |slot| {
            if (slot.frame != frame or slot.off != off or slot.end < size) continue;
            if (best) |b| {
                const has_all = slot.size >= size;
                if (slot.is_whole != b.is_whole) {
                    if (slot.is_whole) continue;
                } else if (has_all != (b.size >= size)) {
                    if (!has_all) continue;
                } else if (!has_all and slot.size != b.size) {
                    if (slot.size < b.size) continue;
                } else if (std.mem.order(u32, &slot.value.key(), &b.value.key()) != .lt) continue;
            }
            best = slot;
        }
        return best;
    }

    /// Lets the registers that hold the first bytes of a slot use the same name for them.
    fn unify(state: *State, frame: u32, off: i32) void {
        for ([_]*[16]Reg{ &state.regs, &state.new_regs }) |regs| for (regs) |*reg| {
            if (reg.size == 0) continue;
            const is_held = for (state.slots.items) |slot| {
                if (slot.frame == frame and slot.off == off and slot.size >= reg.size and std.meta.eql(slot.value, reg.value)) break true;
            } else false;
            if (is_held) reg.value = state.find(frame, off, reg.size).?.value;
        };
    }

    /// Whether the bytes of `mem` are in `a` where those of `other` are in `b`, and both hold the same value.
    fn isCopyOf(a: Slot, mem: Mem, b: Slot, other_frame: u32) ?i32 {
        if (a.frame != mem.frame or b.frame != other_frame or !std.meta.eql(a.value, b.value)) return null;
        const start = @as(i64, mem.off) - a.off;
        if (start < 0 or start + mem.size > @min(a.size, b.size)) return null;
        return @intCast(b.off + start);
    }

    /// Gives the bytes of a slot the names that they have in the slots which it is a copy of, and the other way
    /// around. A load across two parts of a copy names bytes that the copied slot has no name for.
    fn spread(state: *State, gpa: Allocator, mem: Mem) Allocator.Error!void {
        if (mem.size == 0 or mem.size > 8) return;
        const count = state.slots.items.len;
        for (try state.placesOf(gpa, mem)) |place| for (0..count) |i| {
            const named = state.slots.items[i];
            if (named.end < mem.size) continue;
            var slot = named;
            if (named.frame == place.frame and named.off == place.off) {
                slot.frame = mem.frame;
                slot.off = mem.off;
            } else if (named.frame == mem.frame and named.off == mem.off) {
                slot.frame = place.frame;
                slot.off = place.off;
            } else continue;
            slot.size = @intCast(@min(slot.size, mem.size));
            slot.end = @intCast(mem.size);
            for (state.slots.items) |old| {
                if (std.meta.eql(old, slot)) break;
            } else try state.slots.append(gpa, slot);
        };
    }

    /// The other places with the same bytes as `mem`.
    fn placesOf(state: *const State, gpa: Allocator, mem: Mem) Allocator.Error![]const Mem {
        var places: std.ArrayList(Mem) = .empty;
        const has_name = for (state.slots.items) |slot| {
            if (mem.isIn(slot)) break true;
        } else false;
        // The bytes can come from two stores, and then each of them counts alone.
        const start: Mem = .{ .frame = mem.frame, .off = mem.off, .size = if (has_name) mem.size else 1 };
        for (state.slots.items) |a| if (start.isIn(a)) for (state.slots.items) |b| {
            const place: Mem = .{ .frame = b.frame, .off = isCopyOf(a, start, b, b.frame) orelse continue, .size = mem.size };
            if (std.meta.eql(place, mem)) continue;
            const is_known = for (places.items) |other| {
                if (std.meta.eql(place, other)) break true;
            } else false;
            if (!is_known and (has_name or state.isCopyInParts(mem, place))) try places.append(gpa, place);
        };
        return places.items;
    }

    fn isCopyInParts(state: *const State, mem: Mem, place: Mem) bool {
        for (1..mem.size) |i| {
            const distance: i32 = @intCast(i);
            const byte: Mem = .{ .frame = mem.frame, .off = mem.off + distance, .size = 1 };
            const is_same = found: for (state.slots.items) |a| {
                if (byte.isIn(a)) for (state.slots.items) |b| if (isCopyOf(a, byte, b, place.frame) == place.off + distance) break :found true;
            } else false;
            if (!is_same) return false;
        }
        return true;
    }

    /// Gives the parts of a slot that was just written the names that they have in slots with the same bytes.
    fn nameParts(state: *State, gpa: Allocator, mem: Mem) Allocator.Error!void {
        const count = state.slots.items.len;
        for (0..count) |i| {
            const new = state.slots.items[i];
            if (new.frame != mem.frame or new.off != mem.off) continue;
            for (0..count) |j| {
                const source = state.slots.items[j];
                if (!std.meta.eql(new.value, source.value) or source.frame == new.frame and source.off == new.off) continue;
                const same: Mem = .{ .frame = source.frame, .off = source.off, .size = @min(new.size, source.size) };
                for (0..count) |k| {
                    var part = state.slots.items[k];
                    if (!same.contains(.{ .frame = part.frame, .off = part.off, .size = part.end })) continue;
                    part.frame = new.frame;
                    part.off = new.off + (part.off - source.off);
                    try state.addSlot(gpa, part);
                }
            }
        }
    }

    /// The low `size` bytes of `old` were stored, and `new` has the same ones in the new code.
    fn nameStored(state: *State, old: u4, new: u4, size: u8) void {
        const source = state.regs[old];
        const reg = &state.new_regs[new];
        if (source.whole.kind == .unknown or source.common(reg.*) >= size) return;
        reg.value = source.whole;
        reg.size = size;
        if (reg.zero_from < size) {
            reg.zero_from = 8;
            reg.zero_to = 8;
        }
    }

    fn addSlot(state: *State, gpa: Allocator, slot: Slot) Allocator.Error!void {
        for (state.slots.items) |old| {
            if (std.meta.eql(old, slot)) return;
        }
        try state.slots.append(gpa, slot);
    }

    fn overwrite(state: *State, mem: Mem) void {
        var i: usize = 0;
        while (i < state.slots.items.len) {
            const slot = &state.slots.items[i];
            if (mem.overlaps(.{ .frame = slot.frame, .off = slot.off, .size = slot.end })) {
                if (mem.size == 0 or mem.off <= slot.off) {
                    _ = state.slots.swapRemove(i);
                    continue;
                }
                // The bytes in front of it are the same as before.
                slot.end = @intCast(mem.off - slot.off);
                slot.size = @min(slot.size, slot.end);
            }
            i += 1;
        }
    }
};

/// All of the slot if `size` is 0.
pub const Mem = struct {
    frame: u32,
    off: i32,
    size: u32,

    pub fn overlaps(a: Mem, b: Mem) bool {
        if (a.frame != b.frame) return false;
        if (a.size == 0 or b.size == 0) return true;
        return a.off < b.off + @as(i32, @intCast(b.size)) and b.off < a.off + @as(i32, @intCast(a.size));
    }

    fn isIn(mem: Mem, slot: Slot) bool {
        return mem.frame == slot.frame and mem.off >= slot.off and @as(i64, mem.off) + mem.size <= @as(i64, slot.off) + slot.size;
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
    interface: DeadMoves.Interface,
    before: Mir,
    after: Mir,
) Error!void {
    const is_same = std.mem.eql(u32, before.extra, after.extra) and for (0..before.instructions.len) |index| {
        if (isChanged(before, after, @intCast(index))) break false;
    } else true;
    if (is_same) return;

    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var lower_before: Lower = .{ .target = target, .allocator = gpa, .mir = before, .cc = interface.cc, .src_loc = .unneeded };
    var lower_after: Lower = .{ .target = target, .allocator = gpa, .mir = after, .cc = interface.cc, .src_loc = .unneeded };
    var check: SlotCheck = try .init(gpa, arena_state.allocator(), ip, interface, &lower_before, &lower_after);
    defer check.deinit();
    try check.findAddressed();
    try check.findPreds();
    try check.findUses();
    check.findVariables();
    while (try check.walk(false)) {
        check.rounds += 1;
        if (check.rounds == 200) return check.fail(0, "the values do not settle");
    }
    _ = try check.walk(true);
}

/// Without what only this check needs to know.
pub fn init(
    gpa: Allocator,
    arena: Allocator,
    ip: *const InternPool,
    interface: DeadMoves.Interface,
    lower_before: *Lower,
    lower_after: *Lower,
) Allocator.Error!SlotCheck {
    var check: SlotCheck = .{
        .arena = arena,
        .scratch = .{ .init(gpa), .init(gpa) },
        .ip = ip,
        .before = lower_before.mir,
        .after = lower_after.mir,
        .lower_before = lower_before,
        .lower_after = lower_after,
        .returned = interface.ret | DeadMoves.bitOf(.rsp) | DeadMoves.bitOf(.rbp),
        .unnamed = interface.unnamed,
    };
    for (interface.calls) |call| try check.calls.put(arena, call.inst, call);
    for (abi.getCalleePreservedRegs(interface.cc)) |reg| check.returned |= DeadMoves.bitOf(reg);
    return check;
}

pub fn deinit(check: *SlotCheck) void {
    for (&check.scratch) |*scratch| scratch.deinit();
}

fn temp(check: *SlotCheck) Allocator {
    return check.scratch[check.current].allocator();
}

/// Makes room for the next state. The last one stays until this runs again.
fn swap(check: *SlotCheck) void {
    check.current ^= 1;
    _ = check.scratch[check.current].reset(.retain_capacity);
}

pub fn fail(check: *const SlotCheck, index: Index, reason: []const u8) Error {
    print("stack slot check: {s} at MIR instruction {d}\n", .{ reason, index });
    for (index -| 12..@min(index + 4, check.before.instructions.len)) |i| {
        for ([_]*Lower{ check.lower_before, check.lower_after }, [_][]const u8{ "before", " after" }) |lower, name| {
            const result = lower.lowerMir(@intCast(i)) catch continue;
            for (result.insts) |inst| print("{d:6} {s}: {f}\n", .{ i, name, inst });
        }
    }
    return error.SlotCheckFailed;
}

pub fn isChanged(before: Mir, after: Mir, index: Index) bool {
    return before.instructions.items(.tag)[index] != after.instructions.items(.tag)[index] or
        before.instructions.items(.ops)[index] != after.instructions.items(.ops)[index] or
        !std.mem.eql(u8, std.mem.asBytes(&before.instructions.items(.data)[index]), std.mem.asBytes(&after.instructions.items(.data)[index]));
}

/// The slot that an operand accesses. `null` for other memory.
pub fn slotOf(op: Operand) ?Mem {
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

pub fn isThreadLocal(check: *const SlotCheck, op: Operand) bool {
    return switch (op) {
        .mem => |mem| switch (mem.base()) {
            .nav => |nav| check.ip.getNav(nav).resolved.?.@"threadlocal",
            else => false,
        },
        else => false,
    };
}

const Lowered = struct {
    insts: []const Instruction,
    relocs: []const Lower.Reloc,

    /// What is added to the address of the symbol in an operand. It is not in the instruction.
    fn offsetOf(code: Lowered, inst: usize, op: usize) i32 {
        for (code.relocs) |reloc| if (reloc.lowered_inst_index == inst and reloc.op_index == op) return reloc.off;
        return 0;
    }
};

pub fn lowered(check: *SlotCheck, lower: *Lower, index: Index) Error!Lowered {
    return if (lower.lowerMir(index)) |result| .{ .insts = result.insts, .relocs = result.relocs } else |_| check.fail(index, "can not lower");
}

fn findAddressed(check: *SlotCheck) Error!void {
    for (0..check.before.instructions.len) |index| {
        for ((try check.lowered(check.lower_before, @intCast(index))).insts) |inst| {
            const is_address = inst.encoding.mnemonic == .lea;
            for (inst.ops) |op| if (slotOf(op)) |mem| {
                if (is_address or mem.frame != 0 and mem.frame < bits.FrameIndex.named_count) try check.addressed.put(check.arena, mem.frame, {});
            };
        }
    }
}

pub fn findPreds(check: *SlotCheck) Error!void {
    const insts = check.before.instructions;
    for (insts.items(.ops), insts.items(.data)) |op, data| {
        const start = tableOffset(check.before, op, data) orelse continue;
        if (check.isTableStart(start)) try check.table_starts.append(check.arena, start);
    }
    for (insts.items(.tag), insts.items(.ops), insts.items(.data), 0..) |tag, op, data, index| {
        if (jumpTarget(tag, op, data)) |label| try check.addPred(label, @intCast(index));
        // Codegen leaves a zero in the table for a case that can not happen.
        for (check.tableLabels(@intCast(index))) |label| if (label != 0) try check.addPred(label, @intCast(index));
    }
}

fn tableOffset(mir: Mir, op: Mir.Inst.Ops, data: Mir.Inst.Data) ?u32 {
    const mem = Slots.memory(mir.extra, Slots.memoryPayload(op, data) orelse return null);
    return if (mem.info.base == .table) mem.off else null;
}

fn isTableStart(check: *const SlotCheck, offset: u32) bool {
    const entry_size = @divExact(check.lower_before.target.ptrBitWidth(), 8);
    return offset % entry_size == 0 and offset < check.before.table.len * entry_size;
}

/// All labels that the old instruction can lead to through a table: from the offset that it has, up to where
/// another instruction says that a table starts. All of the function if it has a strange offset.
pub fn tableLabels(check: *const SlotCheck, index: Index) []const Index {
    const insts = check.before.instructions;
    const table = check.before.table;
    const start = tableOffset(check.before, insts.items(.ops)[index], insts.items(.data)[index]) orelse return &.{};
    if (!check.isTableStart(start)) return table;
    const entry_size = @divExact(check.lower_before.target.ptrBitWidth(), 8);
    var labels = table[start / entry_size ..];
    for (check.table_starts.items) |other| {
        if (other > start) labels = labels[0..@min(labels.len, (other - start) / entry_size)];
    }
    return labels;
}

fn addPred(check: *SlotCheck, label: Index, from: Index) Error!void {
    const gop = try check.preds.getOrPut(check.arena, label);
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    if (std.mem.findScalar(Index, gop.value_ptr.items, from) == null) try gop.value_ptr.append(check.arena, from);
}

pub fn jumpTarget(tag: Mir.Inst.Tag, op: Mir.Inst.Ops, data: Mir.Inst.Data) ?Index {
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
    var state: ?State = .{ .regs = undefined, .new_regs = undefined };
    for (&state.?.regs, 0..) |*reg, id| reg.* = .init(.{ .kind = .entry, .loc = .{ .reg = @intCast(id) } });
    state.?.new_regs = state.?.regs;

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
        try check.stepBoth(index, &state.?, verify);

        const op = check.before.instructions.items(.ops)[index];
        const tag = check.before.instructions.items(.tag)[index];
        const data = check.before.instructions.items(.data)[index];
        for (check.tableLabels(index)) |label| changed = try check.setEdge(.{ .from = index, .to = label }, state.?) or changed;
        if (jumpTarget(tag, op, data)) |label| changed = try check.setEdge(.{ .from = index, .to = label }, state.?) or changed;
        switch (tag) {
            .ret, .ud => state = null,
            .call => if (!check.calls.get(index).?.returns) {
                state = null;
            },
            .j => if (op != .inst or data.inst.fixes == ._mp) {
                state = null;
            },
            else => {},
        }
    }
    return changed;
}

/// Nothing can be said about code with a call that codegen did not record.
pub fn checkCalls(mir: Mir, calls: []const DeadMoves.Call) Error!void {
    for (mir.instructions.items(.tag), 0..) |tag, index| if (tag == .call) {
        for (calls) |call| {
            if (call.inst == index) break;
        } else {
            print("stack slot check: a call without a list of its registers at MIR instruction {d}\n", .{index});
            return error.SlotCheckFailed;
        }
    };
}

/// Every store to a slot has to end inside of it, or it writes to the slot behind it.
pub fn checkStores(
    gpa: Allocator,
    ip: *const InternPool,
    target: *const std.Target,
    interface: DeadMoves.Interface,
    mir: Mir,
    frame_sizes: []const u31,
) Error!void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var lower_before: Lower = .{ .target = target, .allocator = gpa, .mir = mir, .cc = interface.cc, .src_loc = .unneeded };
    var lower_after = lower_before;
    var check: SlotCheck = try .init(gpa, arena_state.allocator(), ip, interface, &lower_before, &lower_after);
    defer check.deinit();
    for (0..mir.instructions.len) |index| {
        for ((try check.lowered(&lower_before, @intCast(index))).insts) |inst| {
            // The size of an operand of `lea` says nothing, and a multiplication or division only reads its operand.
            if (inst.encoding.mnemonic == .lea) continue;
            switch (kindOf(inst)) {
                .reads, .writes_ax_dx => continue,
                else => {},
            }
            // Everything that writes memory does it with the first operand.
            const mem = slotOf(inst.ops[0]) orelse continue;
            // With an index register the place is not known here, and `slotOf` gives no size.
            if (mem.frame < bits.FrameIndex.named_count or mem.size == 0) continue;
            if (mem.off < 0 or @as(i64, mem.off) + mem.size > frame_sizes[mem.frame]) return check.fail(@intCast(index), "a store behind the end of a slot");
        }
    }
}

fn setEdge(check: *SlotCheck, edge: Edge, state: State) Error!bool {
    const gop = try check.edges.getOrPut(check.arena, edge);
    // `join` looks for slots by their place.
    std.mem.sortUnstable(Slot, state.slots.items, {}, Slot.lessThan);
    if (gop.found_existing and gop.value_ptr.eql(&state)) return false;
    var slots: std.ArrayList(Slot) = if (gop.found_existing) gop.value_ptr.slots else .empty;
    slots.clearRetainingCapacity();
    try slots.appendSlice(check.arena, state.slots.items);
    var computed: std.ArrayList(Computed) = if (gop.found_existing) gop.value_ptr.computed else .empty;
    computed.clearRetainingCapacity();
    try computed.appendSlice(check.arena, state.computed.items);
    gop.value_ptr.* = state;
    gop.value_ptr.slots = slots;
    gop.value_ptr.computed = computed;
    return true;
}

/// Two places have the same value at a label if they do so on every edge that leads there.
fn join(check: *SlotCheck, label: Index, preds: []const Index) Error!?State {
    var states: std.ArrayList(*const State) = .empty;
    if (check.edges.getPtr(.{ .from = fallthrough, .to = label })) |s| try states.append(check.temp(), s);
    for (preds) |from| if (check.edges.getPtr(.{ .from = from, .to = label })) |s| try states.append(check.temp(), s);
    if (states.items.len == 0) return null;

    // The values on each edge, and their name behind the label.
    const Classes = std.array_hash_map.Custom([]const Value, Value, struct {
        pub fn hash(_: @This(), values: []const Value) u32 {
            var hasher: std.hash.Wyhash = .init(0);
            for (values) |value| hasher.update(@ptrCast(&value.key()));
            return @truncate(hasher.final());
        }
        pub fn eql(_: @This(), a: []const Value, b: []const Value, _: usize) bool {
            return for (a, b) |x, y| {
                if (!std.meta.eql(x, y)) break false;
            } else true;
        }
    }, true);
    var classes: Classes = .empty;
    const Namer = struct {
        fn name(c: *SlotCheck, map: *Classes, at: Index, values: []const Value, loc: Loc) Error!Value {
            for (values) |value| if (value.kind == .unknown) return .unknown;
            if (map.get(values)) |value| return value;
            const is_same = for (values[1..]) |value| {
                if (!std.meta.eql(value, values[0])) break false;
            } else values[0].kind != .phi or values[0].inst != at;
            // Nested loops can hand a name around in a circle, where each label in turn has the same value on
            // all edges and gives up its own name. A new name is always right, so then keep it.
            const is_new = !is_same or c.widened.contains(.{ at, loc });
            if (is_new and c.rounds >= widen_round) try c.widened.put(c.arena, .{ at, loc }, {});
            const value: Value = if (is_new) .{ .kind = .phi, .inst = at, .loc = loc } else values[0];
            try map.put(c.temp(), try c.temp().dupe(Value, values), value);
            return value;
        }
    };

    const values = try check.temp().alloc(Value, states.items.len);
    var result: State = .{ .regs = undefined, .new_regs = undefined };
    inline for (.{ "regs", "new_regs" }, .{ 0, Loc.new }) |name, first_reg| for (&@field(result, name), 0..) |*reg, id| {
        var size: u8 = 8;
        var zero_from: u8 = 0;
        var zero_to: u8 = 8;
        for (values, states.items) |*value, s| {
            const from = &@field(s, name)[id];
            value.* = from.value;
            size = @min(size, from.size);
            zero_from = @max(zero_from, from.zero_from);
            zero_to = @min(zero_to, from.zero_to);
        }
        reg.* = .{
            .value = try Namer.name(check, &classes, label, values, .{ .reg = @intCast(first_reg + id) }),
            .size = size,
            .zero_from = if (zero_from < zero_to) zero_from else 8,
            .zero_to = if (zero_from < zero_to) zero_to else 8,
            .whole = whole: {
                for (values, states.items) |*value, s| value.* = @field(s, name)[id].whole;
                break :whole try Namer.name(check, &classes, label, values, .{ .reg = @intCast(Loc.whole + first_reg + id) });
            },
        };
    };
    for (states.items) |s| {
        result.same_flags = result.same_flags and s.same_flags;
        for (&result.same, 0..) |*same, id| same.* = @min(same.*, s.sameBytes(@intCast(id), @intCast(id)));
    }
    for (&result.same_dwords, 0..) |*news, old| for (0..16) |new| {
        for (states.items) |s| {
            if (s.sameBytes(@intCast(old), @intCast(new)) < 4) break;
        } else news.* |= @as(u16, 1) << @intCast(new);
    };
    result.compare();
    // Where a slot has several names, look for the same ones on all edges, and for those of the most bytes.
    for ([_]bool{ true, false }) |by_name| next: for (states.items[0].slots.items) |first| {
        var slot = first;
        for (values, states.items) |*value, s| {
            var best: ?Slot = null;
            var best_score: u32 = 0;
            const start = std.sort.lowerBound(Slot, s.slots.items, first, Slot.comparePlace);
            for (s.slots.items[start..]) |other| {
                if (other.frame != first.frame or other.off != first.off) break;
                const is_first: u32 = @intFromBool(std.meta.eql(other.value, first.value));
                const is_kind: u32 = @intFromBool(other.is_whole == first.is_whole);
                const size: u32 = @min(other.size, first.size);
                const is_size: u32 = @intFromBool(other.size == first.size);
                const score = 1 + is_size + 2 * if (by_name) is_first * 32 + is_kind * 16 + size else size * 4 + is_first * 2 + is_kind;
                // Slots with the same names have to choose the same one, whatever their order is.
                if (score < best_score) continue;
                if (score == best_score) switch (std.mem.order(u32, &other.value.key(), &best.?.value.key())) {
                    .lt => {},
                    // The same name can be there without the zeros above it, too.
                    .eq => if (other.end <= best.?.end) continue,
                    .gt => continue,
                };
                best = other;
                best_score = score;
            }
            const other = best orelse continue :next;
            value.* = other.value;
            if (slot.size != other.size) slot.end = @min(slot.size, other.size);
            slot.size = @min(slot.size, other.size);
            slot.end = @max(slot.size, @min(slot.end, other.end));
            slot.is_whole = slot.is_whole and other.is_whole;
        }
        slot.value = try Namer.name(check, &classes, label, values, .{ .reg = Loc.slot, .frame = slot.frame, .off = slot.off });
        if (slot.value.kind != .unknown) try result.slots.append(check.temp(), slot);
    };
    // The names above are only the same if the same kind of name was found on each edge. So a slot also gets the name of
    // each register that holds its low bytes on all edges, for as many bytes as that is so.
    inline for (.{ "regs", "new_regs" }) |name| for (&@field(result, name), 0..) |*reg, id| {
        if (reg.whole.kind == .unknown) continue;
        next: for (states.items[0].slots.items) |first| {
            var size: u8 = 8;
            for (states.items) |s| {
                var same: u8 = 0;
                const start = std.sort.lowerBound(Slot, s.slots.items, first, Slot.comparePlace);
                for (s.slots.items[start..]) |other| {
                    if (other.frame != first.frame or other.off != first.off) break;
                    same = @max(same, @min(other.end, other.toReg().common(@field(s, name)[id])));
                }
                if (same == 0) continue :next;
                size = @min(size, same);
            }
            try result.slots.append(check.temp(), .{ .frame = first.frame, .off = first.off, .size = size, .end = size, .value = reg.whole, .is_whole = true });
        }
    };
    std.mem.sortUnstable(Slot, result.slots.items, {}, Slot.lessThan);
    var len: usize = 0;
    for (result.slots.items) |slot| {
        if (len > 0 and std.meta.eql(result.slots.items[len - 1], slot)) continue;
        result.slots.items[len] = slot;
        len += 1;
    }
    result.slots.shrinkRetainingCapacity(len);
    next: for (states.items[0].computed.items) |computed| {
        for (states.items[1..]) |s| {
            for (s.computed.items) |other| {
                if (std.meta.eql(computed, other)) break;
            } else continue :next;
        }
        // The names from this label are for other values now.
        if (computed.value.kind == .phi and computed.value.inst == label) continue;
        for (computed.address.terms) |term| if (term.factor != 0 and term.value.kind == .phi and term.value.inst == label) continue :next;
        for (computed.address.frame) |reg| if (reg.kind == .phi and reg.inst == label) continue :next;
        try result.computed.append(check.temp(), computed);
    }
    if (check.rounds >= narrow_round) try check.dropNew(label, &result);
    result.dropComputed();
    return result;
}

/// Drops what was not there in the last round. A slot can have several names, and whether one more exists at the
/// start of a loop can depend on whether it was there at the end. It is always right to know less.
fn dropNew(check: *SlotCheck, label: Index, state: *State) Error!void {
    const gop = try check.narrowed.getOrPut(check.arena, label);
    if (gop.found_existing) {
        const last = gop.value_ptr;
        inline for (.{ &state.slots, &state.computed }, .{ last.slots.items, last.computed.items }) |list, known| {
            var len: usize = 0;
            for (list.items) |item| {
                for (known) |other| {
                    if (std.meta.eql(item, other)) break;
                } else continue;
                list.items[len] = item;
                len += 1;
            }
            list.shrinkRetainingCapacity(len);
        }
    } else gop.value_ptr.* = .{ .regs = undefined, .new_regs = undefined };
    const last = gop.value_ptr;
    last.slots.clearRetainingCapacity();
    try last.slots.appendSlice(check.arena, state.slots.items);
    last.computed.clearRetainingCapacity();
    try last.computed.appendSlice(check.arena, state.computed.items);
}

const Kind = enum { nothing, reads, writes_first, writes_ax_dx, call, anything };

/// What an instruction writes, from the description of each one in the Intel manual.
pub fn kindOf(inst: Instruction) Kind {
    if (inst.prefix == .directive) return .nothing;
    if (inst.prefix != .none and inst.prefix != .lock) return .anything;
    const name = @tagName(inst.encoding.mnemonic);
    const ops_len = for (inst.ops, 0..) |op, i| {
        if (op == .none) break i;
    } else inst.ops.len;
    switch (inst.encoding.mnemonic) {
        .call => return .call,
        .cmp, .@"test", .bt, .ucomiss, .ucomisd, .vucomiss, .vucomisd, .comiss, .comisd, .vcomiss, .vcomisd, .ptest, .vptest, .vtestps, .vtestpd => return .reads,
        .push => return .reads,
        .pop => return .writes_first,
        // Their source is a vector register or memory.
        .cvtss2si, .cvtsd2si, .cvttss2si, .cvttsd2si, .vcvtss2si, .vcvtsd2si, .vcvttss2si, .vcvttsd2si => return .writes_first,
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
        .movq,  .vmovd, .vmovq, .movbe,  .adcx,  .adox,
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

/// Whether the instruction changes rsp without naming it. A call puts it back.
fn movesStack(inst: Instruction) bool {
    return switch (inst.encoding.mnemonic) {
        .push, .pop => true,
        else => false,
    };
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
pub fn regBytes(reg: Register) u8 {
    return switch (reg.size()) {
        .byte, .low_byte, .high_byte => 1,
        .word => 2,
        .dword => 4,
        else => 8,
    };
}

/// `symbol_off` is the offset of the symbol in the second operand.
fn step(check: *SlotCheck, index: Index, state: *State, inst: Instruction, symbol_off: i32) Error!void {
    const kind = kindOf(inst);
    if (movesStack(inst)) state.define(@intCast(Register.rsp.id()), index);
    switch (kind) {
        .nothing, .reads => return,
        .call => {
            for (0..16) |id| if (check.writtenByCall(index) & @as(u16, 1) << @intCast(id) != 0) state.define(@intCast(id), index);
            return;
        },
        .anything => {
            for (0..16) |id| state.define(@intCast(id), index);
            for (inst.ops) |op| if (slotOf(op)) |mem| state.overwrite(.{ .frame = mem.frame, .off = 0, .size = 0 });
            return;
        },
        .writes_first, .writes_ax_dx => {},
    }
    if (kind == .writes_ax_dx) {
        state.define(@intCast(Register.rax.id()), index);
        state.define(@intCast(Register.rdx.id()), index);
        return;
    }
    const mnemonic = inst.encoding.mnemonic;
    if (slotOf(inst.ops[0])) |mem_first| {
        var mem = mem_first;
        switch (mnemonic) {
            // The bit offset can be larger than the operand.
            .btc, .btr, .bts => mem.size = 0,
            else => {},
        }
        state.overwrite(mem);
        if (mnemonic != .mov or mem.size == 0 or mem.size > 8 or check.addressed.contains(mem.frame)) return;
        const id = regId(inst.ops[1]) orelse return;
        if (inst.ops[1].reg.class() == .gphi) return;
        const size: u8 = @intCast(mem.size);
        const whole = state.nameWhole(id, index);
        const reg = state.regs[id];
        const has_low = reg.size > 0 and !std.meta.eql(reg.value, whole);
        try state.slots.append(check.temp(), .{ .frame = mem.frame, .off = mem.off, .size = size, .end = size, .value = whole, .is_whole = has_low });
        if (has_low) try state.slots.append(check.temp(), .{
            .frame = mem.frame,
            .off = mem.off,
            .size = @min(reg.size, size),
            .end = @min(size, if (reg.zero_from <= reg.size) @max(reg.size, reg.zero_to) else reg.size),
            .value = reg.value,
        }) else if (reg.zero_from < size) try state.slots.append(check.temp(), .{
            // The same name, to remember the zeros.
            .frame = mem.frame,
            .off = mem.off,
            .size = reg.zero_from,
            .end = @min(size, reg.zero_to),
            .value = whole,
        });
        state.unify(mem.frame, mem.off);
        try state.nameParts(check.temp(), mem);
        return;
    }
    const id = regId(inst.ops[0]) orelse return;
    const dest = inst.ops[0].reg;
    const dest_size = regBytes(dest);

    if (dest.class() == .general_purpose and (mnemonic == .mov or mnemonic == .movzx)) {
        const old = state.regs[id];
        // Writing the low bytes that a register has already leaves the ones above them, too.
        const can_keep = mnemonic == .mov and (dest_size != 4 or old.zero_from <= 4 and old.zero_to == 8);
        if (regId(inst.ops[1])) |source_id| if (inst.ops[1].reg.class() == .general_purpose) {
            _ = state.nameWhole(source_id, index);
            const source = state.regs[source_id];
            if (can_keep and (id == source_id or old.common(source) >= dest_size)) {
                check.is_kept = true;
                return;
            }
            return state.copy(id, source, regBytes(inst.ops[1].reg), dest_size, index);
        };
        if (slotOf(inst.ops[1])) |mem| if (mem.size > 0 and mem.size <= 8 and !check.addressed.contains(mem.frame)) {
            const size: u8 = @intCast(mem.size);
            state.unify(mem.frame, mem.off);
            if (state.find(mem.frame, mem.off, size)) |slot| {
                if (can_keep) for (state.slots.items) |other| {
                    if (other.frame != mem.frame or other.off != mem.off or other.end < size) continue;
                    if (old.common(other.toReg()) < dest_size) continue;
                    check.is_kept = true;
                    return;
                };
                var source = slot.toReg();
                if (slot.size == 8) source.whole = slot.value;
                // Another name of the slot can know that its upper bytes are zero.
                for (state.slots.items) |other| {
                    if (other.frame != mem.frame or other.off != mem.off or other.size >= source.zero_from or other.end < size) continue;
                    source.zero_from = other.size;
                    source.zero_to = other.end;
                }
                state.copy(id, source, size, dest_size, index);
                // Now these are the low bytes of the register too, under the name that it has where it is stored.
                if (dest_size >= 4) try state.addSlot(check.temp(), .{ .frame = mem.frame, .off = mem.off, .size = size, .end = size, .value = state.regs[id].whole, .is_whole = true });
                return;
            }
            state.define(id, index);
            for (try state.placesOf(check.temp(), mem)) |place|
                try state.slots.append(check.temp(), .{ .frame = place.frame, .off = place.off, .size = size, .end = size, .value = state.regs[id].value });
            try state.slots.append(check.temp(), .{ .frame = mem.frame, .off = mem.off, .size = size, .end = size, .value = state.regs[id].value });
            if (dest_size >= 4) state.regs[id].zero_from = size;
            return;
        };
    }
    // Before the register has its new value, as the address can use the old one.
    const address = if (mnemonic == .lea and dest_size == 8 and !check.isThreadLocal(inst.ops[1]))
        state.addressOf(&state.regs, inst.ops[1].mem, symbol_off)
    else
        null;
    if (mnemonic == .movsx or mnemonic == .movsxd) if (slotOf(inst.ops[1])) |mem| if (mem.size > 0 and mem.size <= 4 and !check.addressed.contains(mem.frame)) {
        const size: u8 = @intCast(mem.size);
        state.unify(mem.frame, mem.off);
        if (state.find(mem.frame, mem.off, size)) |slot| if (State.signExtended(slot.toReg(), size, dest_size)) |reg| {
            state.regs[id] = reg;
            state.same_dwords[id] = 0;
            return;
        };
    };
    if (mnemonic == .movsx or mnemonic == .movsxd) if (regId(inst.ops[1])) |source_id| if (inst.ops[1].reg.class() == .general_purpose) {
        _ = state.nameWhole(source_id, index);
        if (State.signExtended(state.regs[source_id], regBytes(inst.ops[1].reg), dest_size)) |reg| {
            state.regs[id] = reg;
            state.same_dwords[id] = 0;
            return;
        }
    };
    // Writing the low bytes leaves the ones above them.
    const zero_from = if (dest_size < 4 and state.regs[id].zero_to == 8) @max(state.regs[id].zero_from, dest_size) else 8;
    state.define(id, index);
    state.regs[id].zero_from = zero_from;
    if (address) |parts| if (!parts.uses(state.regs[id].value)) {
        if (state.computed.items.len >= 32) state.dropComputed();
        try state.computed.append(check.temp(), .{ .value = state.regs[id].value, .address = parts });
    };
    if (dest_size >= 4) switch (mnemonic) {
        .movzx => state.regs[id].zero_from = operandBytes(inst.ops[1]),
        // zig fmt: off
        .mov, .movbe, .lea, .add, .sub, .@"and", .@"or", .xor, .movd, .vmovd, .movsx, .movsxd, .neg, .not, .imul,
        .shl, .sal, .shr, .sar, .rol, .ror, .shlx, .shrx, .sarx, .rorx,
        // zig fmt: on
        => state.regs[id].zero_from = dest_size,
        else => {},
    };
}

/// Without r12 to r15, which every callee preserves, and the registers of the frame.
pub fn writtenByCall(check: *const SlotCheck, index: Index) u16 {
    // Only the new code could have a call where there was none, and then nothing is left of the registers.
    return if (check.calls.get(index)) |call| call.writes else all_regs;
}

/// Goes over an instruction in the old and in the new code, with the state in front of it.
fn stepBoth(check: *SlotCheck, index: Index, state: *State, verify: bool) Error!void {
    const code_before = try check.lowered(check.lower_before, index);
    const code_after = try check.lowered(check.lower_after, index);
    const before = code_before.insts;
    const after = code_after.insts;
    state.compare();

    if (verify) try check.verifyMir(index, before.len);
    if (before.len == 1 and after.len == 0) {
        const old = before[0];
        if (verify) try check.verifyMissing(index, state, old, code_before.offsetOf(0, 1));
        check.is_kept = false;
        for (old.ops) |op| if (slotOf(op)) |mem| try state.spread(check.temp(), mem);
        state.nameAddress(index, old);
        try check.step(index, state, old, code_before.offsetOf(0, 1));
        if (!check.is_kept) if (regId(old.ops[0])) |id| {
            state.same[id] = 0;
        };
        if (flagsOf(old).writes != .none) state.same_flags = false;
    } else if (before.len == 1 and after.len == 1 and isExtendingLoad(before[0], after[0]) and !check.isThreadLocal(before[0].ops[1])) {
        for (before[0].ops) |op| if (slotOf(op)) |mem| try state.spread(check.temp(), mem);
        if (verify) try check.verifyLoad(index, state, before[0].ops[1], after[0].ops[1], code_before.offsetOf(0, 1), code_after.offsetOf(0, 1));
        try check.stepExtendingLoad(index, state, before[0], after[0], code_before.offsetOf(0, 1));
    } else {
        if (before.len != after.len) return check.fail(index, "another number of instructions");
        for (before, after, 0..) |old, new, i| {
            for (old.ops) |op| if (slotOf(op)) |mem| try state.spread(check.temp(), mem);
            state.nameAddress(index, old);
            state.nameAddress(index, new);
            if (verify) {
                try check.verifyReads(index, state, old, new);
                for (old.ops, new.ops, 0..) |old_op, new_op, op| if (old_op == .mem and new_op == .mem)
                    try check.verifyMem(index, state, old_op, new_op, code_before.offsetOf(i, op), code_after.offsetOf(i, op));
            }
            for (old.ops) |op| if (check.isThreadLocal(op)) {
                // Becomes more instructions and maybe a call when it is emitted.
                for (0..16) |id| {
                    state.define(@intCast(id), index);
                    state.same_dwords = @splat(0);
                    state.new_regs[id] = .{ .value = state.regs[id].value, .size = state.same[id] };
                }
            };
            if (hasOtherResult(old, new)) {
                try check.stepOtherResult(index, state, old, new, code_before.offsetOf(i, 1));
                continue;
            }
            const stored = check.storedBytes(state, old, new);
            try check.step(index, state, old, code_before.offsetOf(i, 1));
            stepNew(state, new, check.writtenByCall(index));
            // `step` named the slot like the register of the old code.
            if (stored > 0) state.nameStored(regId(old.ops[1]).?, regId(new.ops[1]).?, stored);
        }
    }
    if (verify) for (0..16) |id| {
        if (check.variables & @as(u16, 1) << @intCast(id) != 0 and state.sameBytes(@intCast(id), @intCast(id)) < 8)
            return check.fail(index, "a register with a variable has another value");
    };
}

/// How many bytes both store from registers to the same slot, if those bytes are the same. Otherwise 0.
fn storedBytes(check: *const SlotCheck, state: *const State, old: Instruction, new: Instruction) u8 {
    if (old.encoding.mnemonic != .mov or new.encoding.mnemonic != .mov) return 0;
    const mem = slotOf(old.ops[0]) orelse return 0;
    if (!std.meta.eql(@as(?Mem, mem), slotOf(new.ops[0]))) return 0;
    if (mem.size == 0 or mem.size > 8 or check.addressed.contains(mem.frame)) return 0;
    for ([_]Operand{ old.ops[1], new.ops[1] }) |op| if (op != .reg or op.reg.class() != .general_purpose) return 0;
    if (state.sameBytes(regId(old.ops[1]).?, regId(new.ops[1]).?) < mem.size) return 0;
    return @intCast(mem.size);
}

/// Whether a load of a few bytes became one that also extends them, maybe into another register.
fn isExtendingLoad(old: Instruction, new: Instruction) bool {
    if (old.prefix != .none or new.prefix != .none) return false;
    switch (old.encoding.mnemonic) {
        .mov, .movzx => {},
        else => return false,
    }
    switch (new.encoding.mnemonic) {
        .movzx, .movsx, .movsxd => {},
        else => return false,
    }
    for ([_]Instruction{ old, new }) |inst| {
        if (inst.ops[0] != .reg or inst.ops[0].reg.class() != .general_purpose or inst.ops[1] != .mem) return false;
        switch (operandBytes(inst.ops[1])) {
            1, 2, 4 => {},
            else => return false,
        }
    }
    if (old.encoding.mnemonic == .mov and regBytes(old.ops[0].reg) != operandBytes(old.ops[1])) return false;
    // Otherwise, this is the same instruction.
    return regBytes(new.ops[0].reg) >= 4 and
        (old.encoding.mnemonic != new.encoding.mnemonic or old.ops[0].reg != new.ops[0].reg);
}

/// Another register can have the result in the new code, and the one from the old code is not written there.
/// An extension of the result in the old code gets the same name as this.
fn stepExtendingLoad(check: *SlotCheck, index: Index, state: *State, old: Instruction, new: Instruction, symbol_off: i32) Error!void {
    const old_id = regId(old.ops[0]).?;
    const new_id = regId(new.ops[0]).?;
    check.is_kept = false;
    try check.step(index, state, old, symbol_off);
    if (!check.is_kept) state.same[old_id] = 0;

    _ = state.nameWhole(old_id, index);
    const source = state.regs[old_id];
    const size = operandBytes(new.ops[1]);
    const dest_size = regBytes(new.ops[0].reg);
    const name: Value = .{ .kind = .def, .inst = index, .loc = .{ .reg = Loc.new + @as(u8, new_id) } };
    const reg: ?Reg = if (new.encoding.mnemonic == .movzx)
        state.copied(source, size, dest_size, name)
    else
        State.signExtended(source, size, dest_size);
    if (reg == null) state.retire(name);
    state.new_regs[new_id] = reg orelse .init(name);
    state.same[new_id] = 0;
    for (&state.same_dwords) |*news| news.* &= ~(@as(u16, 1) << new_id);
}

/// Whether the same instruction writes another general purpose register.
fn hasOtherResult(old: Instruction, new: Instruction) bool {
    if (kindOf(old) != .writes_first) return false;
    const old_id = regId(old.ops[0]) orelse return false;
    const new_id = regId(new.ops[0]) orelse return false;
    return old_id != new_id;
}

/// The result in the old code gets a name, and the register of the new code has it too.
fn stepOtherResult(check: *SlotCheck, index: Index, state: *State, old: Instruction, new: Instruction, symbol_off: i32) Error!void {
    const old_id = regId(old.ops[0]).?;
    const new_id = regId(new.ops[0]).?;
    const size = regBytes(old.ops[0].reg);
    // The other bytes stay as they were in each of them.
    const same = if (size >= 4) 8 else @max(size, state.sameBytes(old_id, new_id));
    check.is_kept = false;
    try check.step(index, state, old, symbol_off);
    if (!check.is_kept) state.same[old_id] = 0;
    _ = state.nameWhole(old_id, index);
    const result = state.regs[old_id];
    // Only zeros among the bytes that both instructions wrote are in the other register too.
    const has_zeros = result.zero_from < @min(result.zero_to, size);
    const zero_from = if (has_zeros) result.zero_from else 8;
    const zero_to = if (has_zeros) @min(result.zero_to, size) else 8;
    state.new_regs[new_id] = if (same == 8)
        result
    else if (same > size)
        .{ .value = result.whole, .size = same }
    else
        .{ .value = result.value, .size = @min(result.size, size), .zero_from = zero_from, .zero_to = zero_to };
    state.same[new_id] = 0;
    for (&state.same_dwords) |*news| news.* &= ~(@as(u16, 1) << new_id);
    if (flagsOf(new).writes == .all) state.same_flags = true;
}

/// Follows an instruction in the new code, after `step` did so in the old code. It had the same inputs in both.
fn stepNew(state: *State, inst: Instruction, written_by_call: u16) void {
    const flags = flagsOf(inst);
    if (flags.writes == .all) state.same_flags = true;
    if (movesStack(inst)) state.wrote(@intCast(Register.rsp.id()), 8);
    const rax: u4 = @intCast(Register.rax.id());
    const rdx: u4 = @intCast(Register.rdx.id());
    switch (kindOf(inst)) {
        .nothing, .reads => {},
        .call => for (0..16) |id| if (written_by_call & @as(u16, 1) << @intCast(id) != 0) state.wrote(@intCast(id), 8),
        // What is not the same can stay so.
        .anything => for (0..16) |id| state.wrote(@intCast(id), 0),
        .writes_ax_dx => switch (inst.encoding.mnemonic) {
            .cbw => state.wrote(rax, 2),
            .cwde, .cdqe => state.wrote(rax, 8),
            .cwd => state.wrote(rdx, 2),
            .cdq, .cqo => state.wrote(rdx, 8),
            else => switch (operandBytes(inst.ops[0])) {
                1 => state.wrote(rax, 2),
                2 => for ([_]u4{ rax, rdx }) |id| state.wrote(id, 2),
                4, 8 => for ([_]u4{ rax, rdx }) |id| state.wrote(id, 8),
                else => {},
            },
        },
        .writes_first => {
            const id = regId(inst.ops[0]) orelse return;
            const reg = inst.ops[0].reg;
            state.wrote(id, if (reg.class() == .gphi) 0 else if (regBytes(reg) >= 4) 8 else regBytes(reg));
        },
    }
    // `step` gives both of these a new name.
    if (kindOf(inst) == .writes_ax_dx) for ([_]u4{ rax, rdx }) |id| state.wrote(id, 0);
}

/// 0 if it is not known.
pub fn operandBytes(op: Operand) u8 {
    return switch (op) {
        .reg => |reg| regBytes(reg),
        .mem => |mem| switch (mem) {
            .sib => |sib| switch (sib.ptr_size) {
                .low_byte, .high_byte, .byte => 1,
                .word => 2,
                .dword => 4,
                .qword => 8,
                else => 0,
            },
            else => 0,
        },
        else => 0,
    };
}

const Flags = struct {
    reads: bool,
    /// `some` if any of the flags can stay as they were.
    writes: enum { none, some, all },
};

pub fn flagsOf(inst: Instruction) Flags {
    if (inst.prefix == .directive) return .{ .reads = false, .writes = .none };
    // String instructions read only the direction, which nothing changes.
    if (inst.prefix != .none and inst.prefix != .lock) return .{ .reads = false, .writes = .some };
    const name = @tagName(inst.encoding.mnemonic);
    return switch (inst.encoding.mnemonic) {
        .mov, .movzx, .movsx, .movsxd, .lea, .not, .bswap, .push, .pop, .jmp, .nop => .{ .reads = false, .writes = .none },
        .add, .sub, .cmp, .@"test", .@"and", .@"or", .xor, .neg, .ucomiss, .ucomisd, .vucomiss, .vucomisd => .{ .reads = false, .writes = .all },
        .adc, .sbb => .{ .reads = true, .writes = .all },
        .rcl, .rcr, .adcx, .adox => .{ .reads = true, .writes = .some },
        .call, .ret => .{ .reads = false, .writes = .all },
        else => if (std.mem.startsWith(u8, name, "cmov") or std.mem.startsWith(u8, name, "set") or name[0] == 'j')
            .{ .reads = true, .writes = .none }
        else if (std.mem.find(u8, name, "mov") != null)
            .{ .reads = false, .writes = .none }
        else
            .{ .reads = kindOf(inst) == .anything, .writes = .some },
    };
}

/// Whether the result and the flags are those of zero, whatever is in the register.
pub fn isZeroing(inst: Instruction) bool {
    return switch (inst.encoding.mnemonic) {
        .xor, .sub => inst.ops[1] == .reg and inst.ops[0] == .reg and inst.ops[0].reg == inst.ops[1].reg and
            inst.ops[0].reg.class() == .general_purpose and regBytes(inst.ops[0].reg) >= 4,
        else => false,
    };
}

/// Whether both operands of an instruction in the old code are registers with the same value.
fn hasEqualOperands(state: *const State, inst: Instruction) bool {
    const a = regId(inst.ops[0]) orelse return false;
    const b = regId(inst.ops[1]) orelse return false;
    if (inst.ops[0].reg.class() != .general_purpose or inst.ops[1].reg.class() != .general_purpose) return false;
    const size = regBytes(inst.ops[0].reg);
    return regBytes(inst.ops[1].reg) == size and state.regs[a].common(state.regs[b]) >= size;
}

/// Whether the old value of the first operand does not matter. Its upper bytes stay if it has less than 4.
pub fn overwritesFirst(inst: Instruction) bool {
    const name = @tagName(inst.encoding.mnemonic);
    return switch (inst.encoding.mnemonic) {
        // zig fmt: off
        .mov, .movbe, .movzx, .movsx, .movsxd, .lea, .pop, .lzcnt, .tzcnt, .popcnt, .andn, .bextr, .blsi, .blsr, .blsmsk, .bzhi,
        .pdep, .pext, .shlx, .shrx, .sarx, .rorx, .movd, .movq, .vmovd, .vmovq => true,
        // zig fmt: on
        .imul => inst.ops[2] != .none,
        .xor, .sub => isZeroing(inst),
        else => std.mem.startsWith(u8, name, "set"),
    };
}

/// MIR that lowers to nothing or to jumps has more in it than the instructions show.
fn verifyMir(check: *SlotCheck, index: Index, lowered_len: usize) Error!void {
    const old = check.before.instructions.get(index);
    const new = check.after.instructions.get(index);
    if (lowered_len == 0 or old.tag == .pseudo) {
        if (isChanged(check.before, check.after, index)) return check.fail(index, "another pseudo instruction");
    }
    switch (old.ops) {
        // The address is not in the lowered instruction.
        .nav, .uav, .lazy_sym, .extern_func => if (isChanged(check.before, check.after, index)) return check.fail(index, "another symbol"),
        else => if (old.tag == .j) if (Slots.memoryPayload(old.ops, old.data)) |payload| {
            const old_mem = Slots.memory(check.before.extra, payload);
            const new_mem = Slots.memory(check.after.extra, Slots.memoryPayload(new.ops, new.data) orelse
                return check.fail(index, "another kind of jump"));
            // Neither is where the entries of a table start.
            if (old_mem.info.base == .table and (new_mem.info.base != .table or old_mem.off != new_mem.off))
                return check.fail(index, "another table");
        },
    }
    if (jumpTarget(old.tag, old.ops, old.data) != jumpTarget(new.tag, new.ops, new.data)) return check.fail(index, "a jump to elsewhere");
}

/// Checks that an instruction which is gone did nothing but to write a register or a slot.
fn verifyMissing(check: *SlotCheck, index: Index, state: *const State, old: Instruction, symbol_off: i32) Error!void {
    if (old.prefix != .none or kindOf(old) != .writes_first or old.encoding.mnemonic == .pop) return check.fail(index, "a missing instruction");
    if (slotOf(old.ops[0])) |mem| {
        if (check.addressed.contains(mem.frame)) return check.fail(index, "a missing store to memory with an address");
        if (mem.frame < bits.FrameIndex.named_count) return check.fail(index, "a missing store to a named frame");
        const name = @tagName(old.encoding.mnemonic);
        if (std.mem.find(u8, name, "mov") == null and !std.mem.startsWith(u8, name, "set"))
            return check.fail(index, "a missing instruction that does more than to store");
        return check.verifyDeadStore(index, mem);
    }
    const id = regId(old.ops[0]) orelse return check.fail(index, "a missing write to something else than a register");
    // Lowered code finds slots through them.
    if (id == Register.rsp.id() or id == Register.rbp.id()) return check.fail(index, "a missing write to a register of the frame");
    if (old.encoding.mnemonic != .lea) for (old.ops) |op| {
        if (op == .mem and slotOf(op) == null and !isInConstant(state, op.mem, symbol_off))
            return check.fail(index, "a missing load of memory with an address");
    };
}

/// Whether the address is that of a constant without a name, plus a number. Such a load does not fail and is not volatile.
fn isInConstant(state: *const State, mem: Instruction.Memory, symbol_off: i32) bool {
    const address = state.addressOf(&state.regs, mem, symbol_off) orelse return false;
    for (address.terms) |term| if (term.factor != 0) return false;
    return address.base == .uav;
}

/// Checks that an instruction reads the same values as before, and has the same effects.
fn verifyReads(check: *SlotCheck, index: Index, state: *const State, old: Instruction, new: Instruction) Error!void {
    if (old.encoding.mnemonic != new.encoding.mnemonic or old.prefix != new.prefix) return check.fail(index, "another instruction");
    const kind = kindOf(old);
    const flags = flagsOf(old);
    if (flags.reads and !state.same_flags) return check.fail(index, "other flags");
    if (old.prefix == .directive) return;

    const mnemonic = old.encoding.mnemonic;
    const reads: u16 = switch (kind) {
        .anything => switch (mnemonic) {
            .ret => check.returned,
            .ud2 => 0,
            // The operands are checked below.
            else => all_regs & ~check.unnamed,
        },
        .call => check.calls.get(index).?.reads,
        else => if (mnemonic == .ret) check.returned else 0,
    };
    for (0..16) |id| if (reads & @as(u16, 1) << @intCast(id) != 0) {
        try check.verifyReg(index, state, @intCast(id), @intCast(id), 8);
    };
    const rax: u4 = @intCast(Register.rax.id());
    const rdx: u4 = @intCast(Register.rdx.id());
    if (kind == .writes_ax_dx) {
        const size = operandBytes(old.ops[0]);
        try check.verifyReg(index, state, rax, rax, switch (mnemonic) {
            .cbw => 1,
            .cwde, .cwd => 2,
            .cdqe, .cdq => 4,
            .cqo => 8,
            // A division of bytes divides ax.
            .div, .idiv => if (size == 0) 8 else @max(size, 2),
            else => if (size == 0) 8 else size,
        });
        if ((mnemonic == .div or mnemonic == .idiv) and size != 1) try check.verifyReg(index, state, rdx, rdx, if (size == 0) 8 else size);
    }

    // Then it does not matter which value the new code has there.
    const is_zero = isZeroing(new) and hasEqualOperands(state, old);
    for (old.ops, new.ops, 0..) |old_op, new_op, i| {
        const is_written = i == 0 and kind == .writes_first;
        const is_read = !is_zero and (!is_written or !overwritesFirst(old));
        switch (old_op) {
            .none, .imm, .bytes => if (!std.meta.eql(old_op, new_op)) return check.fail(index, "another operand"),
            .reg => |old_reg| {
                if (new_op != .reg) return check.fail(index, "a different kind of operand");
                const new_reg = new_op.reg;
                const old_id = regId(old_op);
                const new_id = regId(new_op);
                if (old_id == null or new_id == null or old_reg.class() == .gphi or new_reg.class() == .gphi) {
                    if (old_reg != new_reg) return check.fail(index, "another register");
                }
                if (is_written and old_id != new_id) for ([_]Register{ .rsp, .rbp }) |frame_reg| {
                    // Lowered code finds slots through them.
                    if (old_id.? == frame_reg.id() or new_id.? == frame_reg.id()) return check.fail(index, "another register of the frame");
                };
                if (regBytes(old_reg) != regBytes(new_reg)) return check.fail(index, "a register of another size");
                if (overwritesFirst(old) and i == 1 and old.ops[0] == .reg and old_reg == old.ops[0].reg and
                    (mnemonic == .xor or mnemonic == .sub))
                {
                    if (new.ops[0].reg != new_reg) return check.fail(index, "a register that is not zero");
                    continue;
                }
                if (!is_read) continue;
                try check.verifyReg(index, state, old_id orelse continue, new_id.?, switch (mnemonic) {
                    // These can leave their first operand as it was.
                    .bsf, .bsr => if (i == 0 and regBytes(old_reg) >= 4) 8 else regBytes(old_reg),
                    else => if (old_reg.class() == .gphi) 2 else regBytes(old_reg),
                });
            },
            .mem => switch (new_op) {
                // `verifyMem` compares them if they are not slots.
                .mem => {
                    const old_slot = slotOf(old_op);
                    const new_slot = slotOf(new_op);
                    if (old_slot != null and new_slot != null and !std.meta.eql(old_slot, new_slot)) {
                        if (is_written or kind == .anything or kind == .call) return check.fail(index, "a write to another slot");
                        try check.verifySlots(index, state, old_slot.?, new_slot.?);
                    }
                },
                .reg => |new_reg| {
                    const mem = slotOf(old_op) orelse return check.fail(index, "a register instead of memory that is not a slot");
                    if (new_reg.class() != .general_purpose or regBytes(new_reg) != mem.size) return check.fail(index, "a register of another size");
                    if (is_written) return check.fail(index, "a write to a register instead of memory");
                    try check.verifySame(index, state, regId(new_op).?, mem);
                },
                else => return check.fail(index, "a different kind of operand"),
            },
        }
    }
}

/// Checks that an operand in memory which is only read has the same bytes as before.
fn verifyLoad(check: *SlotCheck, index: Index, state: *const State, old: Operand, new: Operand, old_off: i32, new_off: i32) Error!void {
    if (slotOf(old)) |old_slot| if (slotOf(new)) |new_slot| {
        if (!std.meta.eql(old_slot, new_slot)) return check.verifySlots(index, state, old_slot, new_slot);
    };
    try check.verifyMem(index, state, old, new, old_off, new_off);
}

/// Checks that a read of `new` gets the same bytes as one of `old` did.
fn verifySlots(check: *SlotCheck, index: Index, state: *const State, old: Mem, new: Mem) Error!void {
    if (check.addressed.contains(old.frame) or check.addressed.contains(new.frame)) return check.fail(index, "another slot, and one has an address");
    if (old.size == 0 or old.size > 8 or old.size != new.size) return check.fail(index, "another slot, with an unknown size");
    for (state.slots.items) |a| {
        for (state.slots.items) |b| if (State.isCopyOf(a, old, b, new.frame) == new.off) return;
        if (a.frame != old.frame or a.off != old.off or a.end < old.size) continue;
        for (state.slots.items) |b| {
            if (b.frame != new.frame or b.off != new.off or b.end < new.size) continue;
            if (a.toReg().common(b.toReg()) >= old.size) return;
        }
    }
    for (state.slots.items) |slot| if (slot.frame == old.frame or slot.frame == new.frame) print("{f}\n", .{slot});
    check.printEdges(index, null, &.{ old, new });
    return check.fail(index, "another slot with another value");
}

/// Checks that both operands are the same memory. `verifySlots` did so for two different slots.
fn verifyMem(check: *SlotCheck, index: Index, state: *const State, old_op: Operand, new_op: Operand, old_off: i32, new_off: i32) Error!void {
    if (slotOf(old_op)) |old_slot| if (slotOf(new_op)) |new_slot| {
        if (!std.meta.eql(old_slot, new_slot)) return;
    };
    const old = old_op.mem;
    const new = new_op.mem;
    if (std.meta.activeTag(old) != std.meta.activeTag(new)) return check.fail(index, "another kind of address");
    const old_sib = switch (old) {
        .sib => |sib| sib,
        else => return if (!std.meta.eql(old, new)) check.fail(index, "another address"),
    };
    const new_sib = new.sib;
    if (old_sib.ptr_size != new_sib.ptr_size) return check.fail(index, "memory of another size");
    if (state.addressOf(&state.regs, old, old_off)) |old_address| if (state.addressOf(&state.new_regs, new, new_off)) |new_address| {
        if (std.meta.eql(old_address, new_address)) return;
    };
    if (old_sib.scale_index.scale != 0 and old_sib.scale_index.scale == new_sib.scale_index.scale) {
        // An index can have no name in common while the base comes from another instruction.
        const old_id = regId(.{ .reg = old_sib.scale_index.index });
        const new_id = regId(.{ .reg = new_sib.scale_index.index });
        if (old_id != null and new_id != null and old_sib.scale_index.index.size() == new_sib.scale_index.index.size() and
            state.sameBytes(old_id.?, new_id.?) == 8)
        {
            var old_rest = old;
            var new_rest = new;
            old_rest.sib.scale_index.scale = 0;
            new_rest.sib.scale_index.scale = 0;
            if (state.addressOf(&state.regs, old_rest, old_off)) |old_address| if (state.addressOf(&state.new_regs, new_rest, new_off)) |new_address| {
                if (std.meta.eql(old_address, new_address)) return;
            };
        }
    }
    // The registers can have no name in common and still be the same.
    if (old_sib.disp != new_sib.disp or old_off != new_off or old_sib.scale_index.scale != new_sib.scale_index.scale or
        std.meta.activeTag(old_sib.base) != std.meta.activeTag(new_sib.base)) return check.fail(index, "another address");
    switch (old_sib.base) {
        .reg => |reg| try check.verifyAddressReg(index, state, reg, new_sib.base.reg),
        else => if (!std.meta.eql(old_sib.base, new_sib.base)) return check.fail(index, "another base"),
    }
    if (old_sib.scale_index.scale != 0) try check.verifyAddressReg(index, state, old_sib.scale_index.index, new_sib.scale_index.index);
}

fn verifyAddressReg(check: *SlotCheck, index: Index, state: *const State, old: Register, new: Register) Error!void {
    const old_id = regId(.{ .reg = old });
    const new_id = regId(.{ .reg = new });
    if (old_id == null or new_id == null) return if (old != new) check.fail(index, "another register in an address");
    if (old.size() != new.size()) return check.fail(index, "a register of another size in an address");
    if (new_id.? == Register.rsp.id() and old_id.? != new_id.?) return check.fail(index, "the stack pointer in an address");
    try check.verifyReg(index, state, old_id.?, new_id.?, 8);
}

/// Checks that the low bytes of `new` in the new code are those of `old` in the old code.
fn verifyReg(check: *SlotCheck, index: Index, state: *const State, old: u4, new: u4, size: u8) Error!void {
    if (state.sameBytes(old, new) >= size or state.sameInSlot(state.regs[old], state.new_regs[new], size)) return;
    print("old register {d}: {f}, new register {d}: {f}, {d} bytes are the same\n", .{ old, state.regs[old], new, state.new_regs[new], state.sameBytes(old, new) });
    return check.fail(index, "a register with another value");
}

fn verifySame(check: *const SlotCheck, index: Index, state: *const State, id: u4, mem: Mem) Error!void {
    if (check.addressed.contains(mem.frame)) return check.fail(index, "memory with an address is read from a register");
    const reg = state.new_regs[id];
    if (state.isInSlot(reg, mem)) return;
    print("register {d}: {f}\n", .{ id, reg });
    for (state.slots.items) |slot| if (slot.frame == mem.frame) print("{f}\n", .{slot});
    check.printEdges(index, id, &.{mem});
    return check.fail(index, "the register does not hold the value of the slot");
}

/// The closest label shows where they became different.
fn printEdges(check: *const SlotCheck, index: Index, id: ?u4, mems: []const Mem) void {
    var label = index;
    while (label > 0 and !check.preds.contains(label)) label -= 1;
    var it = check.edges.iterator();
    while (it.next()) |entry| if (entry.key_ptr.to == label) {
        print("edge to {d} from {d}\n", .{ label, entry.key_ptr.from });
        if (id) |reg| print("  register {f}\n", .{entry.value_ptr.new_regs[reg]});
        for (entry.value_ptr.slots.items) |slot| for (mems) |mem| if (slot.frame == mem.frame) print("  {f}\n", .{slot});
    };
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
            // The table is the same as before.
            try todo.appendSlice(check.temp(), check.tableLabels(index));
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
            .pseudo_dbg_arg_fa, .pseudo_dbg_var_fa, .pseudo_dbg_arg_pfa, .pseudo_dbg_var_pfa => {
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
        for ((try check.lowered(check.lower_after, @intCast(index))).insts) |inst| for (inst.ops, 0..) |inst_op, i| {
            const mem = slotOf(inst_op) orelse continue;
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

pub fn findVariables(check: *SlotCheck) void {
    const insts = check.before.instructions;
    for (insts.items(.ops), insts.items(.data)) |op, data| switch (op) {
        .pseudo_dbg_arg_ro, .pseudo_dbg_var_ro => check.addVariable(data.ro.reg),
        .pseudo_dbg_arg_m, .pseudo_dbg_var_m => {
            const mem = Slots.memory(check.before.extra, data.x.payload);
            if (mem.info.base == .reg) check.addVariable(@fromBackingInt(@intCast(mem.base)));
            if (mem.info.mod == .rm) check.addVariable(mem.info.index);
        },
        else => {},
    };
}

fn addVariable(check: *SlotCheck, reg: Register) void {
    if (reg != .none) if (regId(.{ .reg = reg })) |id| {
        check.variables |= @as(u16, 1) << id;
    };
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
const abi = @import("abi.zig");
const bits = @import("bits.zig");
const Addresses = @import("Addresses.zig");
const DeadMoves = @import("DeadMoves.zig");
const encoder = @import("encoder.zig");
const InternPool = @import("../../InternPool.zig");
const Lower = @import("Lower.zig");
const Mir = @import("Mir.zig");
const Slots = @import("Slots.zig");
const std = @import("std");
/// The tests expect errors.
const print = if (@import("builtin").is_test) ignore else std.debug.print;

fn ignore(comptime _: []const u8, _: anytype) void {}

pub const Test = struct {
    insts: std.MultiArrayList(Mir.Inst) = .empty,
    extra: std.ArrayList(u32) = .empty,

    const gpa = std.testing.allocator;
    pub const slot: bits.FrameIndex = @fromBackingInt(bits.FrameIndex.named_count);
    pub const other_slot: bits.FrameIndex = @fromBackingInt(bits.FrameIndex.named_count + 1);

    pub const Line = union(enum) {
        load: struct { Register, bits.Memory },
        store: struct { bits.Memory, Register },
        /// Stores this number.
        fill: struct { bits.Memory, u32 },
        load_extended: struct { Mir.Inst.Tag, Register, bits.Memory },
        /// A load with other fixes.
        load_fixed: struct { Mir.Inst.Tag, Mir.Inst.Fixes, Register, bits.Memory },
        extend: struct { Mir.Inst.Tag, Register, Register },
        lea: struct { Register, bits.Memory },
        /// Adds a register to memory.
        add_store: struct { Mir.Inst.Fixes, bits.Memory, Register },
        /// Multiplies rax with it.
        multiply: bits.Memory,
        vector_store: struct { Mir.Inst.Tag, Mir.Inst.Fixes, bits.Memory, Register },
        vector_two: struct { Mir.Inst.Tag, Mir.Inst.Fixes, Register, Register },
        vector_three: struct { Mir.Inst.Tag, Mir.Inst.Fixes, Register, Register, Register },
        vector_three_load: struct { Mir.Inst.Tag, Mir.Inst.Fixes, Register, Register, bits.Memory },
        /// Multiplies polynomials.
        vector_product_load: struct { Register, Register, bits.Memory },
        /// Stores two or four `f32` as `f16`.
        store_halves: struct { bits.Memory, Register },
        /// Multiplies the memory with a number.
        multiply_number: struct { Register, bits.Memory, u8 },
        /// Copies one number of the second register, and clears those in the mask.
        insert: struct { Register, Register, u8 },
        move: struct { Register, Register },
        number: struct { Mir.Inst.Tag, Register, u32 },
        /// Sets or changes one bit.
        bit: struct { Mir.Inst.Fixes, Register, u32 },
        two: struct { Mir.Inst.Tag, Register, Register },
        shift: struct { Mir.Inst.Fixes, Register, Register },
        /// Finds the highest bit that is set.
        scan: struct { Register, Register },
        add_load: struct { Register, bits.Memory },
        set: Register,
        set_store: bits.Memory,
        /// Makes an integer from the `f32` in memory.
        convert: struct { Register, bits.Memory },
        push: Register,
        pop: Register,
        /// Goes to this line if a flag is set, or always.
        jump: struct { Mir.Inst.Fixes, Index },
        /// Goes to where an entry of the table says.
        table_jump: bits.Memory,
        /// The same with distances, whose address needs this register.
        distance_jump: struct { Register, bits.Memory },
        call,
        /// Uses no register that calls preserve.
        call_r10,
        /// Uses registers without naming them.
        cpuid,
        variable: Register,
        dead,
        /// The two that are at the end of a function. The first one restores `saved`.
        restore,
        /// All registers in a list, by their place in that of the convention.
        push_all: u32,
        pop_all: u32,
        /// Moves rsp down.
        alloc: u32,
        /// Aligns rsp to this.
        align_stack: u32,
        cfi,
        /// A debug marker that makes no code.
        marker,
        ret,
    };

    const saved = abi.getCalleePreservedRegs(.auto)[0];

    pub fn init(lines: []const Line) !Test {
        var code: Test = .{};
        errdefer code.deinit();
        for (lines) |line| try code.insts.append(gpa, switch (line) {
            .load => |x| .{ .tag = .mov, .ops = .rm, .data = .{ .rx = .{ .r1 = x[0], .payload = try code.add(x[1]) } } },
            .store => |x| .{ .tag = .mov, .ops = .mr, .data = .{ .rx = .{ .r1 = x[1], .payload = try code.add(x[0]) } } },
            .fill => |x| fill: {
                const payload: u32 = @intCast(code.extra.items.len);
                try code.extra.append(gpa, x[1]);
                _ = try code.add(x[0]);
                break :fill .{ .tag = .mov, .ops = .mi_u, .data = .{ .x = .{ .payload = payload } } };
            },
            .load_extended => |x| .{ .tag = x[0], .ops = .rm, .data = .{ .rx = .{ .fixes = extensionFixes(x[0], byteSize(x[2])), .r1 = x[1], .payload = try code.add(x[2]) } } },
            .load_fixed => |x| .{ .tag = x[0], .ops = .rm, .data = .{ .rx = .{ .fixes = x[1], .r1 = x[2], .payload = try code.add(x[3]) } } },
            .extend => |x| .{ .tag = x[0], .ops = .rr, .data = .{ .rr = .{ .fixes = extensionFixes(x[0], Slots.byteSize(x[2].size())), .r1 = x[1], .r2 = x[2] } } },
            .lea => |x| .{ .tag = .lea, .ops = .rm, .data = .{ .rx = .{ .r1 = x[0], .payload = try code.add(x[1]) } } },
            .add_store => |x| .{ .tag = .add, .ops = .mr, .data = .{ .rx = .{ .fixes = x[0], .r1 = x[2], .payload = try code.add(x[1]) } } },
            .multiply => |mem| .{ .tag = .mul, .ops = .m, .data = .{ .x = .{ .payload = try code.add(mem) } } },
            .vector_store => |x| .{ .tag = x[0], .ops = .mr, .data = .{ .rx = .{ .fixes = x[1], .r1 = x[3], .payload = try code.add(x[2]) } } },
            .vector_two => |x| .{ .tag = x[0], .ops = .rr, .data = .{ .rr = .{ .fixes = x[1], .r1 = x[2], .r2 = x[3] } } },
            .vector_three => |x| .{ .tag = x[0], .ops = .rrr, .data = .{ .rrr = .{ .fixes = x[1], .r1 = x[2], .r2 = x[3], .r3 = x[4] } } },
            .vector_three_load => |x| .{ .tag = x[0], .ops = .rrm, .data = .{ .rrx = .{ .fixes = x[1], .r1 = x[2], .r2 = x[3], .payload = try code.add(x[4]) } } },
            .vector_product_load => |x| .{ .tag = .mul, .ops = .rrmi, .data = .{ .rrix = .{ .fixes = .vpcl_qdq, .r1 = x[0], .r2 = x[1], .i = 1, .payload = try code.add(x[2]) } } },
            .store_halves => |x| .{ .tag = .cvtps2ph, .ops = .mri, .data = .{ .rix = .{ .fixes = .v_, .r1 = x[1], .i = 0, .payload = try code.add(x[0]) } } },
            .multiply_number => |x| .{ .tag = .mul, .ops = .rmi, .data = .{ .rix = .{ .fixes = .i_, .r1 = x[0], .i = x[2], .payload = try code.add(x[1]) } } },
            .insert => |x| .{ .tag = .insert, .ops = .rri_u, .data = .{ .rri = .{ .fixes = ._ps, .r1 = x[0], .r2 = x[1], .i = x[2] } } },
            .move => |x| .{ .tag = .mov, .ops = .rr, .data = .{ .rr = .{ .r1 = x[0], .r2 = x[1] } } },
            .number => |x| .{ .tag = x[0], .ops = .ri_u, .data = .{ .ri = .{ .r1 = x[1], .i = x[2] } } },
            .bit => |x| .{ .tag = .bt, .ops = .ri_u, .data = .{ .ri = .{ .fixes = x[0], .r1 = x[1], .i = x[2] } } },
            .two => |x| .{ .tag = x[0], .ops = .rr, .data = .{ .rr = .{ .r1 = x[1], .r2 = x[2] } } },
            .shift => |x| .{ .tag = .sh, .ops = .rr, .data = .{ .rr = .{ .fixes = x[0], .r1 = x[1], .r2 = x[2] } } },
            .scan => |x| .{ .tag = .bs, .ops = .rr, .data = .{ .rr = .{ .fixes = ._r, .r1 = x[0], .r2 = x[1] } } },
            .add_load => |x| .{ .tag = .add, .ops = .rm, .data = .{ .rx = .{ .r1 = x[0], .payload = try code.add(x[1]) } } },
            .set => |reg| .{ .tag = .set, .ops = .r, .data = .{ .r = .{ .fixes = ._z, .r1 = reg } } },
            .set_store => |mem| .{ .tag = .set, .ops = .m, .data = .{ .x = .{ .fixes = ._z, .payload = try code.add(mem) } } },
            .convert => |x| .{ .tag = .cvttss2si, .ops = .rm, .data = .{ .rx = .{ .r1 = x[0], .payload = try code.add(x[1]) } } },
            .push => |reg| .{ .tag = .push, .ops = .r, .data = .{ .r = .{ .r1 = reg } } },
            .pop => |reg| .{ .tag = .pop, .ops = .r, .data = .{ .r = .{ .r1 = reg } } },
            .jump => |x| .{ .tag = .j, .ops = .inst, .data = .{ .inst = .{ .fixes = x[0], .inst = x[1] } } },
            .table_jump => |mem| .{ .tag = .j, .ops = .m, .data = .{ .x = .{ .fixes = ._mp, .payload = try code.add(mem) } } },
            .distance_jump => |x| .{ .tag = .j, .ops = .rm, .data = .{ .rx = .{ .fixes = ._mp, .r1 = x[0], .payload = try code.add(x[1]) } } },
            .call => .{ .tag = .call, .ops = .r, .data = .{ .r = .{ .r1 = .r12 } } },
            .call_r10 => .{ .tag = .call, .ops = .r, .data = .{ .r = .{ .r1 = .r10 } } },
            .cpuid => .{ .tag = .cpuid, .ops = .none, .data = .{ .none = .{} } },
            .variable => |reg| .{ .tag = .pseudo, .ops = .pseudo_dbg_var_ro, .data = .{ .ro = .{ .reg = reg, .off = 0 } } },
            .dead => .{ .tag = .pseudo, .ops = .pseudo_dead_none, .data = .{ .none = .{} } },
            .marker => .{ .tag = .pseudo, .ops = .pseudo_dbg_leave_block_none, .data = .{ .none = .{} } },
            .restore => .{ .tag = .pseudo, .ops = .pseudo_pop_reg_list, .data = .{ .reg_list = .{ .bitset = .{ .mask = 1 } } } },
            .push_all => |mask| .{ .tag = .pseudo, .ops = .pseudo_push_reg_list, .data = .{ .reg_list = .{ .bitset = .{ .mask = mask } } } },
            .pop_all => |mask| .{ .tag = .pseudo, .ops = .pseudo_pop_reg_list, .data = .{ .reg_list = .{ .bitset = .{ .mask = mask } } } },
            .alloc => |size| .{ .tag = .sub, .ops = .ri_s, .data = .{ .ri = .{ .r1 = .rsp, .i = size } } },
            .align_stack => |alignment| .{ .tag = .@"and", .ops = .ri_s, .data = .{ .ri = .{ .r1 = .rsp, .i = ~(alignment - 1) } } },
            .cfi => .{ .tag = .pseudo, .ops = .pseudo_cfi_def_cfa_ri_s, .data = .{ .ri = .{ .r1 = .rsp, .i = 8 } } },
            .ret => .{ .tag = .ret, .ops = .none, .data = .{ .none = .{} } },
        });
        return code;
    }

    /// A single instruction with this operand. A number comes from the start of `extra`.
    pub fn one(tag: Mir.Inst.Tag, op: Mir.Inst.Ops, data: Mir.Inst.Data, mem: bits.Memory) !Test {
        var code: Test = .{};
        errdefer code.deinit();
        try code.extra.append(gpa, 1);
        _ = try code.add(mem);
        try code.insts.append(gpa, .{ .tag = tag, .ops = op, .data = data });
        return code;
    }

    /// Whether the CPU has the first instruction.
    pub fn isEncodable(code: *const Test, target: *const std.Target) bool {
        var lower: Lower = .{ .target = target, .allocator = gpa, .mir = code.mir(&.{}), .cc = .auto, .src_loc = .{ .baseline = undefined, .offset = .{ .byte_abs = 0 } } };
        defer if (lower.err_msg) |msg| msg.destroy(gpa);
        _ = lower.lowerMir(0) catch return false;
        return true;
    }

    fn byteSize(mem: bits.Memory) u8 {
        return Slots.byteSize(mem.mod.rm.size);
    }

    /// `movsxd` has a name of its own.
    fn extensionFixes(tag: Mir.Inst.Tag, size: u8) Mir.Inst.Fixes {
        return if (tag == .movsx and size == 4) ._d else ._;
    }

    /// Puts a line without memory in the place of another one.
    pub fn set(code: *Test, index: Index, line: Line) !void {
        var new: Test = try .init(&.{line});
        defer new.deinit();
        if (new.extra.items.len > 0) return error.LineWithMemory;
        code.insts.set(index, new.insts.get(0));
    }

    pub fn add(code: *Test, mem: bits.Memory) !u32 {
        const payload: u32 = @intCast(code.extra.items.len);
        const encoded: Mir.Memory = .encode(mem);
        try code.extra.appendSlice(gpa, &.{ @bitCast(encoded.info), encoded.base, encoded.off, encoded.extra });
        return payload;
    }

    pub fn deinit(code: *Test) void {
        code.insts.deinit(gpa);
        code.extra.deinit(gpa);
    }

    pub fn mir(code: *const Test, table: []const Index) Mir {
        return .{
            .instructions = code.insts.slice(),
            .extra = code.extra.items,
            .string_bytes = &.{},
            .locals = &.{},
            .table = table,
            .frame_locs = .empty,
        };
    }

    pub fn at(base: bits.Memory.Base, disp: i32, size: bits.Memory.Size) bits.Memory {
        return .{ .base = base, .mod = .{ .rm = .{ .size = size, .disp = disp } } };
    }

    pub fn qword(base: bits.Memory.Base, disp: i32) bits.Memory {
        return at(base, disp, .qword);
    }

    fn indexed(base: bits.Memory.Base, disp: i32, index: Register, scale: bits.Memory.Scale) bits.Memory {
        return .{ .base = base, .mod = .{ .rm = .{ .size = .qword, .index = index, .scale = scale, .disp = disp } } };
    }

    pub fn callsOf(lines: []const Line) ![]DeadMoves.Call {
        var calls: std.ArrayList(DeadMoves.Call) = .empty;
        errdefer calls.deinit(gpa);
        for (lines, 0..) |line, i| if (line == .call or line == .call_r10) try calls.append(gpa, .{
            .inst = @intCast(i),
            .reads = DeadMoves.bitOf(.rdi),
            .writes = DeadMoves.bitOf(.rax) | DeadMoves.bitOf(.rdi) | DeadMoves.bitOf(.rcx) | DeadMoves.bitOf(.rdx),
            .returns = true,
        });
        return calls.toOwnedSlice(gpa);
    }

    /// Runs the passes with the check. Returns how many extensions of registers are left.
    fn extensionsAfterPass(lines: []const Line, symbols: Addresses.Symbols) !usize {
        var code: Test = try .init(lines);
        defer code.deinit();
        const calls = try callsOf(lines);
        defer gpa.free(calls);
        const sizes: [bits.FrameIndex.named_count + 2]u31 = @splat(64);
        const insts = code.insts.slice();
        try Slots.runVerified(gpa, undefined, insts, code.extra.items, &.{}, &sizes, .{ .calls = calls, .ret = DeadMoves.bitOf(.rax), .cc = .auto, .symbols = symbols }, null, &encoder.test_target);
        var left: usize = 0;
        for (insts.items(.tag), insts.items(.ops)) |tag, op| {
            if (op == .rr and (tag == .movzx or tag == .movsx)) left += 1;
        }
        return left;
    }

    /// Runs the passes with the check. Returns how many `lea` are left. If all are, nothing else has changed either.
    fn leasAfterPass(lines: []const Line, symbols: Addresses.Symbols) !usize {
        var code: Test = try .init(lines);
        defer code.deinit();
        const calls = try callsOf(lines);
        defer gpa.free(calls);
        const sizes: [bits.FrameIndex.named_count + 2]u31 = @splat(64);
        const insts = code.insts.slice();
        const count = std.mem.countScalar(Mir.Inst.Tag, insts.items(.tag), .lea);
        const extra = try gpa.dupe(u32, code.extra.items);
        defer gpa.free(extra);
        try Slots.runVerified(gpa, undefined, insts, code.extra.items, &.{}, &sizes, .{ .calls = calls, .ret = DeadMoves.bitOf(.rax), .cc = .auto, .symbols = symbols }, null, &encoder.test_target);
        const left = std.mem.countScalar(Mir.Inst.Tag, insts.items(.tag), .lea);
        if (left == count) try std.testing.expectEqualSlices(u32, extra, code.extra.items);
        return left;
    }

    /// Runs the passes with the check. Returns the instructions that are left, except for the one at the end.
    fn countAfterPass(lines: []const Line) !usize {
        var code: Test = try .init(lines);
        defer code.deinit();
        const calls = try callsOf(lines);
        defer gpa.free(calls);
        const sizes: [bits.FrameIndex.named_count + 2]u31 = @splat(64);
        const insts = code.insts.slice();
        try Slots.runVerified(gpa, undefined, insts, code.extra.items, &.{}, &sizes, .{ .calls = calls, .ret = DeadMoves.bitOf(.rax), .cc = .auto }, null, &encoder.test_target);
        return insts.len - std.mem.countScalar(Mir.Inst.Ops, insts.items(.ops), .pseudo_dead_none) - 1;
    }

    fn check(before: []const Line, after: []const Line) !void {
        return checkTables(&.{}, before, after);
    }

    fn checkTables(table: []const Index, before: []const Line, after: []const Line) !void {
        var old: Test = try .init(before);
        defer old.deinit();
        var new: Test = try .init(after);
        defer new.deinit();
        const calls = try callsOf(before);
        defer gpa.free(calls);
        // Only thread-local variables need the `InternPool`, and there are none here.
        try run(gpa, undefined, &encoder.test_target, .{ .calls = calls, .ret = DeadMoves.bitOf(.rax), .cc = .auto }, old.mir(table), new.mir(table));
    }

    /// Runs the passes with the check, which have to make `after` from `before`.
    fn expectAfterPass(table: []const Index, before: []const Line, after: []const Line) !void {
        var code: Test = try .init(before);
        defer code.deinit();
        var expected: Test = try .init(after);
        defer expected.deinit();
        const sizes: [bits.FrameIndex.named_count + 2]u31 = @splat(64);
        const insts = code.insts.slice();
        try Slots.runVerified(gpa, undefined, insts, code.extra.items, table, &sizes, .{ .calls = &.{}, .ret = DeadMoves.bitOf(.rax), .cc = .auto }, null, &encoder.test_target);
        for (0..insts.len) |index| {
            errdefer std.debug.print("instruction {d}\n", .{index});
            try std.testing.expectEqual(expected.insts.items(.ops)[index], insts.items(.ops)[index]);
            if (insts.items(.ops)[index] == .pseudo_dead_none) continue;
            try std.testing.expect(!isChanged(code.mir(table), expected.mir(table), @intCast(index)));
        }
    }
};

const extensions = struct {
    const at = Test.at;
    const rbx: bits.Memory.Base = .{ .reg = .rbx };
    const rsp: bits.Memory.Base = .{ .reg = .rsp };
    const slot: bits.Memory.Base = .{ .frame = Test.slot };
    const load: Test.Line = .{ .load = .{ .cx, at(rbx, 8, .word) } };
    const signed: Test.Line = .{ .extend = .{ .movsx, .eax, .cx } };
    const merged: Test.Line = .{ .load_extended = .{ .movsx, .eax, at(rbx, 8, .word) } };
    const store: Test.Line = .{ .store = .{ at(rbx, 0, .dword), .ecx } };
    const get_address: Test.Line = .{ .lea = .{ .rdx, at(slot, 8, .qword) } };

    const load_dx: Test.Line = .{ .load = .{ .dx, at(rbx, 8, .word) } };
    const paths = [_]Test.Line{
        .{ .jump = .{ ._z, 4 } },
        .{ .load = .{ .rcx, at(rbx, 0, .qword) } },
        .{ .move = .{ .rax, .rcx } },
        .{ .jump = .{ ._mp, 6 } },
        .{ .load = .{ .ecx, at(rbx, 0, .dword) } },
        .{ .move = .{ .eax, .ecx } },
    };

    /// Whether the new code does the same, how many extensions the pass leaves, and both.
    const Case = struct { []const u8, bool, usize, []const Test.Line, []const Test.Line };
    const list = [_]Case{
        .{ "with the sign", true, 0, &.{ load, signed, .ret }, &.{ merged, .dead, .ret } },
        .{ "with zeros", true, 0, &.{ load, .{ .extend = .{ .movzx, .eax, .cx } }, .ret }, &.{ .{ .load_extended = .{ .movzx, .eax, at(rbx, 8, .word) } }, .dead, .ret } },
        .{ "zeros instead of the sign", false, 0, &.{ load, signed, .ret }, &.{ .{ .load_extended = .{ .movzx, .eax, at(rbx, 8, .word) } }, .dead, .ret } },
        .{ "the sign instead of zeros", false, 0, &.{ load, .{ .extend = .{ .movzx, .eax, .cx } }, .ret }, &.{ merged, .dead, .ret } },
        .{ "to 8 bytes", true, 0, &.{ load, .{ .extend = .{ .movsx, .rax, .cx } }, .ret }, &.{ .{ .load_extended = .{ .movsx, .rax, at(rbx, 8, .word) } }, .dead, .ret } },
        .{ "to 8 bytes instead of 4", false, 0, &.{ load, signed, .ret }, &.{ .{ .load_extended = .{ .movsx, .rax, at(rbx, 8, .word) } }, .dead, .ret } },
        .{ "to 4 bytes instead of 8", false, 0, &.{ load, .{ .extend = .{ .movsx, .rax, .cx } }, .ret }, &.{ merged, .dead, .ret } },
        .{ "from 4 bytes", true, 0, &.{ .{ .load = .{ .ecx, at(rbx, 8, .dword) } }, .{ .extend = .{ .movsx, .rax, .ecx } }, .ret }, &.{ .{ .load_extended = .{ .movsx, .rax, at(rbx, 8, .dword) } }, .dead, .ret } },
        .{ "a byte", true, 0, &.{ .{ .load = .{ .cl, at(rbx, 8, .byte) } }, .{ .extend = .{ .movsx, .eax, .cl } }, .ret }, &.{ .{ .load_extended = .{ .movsx, .eax, at(rbx, 8, .byte) } }, .dead, .ret } },
        .{ "a load with zeros", true, 0, &.{ .{ .load_extended = .{ .movzx, .ecx, at(rbx, 8, .word) } }, signed, .ret }, &.{ merged, .dead, .ret } },
        .{ "a load with zeros to another register", true, 0, &.{ .{ .load_extended = .{ .movzx, .ecx, at(rbx, 8, .word) } }, .{ .extend = .{ .movzx, .eax, .cx } }, .ret }, &.{ .{ .load_extended = .{ .movzx, .eax, at(rbx, 8, .word) } }, .dead, .ret } },
        .{ "a load with the sign", false, 1, &.{ .{ .load_extended = .{ .movsx, .ecx, at(rbx, 8, .byte) } }, .{ .extend = .{ .movzx, .eax, .cl } }, .ret }, &.{ .{ .load_extended = .{ .movsx, .eax, at(rbx, 8, .byte) } }, .dead, .ret } },
        .{ "another address", false, 0, &.{ load, signed, .ret }, &.{ .{ .load_extended = .{ .movsx, .eax, at(rbx, 10, .word) } }, .dead, .ret } },
        .{ "another base", false, 0, &.{ load, signed, .ret }, &.{ .{ .load_extended = .{ .movsx, .eax, at(.{ .reg = .rdx }, 8, .word) } }, .dead, .ret } },
        .{ "fewer bytes", false, 1, &.{ load, .{ .extend = .{ .movsx, .eax, .cl } }, .ret }, &.{ merged, .dead, .ret } },
        .{ "more bytes", false, 1, &.{ .{ .load = .{ .cl, at(rbx, 8, .byte) } }, signed, .ret }, &.{ .{ .load_extended = .{ .movsx, .eax, at(rbx, 8, .byte) } }, .dead, .ret } },
        .{ "only 2 bytes are written", false, 1, &.{ .{ .load = .{ .cl, at(rbx, 8, .byte) } }, .{ .extend = .{ .movsx, .ax, .cl } }, .ret }, &.{ .{ .load_extended = .{ .movsx, .eax, at(rbx, 8, .byte) } }, .dead, .ret } },
        .{ "into the same register", true, 0, &.{ load, .{ .extend = .{ .movsx, .ecx, .cx } }, .{ .move = .{ .rax, .rcx } }, .ret }, &.{ .{ .load_extended = .{ .movsx, .ecx, at(rbx, 8, .word) } }, .dead, .{ .move = .{ .rax, .rcx } }, .ret } },
        .{ "over the base", true, 0, &.{ load, .{ .extend = .{ .movsx, .ebx, .cx } }, .{ .move = .{ .rax, .rbx } }, .ret }, &.{ .{ .load_extended = .{ .movsx, .ebx, at(rbx, 8, .word) } }, .dead, .{ .move = .{ .rax, .rbx } }, .ret } },
        .{ "the load is read later", false, 1, &.{ load, signed, store, .ret }, &.{ merged, .dead, store, .ret } },
        .{ "the load is read in between", false, 1, &.{ load, store, signed, .ret }, &.{ merged, store, .dead, .ret } },
        .{ "the result is read in between", false, 1, &.{ load, .{ .store = .{ at(rbx, 0, .dword), .eax } }, signed, .ret }, &.{ merged, .{ .store = .{ at(rbx, 0, .dword), .eax } }, .dead, .ret } },
        .{ "the result is written in between", false, 1, &.{ load, .{ .number = .{ .mov, .al, 1 } }, .{ .store = .{ at(rbx, 0, .byte), .al } }, signed, .ret }, &.{ merged, .{ .number = .{ .mov, .al, 1 } }, .{ .store = .{ at(rbx, 0, .byte), .al } }, .dead, .ret } },
        .{ "a part of the load is written in between", false, 1, &.{ load, .{ .number = .{ .mov, .cl, 1 } }, signed, .ret }, &.{ merged, .{ .number = .{ .mov, .cl, 1 } }, .dead, .ret } },
        .{ "the result is only written in between", false, 1, &.{ load, .{ .number = .{ .mov, .eax, 1 } }, signed, .ret }, &.{ merged, .{ .number = .{ .mov, .eax, 1 } }, .dead, .ret } },
        .{ "fewer bytes than the extension reads", false, 1, &.{ .{ .load_extended = .{ .movzx, .ecx, at(rbx, 8, .byte) } }, signed, .ret }, &.{ .{ .load_extended = .{ .movsx, .eax, at(rbx, 8, .byte) } }, .dead, .ret } },
        .{ "the base is written before", true, 0, &.{ .{ .number = .{ .add, .rbx, 1 } }, load, signed, .{ .load = .{ .rbx, at(rsp, 0, .qword) } }, .ret }, &.{ .{ .number = .{ .add, .rbx, 1 } }, merged, .dead, .{ .load = .{ .rbx, at(rsp, 0, .qword) } }, .ret } },
        .{
            "an extension of other bytes",
            false,
            3,
            &.{ .{ .extend = .{ .movzx, .ecx, .dl } }, signed, .{ .extend = .{ .movsx, .esi, .dx } }, .{ .store = .{ at(rbx, 0, .dword), .eax } }, .{ .store = .{ at(rbx, 4, .dword), .esi } }, .ret },
            &.{ .{ .extend = .{ .movzx, .ecx, .dl } }, signed, .{ .extend = .{ .movsx, .esi, .dx } }, .{ .store = .{ at(rbx, 0, .dword), .esi } }, .{ .store = .{ at(rbx, 4, .dword), .esi } }, .ret },
        },
        .{ "a store in between", true, 0, &.{ load, .{ .store = .{ at(rbx, 8, .word), .dx } }, signed, .ret }, &.{ merged, .{ .store = .{ at(rbx, 8, .word), .dx } }, .dead, .ret } },
        .{ "the base is written in between", true, 0, &.{ load, .{ .number = .{ .add, .rbx, 1 } }, signed, .{ .store = .{ at(rbx, 0, .dword), .eax } }, .ret }, &.{ merged, .{ .number = .{ .add, .rbx, 1 } }, .dead, .{ .store = .{ at(rbx, 0, .dword), .eax } }, .ret } },
        .{ "a call in between", false, 1, &.{ load, .call, signed, .ret }, &.{ merged, .call, .dead, .ret } },
        .{ "a label in between", false, 1, &.{ .{ .jump = .{ ._z, 2 } }, load, signed, .ret }, &.{ .{ .jump = .{ ._z, 2 } }, merged, .dead, .ret } },
        .{ "a jump in between", false, 1, &.{ load, .{ .jump = .{ ._z, 3 } }, signed, .{ .store = .{ at(rbx, 0, .dword), .eax } }, .ret }, &.{ merged, .{ .jump = .{ ._z, 3 } }, .dead, .{ .store = .{ at(rbx, 0, .dword), .eax } }, .ret } },
        .{ "a loop", true, 0, &.{ load, signed, .{ .number = .{ .add, .rbx, 2 } }, .{ .number = .{ .cmp, .eax, 0 } }, .{ .jump = .{ ._nz, 0 } }, .ret }, &.{ merged, .dead, .{ .number = .{ .add, .rbx, 2 } }, .{ .number = .{ .cmp, .eax, 0 } }, .{ .jump = .{ ._nz, 0 } }, .ret } },
        .{ "the last round of a loop", false, 1, &.{ load, signed, store, .{ .number = .{ .cmp, .eax, 0 } }, .{ .jump = .{ ._nz, 0 } }, .ret }, &.{ merged, .dead, store, .{ .number = .{ .cmp, .eax, 0 } }, .{ .jump = .{ ._nz, 0 } }, .ret } },
        .{ "a variable in the register of the load", false, 1, &.{ load, .{ .variable = .rcx }, signed, .ret }, &.{ merged, .{ .variable = .rcx }, .dead, .ret } },
        .{ "a slot with an address", true, 0, &.{ get_address, .{ .store = .{ at(.{ .reg = .rdx }, 0, .qword), .rdx } }, .{ .load = .{ .cx, at(slot, 8, .word) } }, signed, .ret }, &.{ get_address, .{ .store = .{ at(.{ .reg = .rdx }, 0, .qword), .rdx } }, .{ .load_extended = .{ .movsx, .eax, at(slot, 8, .word) } }, .dead, .ret } },
        .{ "a slot", true, 0, &.{ .{ .load = .{ .cx, at(slot, 8, .word) } }, signed, .ret }, &.{ .{ .load_extended = .{ .movsx, .eax, at(slot, 8, .word) } }, .dead, .ret } },
        .{ "a slot that is loaded twice", true, 0, &.{ .{ .load = .{ .cx, at(slot, 8, .word) } }, .{ .load_extended = .{ .movsx, .eax, at(slot, 8, .word) } }, .ret }, &.{ .{ .load_extended = .{ .movsx, .eax, at(slot, 8, .word) } }, .dead, .ret } },
        .{ "a slot that is loaded twice and changes", false, 1, &.{ .{ .load = .{ .cx, at(slot, 8, .word) } }, .{ .store = .{ at(slot, 8, .word), .dx } }, .{ .load_extended = .{ .movsx, .eax, at(slot, 8, .word) } }, .ret }, &.{ .{ .load_extended = .{ .movsx, .eax, at(slot, 8, .word) } }, .{ .store = .{ at(slot, 8, .word), .dx } }, .dead, .ret } },
        .{ "zeros from a slot instead of the sign", false, 0, &.{ .{ .load = .{ .cx, at(slot, 8, .word) } }, .{ .load_extended = .{ .movsx, .eax, at(slot, 8, .word) } }, .ret }, &.{ .{ .load_extended = .{ .movzx, .eax, at(slot, 8, .word) } }, .dead, .ret } },
        .{ "another slot", false, 0, &.{ .{ .load = .{ .cx, at(slot, 8, .word) } }, signed, .ret }, &.{ .{ .load_extended = .{ .movsx, .eax, at(.{ .frame = Test.other_slot }, 8, .word) } }, .dead, .ret } },
        .{ "a symbol", true, 1, &.{ .{ .load = .{ .cx, at(symbol, 0, .word) } }, signed, .ret }, &.{ .{ .load_extended = .{ .movsx, .eax, at(symbol, 0, .word) } }, .dead, .ret } },
        // Both paths leave the same low 4 bytes in rcx and rax, of values with different widths, which no name covers.
        .{ "the copy of a value that two paths load, behind the load", false, 0, &(paths ++ [_]Test.Line{ load_dx, .{ .extend = .{ .movsx, .eax, .dx } }, .{ .store = .{ at(rbx, 0, .dword), .ecx } }, .ret }), &(paths ++ [_]Test.Line{ .{ .load_extended = .{ .movsx, .eax, at(rbx, 8, .word) } }, .dead, .{ .store = .{ at(rbx, 0, .dword), .eax } }, .ret }) },
        .{ "the copy of a value that two paths load, in front of the load", true, 0, &(paths ++ [_]Test.Line{ .{ .store = .{ at(rbx, 0, .dword), .ecx } }, load_dx, .{ .extend = .{ .movsx, .eax, .dx } }, .ret }), &(paths ++ [_]Test.Line{ .{ .store = .{ at(rbx, 0, .dword), .eax } }, .{ .load_extended = .{ .movsx, .eax, at(rbx, 8, .word) } }, .dead, .ret }) },
    };
    const symbol: bits.Memory.Base = .{ .uav = .{ .val = @fromBackingInt(500), .orig_ty = @fromBackingInt(501) } };
};

const constants = struct {
    const at = Test.at;
    const rcx: bits.Memory.Base = .{ .reg = .rcx };
    const symbol: bits.Memory.Base = .{ .uav = .{ .val = @fromBackingInt(500), .orig_ty = @fromBackingInt(501) } };
    const lea: Test.Line = .{ .lea = .{ .rcx, at(symbol, 0, .qword) } };
    const load: Test.Line = .{ .load = .{ .rdx, at(rcx, 8, .qword) } };
    const read: Test.Line = .{ .move = .{ .rax, .rdx } };
    const number: Test.Line = .{ .number = .{ .mov, .ecx, 1 } };
    /// Without any slot, copy or `lea`, the passes do not start.
    const copy: Test.Line = .{ .move = .{ .rax, .rbx } };
    const indexed: bits.Memory = .{ .base = symbol, .mod = .{ .rm = .{ .size = .qword, .index = .rbx, .scale = .@"8" } } };

    /// Whether the new code does the same, whether the pass removes the load, and both.
    const Case = struct { []const u8, bool, bool, []const Test.Line, []const Test.Line };
    const list = [_]Case{
        .{ "through a register", true, true, &.{ lea, load, .ret }, &.{ .dead, .dead, .ret } },
        .{ "with the symbol", true, true, &.{ copy, .{ .load = .{ .rdx, at(symbol, 8, .qword) } }, .ret }, &.{ copy, .dead, .ret } },
        .{ "a byte", true, true, &.{ lea, .{ .load = .{ .dl, at(rcx, 8, .byte) } }, .ret }, &.{ .dead, .dead, .ret } },
        .{ "of two loads", true, true, &.{ lea, load, .{ .load = .{ .rax, at(rcx, 16, .qword) } }, .ret }, &.{ .dead, .dead, .{ .load = .{ .rax, at(symbol, 16, .qword) } }, .ret } },
        .{ "that is read", false, false, &.{ lea, load, read, .ret }, &.{ .dead, .dead, read, .ret } },
        .{ "from any pointer", false, false, &.{ copy, load, .ret }, &.{ copy, .dead, .ret } },
        .{ "from any pointer with an offset", false, false, &.{ .{ .lea = .{ .rcx, at(.{ .reg = .rbx }, 8, .qword) } }, load, .ret }, &.{ .dead, .dead, .ret } },
        .{ "from a pointer in a constant", false, false, &.{ .{ .load = .{ .rcx, at(symbol, 0, .qword) } }, load, .ret }, &.{ .dead, .dead, .ret } },
        .{ "with an index", false, false, &.{ copy, .{ .load = .{ .rdx, indexed } }, .ret }, &.{ copy, .dead, .ret } },
        .{ "after another write", false, false, &.{ lea, number, load, .ret }, &.{ .dead, .dead, .dead, .ret } },
        .{
            "that one path gets to with another address",
            false,
            false,
            &.{ .{ .jump = .{ ._z, 3 } }, lea, .{ .jump = .{ ._mp, 4 } }, .{ .move = .{ .rcx, .rbx } }, load, .ret },
            &.{ .{ .jump = .{ ._z, 3 } }, .dead, .{ .jump = .{ ._mp, 4 } }, .dead, .dead, .ret },
        },
    };
};

test "a load from a constant that is not there anymore" {
    for (constants.list) |case| {
        const name, const is_right, _, const before, const after = case;
        errdefer std.debug.print("{s}\n", .{name});
        const result = Test.check(before, after);
        if (is_right) try result else try std.testing.expectError(error.SlotCheckFailed, result);
    }
}

test "the passes remove a load from a constant if nothing reads it" {
    for (constants.list) |case| {
        const name, _, const is_removed, const before, _ = case;
        errdefer std.debug.print("{s}\n", .{name});
        var code: Test = try .init(before);
        defer code.deinit();
        const sizes: [bits.FrameIndex.named_count + 2]u31 = @splat(64);
        const insts = code.insts.slice();
        const index = for (before, 0..) |line, i| {
            if (line == .load and line.load[0].id() == Register.rdx.id()) break i;
        } else unreachable;
        try Slots.runVerified(Test.gpa, undefined, insts, code.extra.items, &.{}, &sizes, .{ .calls = &.{}, .ret = DeadMoves.bitOf(.rax), .cc = .auto, .symbols = .absolute }, null, &encoder.test_target);
        try std.testing.expectEqual(is_removed, insts.items(.ops)[index] == .pseudo_dead_none);
    }
}

/// All combinations of operands that the encoder accepts, with the forms of MIR for them.
const Forms = struct {
    const regs = [_]Register{ .xmm0, .xmm1, .ymm1, .mm1, .cl, .cx, .ecx, .rcx, .al, .ax, .eax, .rax, .ds, .cr0, .dr0 };
    /// Only vector instructions have more than three operands.
    const vectors_len = 4;
    const sizes = [_]bits.Memory.Size{ .byte, .word, .dword, .qword, .xword, .yword, .none };
    const Kind = enum { r, m, i };
    const all = [_]struct { Mir.Inst.Ops, []const Forms.Kind }{
        .{ .none, &.{} },
        .{ .r, &.{.r} },
        .{ .rr, &.{ .r, .r } },
        .{ .rrr, &.{ .r, .r, .r } },
        .{ .rrrr, &.{ .r, .r, .r, .r } },
        .{ .rrri, &.{ .r, .r, .r, .i } },
        .{ .rri_u, &.{ .r, .r, .i } },
        .{ .ri_u, &.{ .r, .i } },
        .{ .rm, &.{ .r, .m } },
        .{ .rmi, &.{ .r, .m, .i } },
        .{ .rmi_u, &.{ .r, .m, .i } },
        .{ .rmr, &.{ .r, .m, .r } },
        .{ .rrm, &.{ .r, .r, .m } },
        .{ .rrmr, &.{ .r, .r, .m, .r } },
        .{ .rrmi, &.{ .r, .r, .m, .i } },
        .{ .m, &.{.m} },
        .{ .mi_u, &.{ .m, .i } },
        .{ .mr, &.{ .m, .r } },
        .{ .mrr, &.{ .m, .r, .r } },
        .{ .mri, &.{ .m, .r, .i } },
    };

    /// `r` has the register of each operand that is one.
    fn dataOf(op: Mir.Inst.Ops, fixes: Mir.Inst.Fixes, r: [4]Register) Mir.Inst.Data {
        return switch (op) {
            .none => .{ .none = .{ .fixes = fixes } },
            .r => .{ .r = .{ .fixes = fixes, .r1 = r[0] } },
            .rr => .{ .rr = .{ .fixes = fixes, .r1 = r[0], .r2 = r[1] } },
            .rrr => .{ .rrr = .{ .fixes = fixes, .r1 = r[0], .r2 = r[1], .r3 = r[2] } },
            .rrrr => .{ .rrrr = .{ .fixes = fixes, .r1 = r[0], .r2 = r[1], .r3 = r[2], .r4 = r[3] } },
            .rrri => .{ .rrri = .{ .fixes = fixes, .r1 = r[0], .r2 = r[1], .r3 = r[2], .i = 1 } },
            .rri_u => .{ .rri = .{ .fixes = fixes, .r1 = r[0], .r2 = r[1], .i = 1 } },
            .ri_u => .{ .ri = .{ .fixes = fixes, .r1 = r[0], .i = 1 } },
            .rm, .rmi_u => .{ .rx = .{ .fixes = fixes, .r1 = r[0], .payload = 0 } },
            .mr => .{ .rx = .{ .fixes = fixes, .r1 = r[1], .payload = 0 } },
            .rmi => .{ .rix = .{ .fixes = fixes, .r1 = r[0], .i = 1, .payload = 0 } },
            .mri => .{ .rix = .{ .fixes = fixes, .r1 = r[1], .i = 1, .payload = 0 } },
            .rmr => .{ .rrx = .{ .fixes = fixes, .r1 = r[0], .r2 = r[2], .payload = 0 } },
            .rrm => .{ .rrx = .{ .fixes = fixes, .r1 = r[0], .r2 = r[1], .payload = 0 } },
            .mrr => .{ .rrx = .{ .fixes = fixes, .r1 = r[1], .r2 = r[2], .payload = 0 } },
            .rrmr => .{ .rrrx = .{ .fixes = fixes, .r1 = r[0], .r2 = r[1], .r3 = r[3], .payload = 0 } },
            .rrmi => .{ .rrix = .{ .fixes = fixes, .r1 = r[0], .r2 = r[1], .i = 1, .payload = 0 } },
            .m, .mi_u => .{ .x = .{ .fixes = fixes, .payload = 0 } },
            else => unreachable,
        };
    }
};

test "what the passes know about each instruction" {
    var target = encoder.test_target;
    for (std.Target.x86.all_features, 0..) |_, i| target.cpu.features.addFeature(@intCast(i));
    var count: usize = 0;
    for (std.enums.values(Mir.Inst.Tag)) |tag| {
        // An instruction that the passes know in some forms and not in others is probably an oversight.
        var is_known = false;
        var unknown: ?Instruction = null;
        for (std.enums.values(Mir.Inst.Fixes)) |fixes| {
            const mnemonic = Lower.mnemonicOf(fixes, tag) orelse continue;
            // Those of the x87 only have registers of their own.
            if (@tagName(mnemonic)[0] == 'f') continue;
            const prefix: Instruction.Prefix = if (std.mem.findScalar(u8, @tagName(fixes), ' ')) |space|
                std.meta.stringToEnum(Instruction.Prefix, @tagName(fixes)[0..space]).?
            else
                .none;
            for (Forms.all) |form| {
                const op, const kinds = form;
                // Only string instructions can be repeated.
                if (prefix != .none and prefix != .lock and op != .none) continue;
                var choice: [4]usize = @splat(0);
                next: while (true) {
                    var ops: [4]Operand = @splat(.none);
                    var regs: [4]Register = @splat(.none);
                    for (kinds, choice[0..kinds.len], 0..) |kind, c, i| switch (kind) {
                        .r => {
                            regs[i] = Forms.regs[c];
                            ops[i] = .{ .reg = regs[i] };
                        },
                        .m => ops[i] = .{ .mem = .initSib(Forms.sizes[c], .{ .base = .{ .reg = .rbx } }) },
                        .i => ops[i] = .{ .imm = .u(1) },
                    };
                    if (Instruction.new(prefix, mnemonic, ops[0..kinds.len], &target)) |inst| {
                        count += 1;
                        const kind = kindOf(inst);
                        const effect = Slots.effectOf(tag, op, Forms.dataOf(op, fixes, regs));
                        errdefer std.debug.print("{t} {t} {t}: {t}, but {t}\n", .{ fixes, tag, op, effect, kind });
                        try std.testing.expect(switch (effect) {
                            .none => kind == .nothing or kind == .reads,
                            .first => kind == .nothing or kind == .reads or kind == .writes_first,
                            .first_ax_dx => kind != .call and kind != .anything,
                            .both => false,
                            // `DeadMoves` has a list of what each call writes.
                            .call => kind == .call or mnemonic == .syscall,
                            // Nothing gets behind it.
                            .end, .unknown => true,
                        });
                        if (effect == .first or effect == .first_ax_dx) is_known = true;
                        if (effect == .unknown and kind == .writes_first and prefix == .none) unknown = inst;
                    } else |_| {}
                    for (kinds, choice[0..kinds.len]) |kind, *c| {
                        c.* += 1;
                        if (c.* < @as(usize, switch (kind) {
                            .r => if (kinds.len > 3) Forms.vectors_len else Forms.regs.len,
                            .m => Forms.sizes.len,
                            .i => 1,
                        })) continue :next;
                        c.* = 0;
                    }
                    break;
                }
            }
        }
        if (is_known) if (unknown) |inst| {
            std.debug.print("{t}: {f} is not known\n", .{ tag, inst });
            return error.TestUnexpectedResult;
        };
    }
    try std.testing.expect(count > 5000);
}

test "a call that is not in the list" {
    const lines = [_]Test.Line{
        .{ .move = .{ .r13, .rdi } },
        .call,
        .{ .move = .{ .rax, .r13 } },
        // Nothing reads this one.
        .{ .number = .{ .mov, .edx, 5 } },
        .ret,
    };
    var code: Test = try .init(&lines);
    defer code.deinit();
    const calls = try Test.callsOf(&lines);
    defer Test.gpa.free(calls);
    const sizes: [bits.FrameIndex.named_count + 2]u31 = @splat(64);
    const insts = code.insts.slice();
    var interface: DeadMoves.Interface = .{ .calls = &.{}, .ret = DeadMoves.bitOf(.rax), .cc = .auto };
    try std.testing.expectError(error.SlotCheckFailed, Slots.runVerified(Test.gpa, undefined, insts, code.extra.items, &.{}, &sizes, interface, null, &encoder.test_target));
    // Without the check, the function stays as it is.
    const old = try insts.toMultiArrayList().clone(Test.gpa);
    defer @constCast(&old).deinit(Test.gpa);
    try Slots.run(Test.gpa, undefined, insts, code.extra.items, &.{}, &sizes, interface, null);
    for (old.items(.tag), insts.items(.tag), old.items(.ops), insts.items(.ops)) |old_tag, tag, old_op, op| {
        try std.testing.expectEqual(old_tag, tag);
        try std.testing.expectEqual(old_op, op);
    }
    interface.calls = calls;
    try Slots.runVerified(Test.gpa, undefined, insts, code.extra.items, &.{}, &sizes, interface, null, &encoder.test_target);
    try std.testing.expectEqual(.pseudo_dead_none, insts.items(.ops)[3]);
}

test "a value that is still read from an argument register after the call" {
    // The code in front of a `memmove` once lost the copy that a register kept over the call.
    const push: Test.Line = .{ .push = .r13 };
    const pop: Test.Line = .{ .pop = .r13 };
    const load = Test.qword(.{ .reg = .rdx }, 0);
    const from: Test.Line = .{ .move = .{ .rsi, .rcx } };
    const before = [_]Test.Line{
        push, .{ .load = .{ .rsi, load } }, .{ .move = .{ .r13, .rsi } }, .{ .move = .{ .rdi, .rsi } }, from, .call, .{ .move = .{ .rax, .r13 } }, pop, .ret,
    };
    const without_copy = [_]Test.Line{
        push, .{ .load = .{ .rdi, load } }, .dead, .dead, from, .call, .{ .move = .{ .rax, .rdi } }, pop, .ret,
    };
    const with_copy = [_]Test.Line{
        push, .{ .load = .{ .rdi, load } }, .{ .move = .{ .r13, .rdi } }, .dead, from, .call, .{ .move = .{ .rax, .r13 } }, pop, .ret,
    };
    for ([_]struct { []const u8, bool, []const Test.Line, bool }{
        .{ "the call changes it", true, &without_copy, false },
        .{ "the call keeps it", false, &without_copy, true },
        .{ "with the copy", true, &with_copy, true },
    }) |case| {
        const name, const changes_rdi, const after, const is_right = case;
        errdefer std.debug.print("{s}\n", .{name});
        var old: Test = try .init(&before);
        defer old.deinit();
        var new: Test = try .init(after);
        defer new.deinit();
        const calls = [_]DeadMoves.Call{.{
            .inst = 5,
            .reads = DeadMoves.bitOf(.rdi) | DeadMoves.bitOf(.rsi) | DeadMoves.bitOf(.rdx),
            .writes = DeadMoves.bitOf(.rax) | DeadMoves.bitOf(.rsi) | if (changes_rdi) DeadMoves.bitOf(.rdi) else 0,
            .returns = true,
        }};
        const result = run(Test.gpa, undefined, &encoder.test_target, .{ .calls = &calls, .ret = DeadMoves.bitOf(.rax), .cc = .auto }, old.mir(&.{}), new.mir(&.{}));
        if (is_right) try result else try std.testing.expectError(error.SlotCheckFailed, result);
    }
}

test "a load with the bytes in reverse clears the upper half" {
    const slot: bits.Memory.Base = .{ .frame = Test.slot };
    // The load of 2 bytes leaves those above it, unlike the extension.
    for ([_]struct { bool, bits.Memory, Register, Register, Test.Line }{
        .{ true, Test.at(slot, 0, .dword), .eax, .edx, .{ .move = .{ .edx, .eax } } },
        .{ false, Test.at(slot, 0, .word), .ax, .dx, .{ .extend = .{ .movzx, .edx, .ax } } },
    }) |case| {
        const is_right, const mem, const first, const second, const copy = case;
        const end: Test.Line = .{ .move = .{ .rax, .rdx } };
        const result = Test.check(
            &.{ .{ .load_fixed = .{ .mov, ._be, first, mem } }, copy, end, .ret },
            &.{ .{ .load_fixed = .{ .mov, ._be, second, mem } }, .dead, end, .ret },
        );
        if (is_right) try result else try std.testing.expectError(error.SlotCheckFailed, result);
    }
}

test "a store whose only load goes away because nothing reads the register" {
    const slot = Test.qword(.{ .frame = Test.slot }, 0);
    // The call keeps the load from becoming a copy of rdi.
    const lines = [_]Test.Line{
        .{ .store = .{ slot, .rdi } },
        .call,
        .{ .load = .{ .rcx, slot } },
        .{ .number = .{ .mov, .ecx, 5 } },
        .{ .two = .{ .add, .rax, .rcx } },
        .ret,
    };
    // The number that is left is without the `ret`.
    try std.testing.expectEqual(lines.len - 3, try Test.countAfterPass(&lines));
}

test "a load that `Retarget` changes does not become one from a constant" {
    // rsi only has the address of a constant further down, where `Retarget` puts it first. Nothing loads the slot,
    // so `dropStores` leaves a load whose result nothing reads, but it could still fail.
    const uav: bits.Memory.Base = .{ .uav = .{ .val = @fromBackingInt(500), .orig_ty = @fromBackingInt(501) } };
    const lines = [_]Test.Line{
        .{ .load = .{ .r8, Test.qword(.{ .reg = .rsi }, 0) } },
        .{ .move = .{ .rdi, .r8 } },
        .{ .number = .{ .mov, .r8d, 5 } },
        .{ .store = .{ Test.qword(.{ .frame = Test.slot }, 0), .rdi } },
        .{ .two = .{ .add, .rax, .r8 } },
        .{ .lea = .{ .rcx, Test.qword(uav, 0) } },
        .{ .move = .{ .rsi, .rcx } },
        .{ .number = .{ .mov, .ecx, 5 } },
        .{ .add_load = .{ .rax, Test.qword(.{ .reg = .rsi }, 0) } },
        .{ .two = .{ .add, .rax, .rcx } },
        .ret,
    };
    // All but the two copies and the store.
    try std.testing.expectEqual(lines.len - 4, try Test.countAfterPass(&lines));
}

test "a load that extends its result instead of an instruction behind it" {
    for (extensions.list) |case| {
        const name, const is_right, _, const before, const after = case;
        errdefer std.debug.print("{s}\n", .{name});
        if (is_right) try Test.check(before, after) else try std.testing.expectError(error.SlotCheckFailed, Test.check(before, after));
    }
}

test "a load of a byte with zeros above it that extends the sign of both" {
    const at = Test.at;
    const rbx: bits.Memory.Base = .{ .reg = .rbx };
    const slot: bits.Memory.Base = .{ .frame = Test.slot };
    const fill = [_]Test.Line{
        .{ .load = .{ .cl, at(rbx, 8, .byte) } },
        .{ .extend = .{ .movzx, .ecx, .cl } },
        .{ .store = .{ at(slot, 8, .word), .cx } },
        // Now only the slot has it.
        .{ .number = .{ .mov, .ecx, 1 } },
    };
    const load: Test.Line = .{ .load = .{ .ax, at(slot, 8, .word) } };
    const zeros: Test.Line = .{ .extend = .{ .movzx, .eax, .ax } };
    const sign: Test.Line = .{ .extend = .{ .movsx, .eax, .ax } };
    const before = fill ++ [_]Test.Line{ load, zeros, sign, .ret };
    try Test.check(&before, &(fill ++ [_]Test.Line{ .{ .load_extended = .{ .movsx, .eax, at(slot, 8, .word) } }, .dead, .dead, .ret }));
    // The sign of the byte is another number.
    for ([_]Test.Line{
        .{ .load_extended = .{ .movsx, .eax, at(slot, 8, .byte) } },
        .{ .load_extended = .{ .movsx, .rax, at(slot, 8, .byte) } },
    }) |other| try std.testing.expectError(error.SlotCheckFailed, Test.check(&before, &(fill ++ [_]Test.Line{ other, .dead, .dead, .ret })));
}

test "a copy of a byte with zeros above it to another register" {
    const Line = Test.Line;
    const at = Test.at;
    const rbx: bits.Memory.Base = .{ .reg = .rbx };
    const byte = [_]Line{ .{ .load = .{ .cl, at(rbx, 8, .byte) } }, .{ .extend = .{ .movzx, .ecx, .cl } }, .{ .move = .{ .r12w, .cx } } };
    const word = [_]Line{ .{ .load = .{ .cx, at(rbx, 8, .word) } }, .{ .extend = .{ .movzx, .ecx, .cx } }, .{ .move = .{ .r12w, .cx } } };
    const Case = struct { []const u8, bool, [3]Line, [2]Line, [2]Line };
    for ([_]Case{
        .{ "both bytes", true, byte, .{ .{ .move = .{ .dx, .r12w } }, .{ .extend = .{ .movzx, .edx, .dx } } }, .{ .{ .move = .{ .r8w, .r12w } }, .{ .extend = .{ .movzx, .r8d, .r8w } } } },
        .{ "the sign of both bytes", true, byte, .{ .{ .move = .{ .dx, .r12w } }, .{ .extend = .{ .movsx, .edx, .dx } } }, .{ .{ .move = .{ .r8w, .r12w } }, .{ .extend = .{ .movsx, .r8d, .r8w } } } },
        // The second byte is still that from before, which is another one in each register.
        .{ "only the new code writes one byte", false, byte, .{ .{ .move = .{ .dx, .r12w } }, .{ .extend = .{ .movzx, .edx, .dx } } }, .{ .{ .move = .{ .r8b, .r12b } }, .{ .extend = .{ .movzx, .r8d, .r8w } } } },
        .{ "both write one byte", false, byte, .{ .{ .move = .{ .dl, .r12b } }, .{ .extend = .{ .movzx, .edx, .dx } } }, .{ .{ .move = .{ .r8b, .r12b } }, .{ .extend = .{ .movzx, .r8d, .r8w } } } },
        .{ "more bytes than the copy has", false, byte, .{ .{ .move = .{ .dx, .r12w } }, .{ .move = .{ .rdx, .rdx } } }, .{ .{ .move = .{ .r8w, .r12w } }, .{ .move = .{ .r8, .r8 } } } },
        // The first instruction has already set all bytes of the old register, so that the copy changes nothing.
        .{ "zeros above the copy that only the old register has", false, byte, .{ .{ .extend = .{ .movzx, .edx, .r12w } }, .{ .move = .{ .dx, .r12w } } }, .{ .dead, .{ .move = .{ .r8w, .r12w } } } },
        .{ "zeros above two bytes that only the old register has", false, word, .{ .{ .extend = .{ .movzx, .edx, .r12w } }, .{ .move = .{ .dx, .r12w } } }, .{ .dead, .{ .move = .{ .r8w, .r12w } } } },
        .{ "a second byte that is not zero", true, word, .{ .{ .move = .{ .dx, .r12w } }, .{ .extend = .{ .movzx, .edx, .dx } } }, .{ .{ .move = .{ .r8w, .r12w } }, .{ .extend = .{ .movzx, .r8d, .r8w } } } },
        .{ "a second byte that is not zero and goes away", false, word, .{ .{ .move = .{ .dx, .r12w } }, .{ .extend = .{ .movzx, .edx, .dx } } }, .{ .{ .move = .{ .r8w, .r12w } }, .{ .extend = .{ .movzx, .r8d, .r8b } } } },
        .{ "a second byte that is not zero and comes back", false, word, .{ .{ .move = .{ .dx, .r12w } }, .{ .extend = .{ .movzx, .edx, .dl } } }, .{ .{ .move = .{ .r8w, .r12w } }, .{ .extend = .{ .movzx, .r8d, .r8w } } } },
    }) |case| {
        const name, const is_right, const source, const old, const new = case;
        errdefer std.debug.print("{s}\n", .{name});
        const end = [_]Line{ .{ .number = .{ .mov, .r12d, 0 } }, .ret };
        const out = at(.{ .reg = .rsi }, 0, .qword);
        const result = Test.check(&(source ++ old ++ [_]Line{.{ .store = .{ out, .rdx } }} ++ end), &(source ++ new ++ [_]Line{.{ .store = .{ out, .r8 } }} ++ end));
        if (is_right) try result else try std.testing.expectError(error.SlotCheckFailed, result);
    }
}

test "a register that was loaded from a slot on one path and stored to it on the other" {
    const at = Test.at;
    const rbx: bits.Memory.Base = .{ .reg = .rbx };
    const slot: bits.Memory.Base = .{ .frame = Test.slot };
    const number = at(slot, 8, .dword);
    const Case = struct { []const u8, bool, [2]Test.Line };
    for ([_]Case{
        .{ "the same bytes", true, .{ .{ .load = .{ .eax, number } }, .dead } },
        .{ "other bytes of the slot", false, .{ .{ .load = .{ .eax, at(slot, 12, .dword) } }, .dead } },
        .{ "too few bytes", false, .{ .{ .load = .{ .ax, at(slot, 8, .word) } }, .dead } },
        .{ "a slot that changes after the load", false, .{ .{ .load = .{ .eax, number } }, .{ .store = .{ number, .edx } } } },
        .{ "a byte of a slot that changes after the load", false, .{ .{ .load = .{ .eax, number } }, .{ .store = .{ at(slot, 9, .byte), .dl } } } },
        .{ "a register that changes after the load", false, .{ .{ .load = .{ .eax, number } }, .{ .number = .{ .mov, .al, 1 } } } },
    }) |case| {
        const name, const is_right, const path = case;
        errdefer std.debug.print("{s}\n", .{name});
        const head = [_]Test.Line{
            .{ .load = .{ .rax, at(rbx, 0, .qword) } },
            .{ .store = .{ at(slot, 8, .qword), .rax } },
            .{ .number = .{ .mov, .eax, 5 } },
            .{ .jump = .{ ._z, 7 } },
            path[0],
            path[1],
            .{ .jump = .{ ._mp, 13 } },
            // 7: Two values of different widths, which get a new name at line 12.
            .{ .jump = .{ ._z, 10 } },
            .{ .load = .{ .eax, at(rbx, 8, .dword) } },
            .{ .jump = .{ ._mp, 12 } },
            // 10
            .{ .load = .{ .al, at(rbx, 16, .byte) } },
            .{ .extend = .{ .movzx, .eax, .al } },
            // 12
            .{ .store = .{ number, .eax } },
        };
        const end = [_]Test.Line{ .{ .store = .{ at(.{ .reg = .rsi }, 0, .dword), .ecx } }, .{ .number = .{ .mov, .eax, 0 } }, .ret };
        const result = Test.check(
            &(head ++ [_]Test.Line{ .{ .load = .{ .ecx, number } }, .{ .extend = .{ .movsx, .rcx, .ecx } } } ++ end),
            &(head ++ [_]Test.Line{ .dead, .{ .extend = .{ .movsx, .rcx, .eax } } } ++ end),
        );
        if (is_right) try result else try std.testing.expectError(error.SlotCheckFailed, result);
    }
}

test "a register of which one path knows fewer bytes than the other" {
    const at = Test.at;
    const rbx: bits.Memory.Base = .{ .reg = .rbx };
    const number = at(.{ .frame = Test.slot }, 8, .word);
    const Case = struct { []const u8, bool, Test.Line, Test.Line };
    for ([_]Case{
        .{ "the same bytes", true, .dead, .dead },
        .{ "a register that changes after the store", false, .{ .number = .{ .mov, .dl, 1 } }, .dead },
        .{ "a slot that changes after the store", false, .{ .fill = .{ number, 1 } }, .dead },
        .{ "a byte of the slot that changes after the store", false, .{ .fill = .{ at(.{ .frame = Test.slot }, 9, .byte), 1 } }, .dead },
        .{ "a register that changes after the load", false, .dead, .{ .number = .{ .mov, .dl, 1 } } },
        .{ "a slot that changes after the load", false, .dead, .{ .fill = .{ number, 1 } } },
    }) |case| {
        const name, const is_right, const stored, const loaded = case;
        errdefer std.debug.print("{s}\n", .{name});
        const head = [_]Test.Line{
            .{ .load = .{ .ax, at(rbx, 0, .word) } },
            .{ .store = .{ number, .ax } },
            .{ .jump = .{ ._z, 12 } },
            // A word on one path and a byte on the other get one name at line 8.
            .{ .jump = .{ ._z, 6 } },
            .{ .load = .{ .dx, at(rbx, 8, .word) } },
            .{ .jump = .{ ._mp, 8 } },
            // 6
            .{ .load = .{ .al, at(rbx, 16, .byte) } },
            .{ .extend = .{ .movzx, .edx, .al } },
            // 8
            .{ .store = .{ number, .dx } },
            stored,
            .{ .jump = .{ ._mp, 14 } },
            .dead,
            // 12
            .{ .load = .{ .dx, number } },
            loaded,
        };
        // 14
        const end = [_]Test.Line{ .{ .store = .{ at(.{ .reg = .rsi }, 0, .word), .cx } }, .{ .number = .{ .mov, .eax, 0 } }, .ret };
        const result = Test.check(
            &(head ++ [_]Test.Line{.{ .load = .{ .cx, number } }} ++ end),
            &(head ++ [_]Test.Line{.{ .move = .{ .cx, .dx } }} ++ end),
        );
        if (is_right) try result else try std.testing.expectError(error.SlotCheckFailed, result);
    }
}

test "a register whose upper bytes are not those of the slot on one path" {
    const at = Test.at;
    const rbx: bits.Memory.Base = .{ .reg = .rbx };
    const slot: bits.Memory.Base = .{ .frame = Test.slot };
    const Case = struct { []const u8, bool, Test.Line, bits.Memory.Size, Register, Register };
    const low: Test.Line = .{ .load = .{ .dl, at(slot, 8, .byte) } };
    const all: Test.Line = .{ .load = .{ .edx, at(slot, 8, .dword) } };
    for ([_]Case{
        .{ "all bytes, the same on both paths", true, all, .dword, .ecx, .edx },
        .{ "the low byte, the only one that is the same on both paths", true, low, .byte, .cl, .dl },
        .{ "all bytes, but those above the low one differ on one path", false, low, .dword, .ecx, .edx },
        .{ "two bytes, but the upper one differs on one path", false, low, .word, .cx, .dx },
    }) |case| {
        const name, const is_right, const other, const size, const dest, const source = case;
        errdefer std.debug.print("{s}\n", .{name});
        const head = [_]Test.Line{
            .{ .load = .{ .eax, at(rbx, 0, .dword) } },
            .{ .store = .{ at(slot, 8, .dword), .eax } },
            .{ .load = .{ .eax, at(rbx, 8, .dword) } },
            .{ .load = .{ .edx, at(rbx, 16, .dword) } },
            .{ .jump = .{ ._z, 7 } },
            other,
            .{ .jump = .{ ._mp, 8 } },
            // 7
            all,
        };
        // 8
        const end = [_]Test.Line{ .{ .store = .{ at(.{ .reg = .rsi }, 0, size), dest } }, .{ .number = .{ .mov, .eax, 0 } }, .ret };
        const result = Test.check(
            &(head ++ [_]Test.Line{.{ .load = .{ dest, at(slot, 8, size) } }} ++ end),
            &(head ++ [_]Test.Line{.{ .move = .{ dest, source } }} ++ end),
        );
        if (is_right) try result else try std.testing.expectError(error.SlotCheckFailed, result);
    }
}

test "a slot with the bytes under one name and the zeros above them under another" {
    const value: Value = .{ .kind = .def, .inst = 1, .loc = .{ .reg = 0 } };
    const other: Value = .{ .kind = .def, .inst = 2, .loc = .{ .reg = 1 } };
    const mem: Mem = .{ .frame = 7, .off = 0, .size = 4 };
    const byte: Slot = .{ .frame = 7, .off = 0, .size = 1, .end = 1, .value = value };
    const zeros: Slot = .{ .frame = 7, .off = 0, .size = 1, .end = 4, .value = other };
    const reg: Reg = .{ .value = value, .size = 1, .zero_from = 1, .zero_to = 8 };
    const Case = struct { []const u8, bool, Slot, Slot, Reg };
    for ([_]Case{
        .{ "the same bytes", true, byte, zeros, reg },
        .{ "another value in the register", false, byte, zeros, .{ .value = .{ .kind = .def, .inst = 3, .loc = .{ .reg = 0 } }, .size = 1, .zero_from = 1, .zero_to = 8 } },
        .{ "no zeros in the register", false, byte, zeros, .{ .value = value, .size = 1 } },
        .{ "zeros in the register that begin too high", false, byte, zeros, .{ .value = value, .size = 1, .zero_from = 2, .zero_to = 8 } },
        .{ "zeros in the register that end too low", false, byte, zeros, .{ .value = value, .size = 1, .zero_from = 1, .zero_to = 3 } },
        .{ "zeros in the slot that begin too high", false, byte, .{ .frame = 7, .off = 0, .size = 2, .end = 4, .value = other }, reg },
        .{ "zeros in the slot that end too low", false, byte, .{ .frame = 7, .off = 0, .size = 1, .end = 3, .value = other }, reg },
        .{ "zeros in another slot", false, byte, .{ .frame = 8, .off = 0, .size = 1, .end = 4, .value = other }, reg },
        .{ "zeros at another place of the slot", false, byte, .{ .frame = 7, .off = 4, .size = 1, .end = 4, .value = other }, reg },
    }) |case| {
        const name, const is_right, const first, const second, const in_reg = case;
        errdefer std.debug.print("{s}\n", .{name});
        for ([_][2]Slot{ .{ first, second }, .{ second, first } }) |slots| {
            var items = slots;
            const state: State = .{ .regs = undefined, .new_regs = undefined, .slots = .fromOwnedSlice(&items) };
            try std.testing.expectEqual(is_right, state.isInSlot(in_reg, mem));
        }
    }
}

test "a register that was loaded from a slot with two names on one path" {
    const at = Test.at;
    const rbx: bits.Memory.Base = .{ .reg = .rbx };
    const number = at(.{ .frame = Test.slot }, 8, .dword);
    const Case = struct { []const u8, bool, Test.Line, Test.Line };
    for ([_]Case{
        .{ "the same bytes", true, .dead, .dead },
        .{ "a register that changes after the store", false, .dead, .{ .number = .{ .mov, .al, 1 } } },
        .{ "a slot that changes after the store", false, .dead, .{ .fill = .{ number, 1 } } },
        .{ "the last byte of the slot changes after the store", false, .dead, .{ .fill = .{ at(.{ .frame = Test.slot }, 11, .byte), 1 } } },
        .{ "a register that changes after the load", false, .{ .number = .{ .mov, .al, 1 } }, .dead },
        .{ "a slot that changes after the load", false, .{ .fill = .{ number, 1 } }, .dead },
        .{ "the last byte of the slot changes after the load", false, .{ .fill = .{ at(.{ .frame = Test.slot }, 11, .byte), 1 } }, .dead },
    }) |case| {
        const name, const is_right, const loaded, const stored = case;
        errdefer std.debug.print("{s}\n", .{name});
        const head = [_]Test.Line{
            .{ .load = .{ .dl, at(rbx, 0, .byte) } },
            .{ .extend = .{ .movzx, .edx, .dl } },
            .{ .store = .{ number, .edx } },
            .{ .load = .{ .edx, at(rbx, 24, .dword) } },
            .{ .jump = .{ ._z, 9 } },
            .{ .load = .{ .dl, at(rbx, 8, .byte) } },
            .{ .extend = .{ .movzx, .edx, .dl } },
            .{ .store = .{ number, .edx } },
            .{ .load = .{ .edx, at(rbx, 32, .dword) } },
            // 9: the slot has a name for 1 byte with zeros above it, and one for all 4.
            .{ .load = .{ .eax, number } },
            loaded,
            .{ .jump = .{ ._z, 16 } },
            .{ .load = .{ .ax, at(rbx, 16, .word) } },
            .{ .extend = .{ .movzx, .eax, .ax } },
            .{ .store = .{ number, .eax } },
            stored,
        };
        // 16
        const end = [_]Test.Line{ .{ .store = .{ at(.{ .reg = .rsi }, 0, .dword), .eax } }, .{ .number = .{ .mov, .eax, 0 } }, .ret };
        const result = Test.check(&(head ++ [_]Test.Line{.{ .load = .{ .eax, number } }} ++ end), &(head ++ [_]Test.Line{.dead} ++ end));
        if (is_right) try result else try std.testing.expectError(error.SlotCheckFailed, result);
    }
}

test "a slot that is a copy as a whole on one path and in parts on the other" {
    const at = Test.at;
    const slot: bits.Memory.Base = .{ .frame = Test.slot };
    const copy: bits.Memory.Base = .{ .frame = Test.other_slot };
    const right = [_]Test.Line{ .{ .load = .{ .cl, at(slot, 10, .byte) } }, .{ .store = .{ at(copy, 2, .byte), .cl } } };
    const Case = struct { []const u8, bool, Test.Line, [2]Test.Line, i32 };
    for ([_]Case{
        .{ "the same bytes", true, .dead, right, 2 },
        .{ "another part", false, .dead, .{ .{ .load = .{ .cl, at(slot, 9, .byte) } }, right[1] }, 2 },
        .{ "a part in another place", false, .dead, .{ right[0], .{ .store = .{ at(copy, 3, .byte), .cl } } }, 2 },
        .{ "a byte that only one path copies", false, .dead, right, 3 },
        .{ "a copy that changes", false, .{ .store = .{ at(copy, 2, .byte), .r8b } }, right, 2 },
        .{ "a source that changes", false, .{ .store = .{ at(slot, 10, .byte), .r8b } }, right, 2 },
        .{ "another byte that changes", true, .{ .store = .{ at(copy, 1, .byte), .r8b } }, right, 2 },
    }) |case| {
        const name, const is_right, const change, const part, const offset = case;
        errdefer std.debug.print("{s}\n", .{name});
        const head = [_]Test.Line{
            .{ .load = .{ .eax, at(.{ .reg = .rbx }, 0, .dword) } },
            .{ .store = .{ at(slot, 8, .dword), .eax } },
            // Gives a name to this part.
            .{ .load = .{ .dl, at(slot, 10, .byte) } },
            .{ .jump = .{ ._z, 7 } },
            .{ .store = .{ at(copy, 0, .dword), .eax } },
            change,
            .{ .jump = .{ ._mp, 11 } },
            // 7
            .{ .load = .{ .cx, at(slot, 8, .word) } },
            .{ .store = .{ at(copy, 0, .word), .cx } },
            part[0],
            part[1],
        };
        const end = [_]Test.Line{ .{ .store = .{ at(.{ .reg = .rsi }, 0, .byte), .cl } }, .{ .number = .{ .mov, .eax, 0 } }, .ret };
        const result = Test.check(
            &(head ++ [_]Test.Line{.{ .load = .{ .cl, at(copy, offset, .byte) } }} ++ end),
            &(head ++ [_]Test.Line{.{ .load = .{ .cl, at(slot, 8 + offset, .byte) } }} ++ end),
        );
        if (is_right) try result else try std.testing.expectError(error.SlotCheckFailed, result);
    }
}

test "a load across two stores that copied a slot" {
    const at = Test.at;
    const slot: bits.Memory.Base = .{ .frame = Test.slot };
    const copy: bits.Memory.Base = .{ .frame = Test.other_slot };
    const Case = struct { []const u8, bool, Test.Line, i32, i32, i32 };
    for ([_]Case{
        .{ "a byte of the first store", true, .dead, 4, 1, 3 },
        .{ "a byte of the second store", true, .dead, 4, 2, 4 },
        .{ "another byte", false, .dead, 4, 1, 4 },
        .{ "the second store is from another place", false, .dead, 6, 2, 4 },
        .{ "a copy that changes", false, .{ .store = .{ at(copy, 3, .byte), .r8b } }, 4, 1, 3 },
        .{ "a source that changes", false, .{ .store = .{ at(slot, 3, .byte), .r8b } }, 4, 1, 3 },
    }) |case| {
        const name, const is_right, const change, const second, const part, const offset = case;
        errdefer std.debug.print("{s}\n", .{name});
        const head = [_]Test.Line{
            .{ .store = .{ at(slot, 0, .qword), .rdi } },
            .{ .load = .{ .eax, at(slot, 0, .dword) } },
            .{ .store = .{ at(copy, 0, .dword), .eax } },
            .{ .load = .{ .ax, at(slot, second, .word) } },
            .{ .store = .{ at(copy, 4, .word), .ax } },
            change,
            .{ .load = .{ .eax, at(copy, 2, .dword) } },
            .{ .store = .{ at(copy, 16, .dword), .eax } },
            .{ .load = .{ .cl, at(copy, 16 + part, .byte) } },
            .{ .store = .{ at(copy, 24, .byte), .cl } },
            .{ .number = .{ .mov, .ecx, 0 } },
        };
        const end = [_]Test.Line{ .{ .store = .{ at(.{ .reg = .rsi }, 0, .byte), .cl } }, .{ .number = .{ .mov, .eax, 0 } }, .ret };
        const result = Test.check(
            &(head ++ [_]Test.Line{.{ .load = .{ .cl, at(copy, 24, .byte) } }} ++ end),
            &(head ++ [_]Test.Line{.{ .load = .{ .cl, at(slot, offset, .byte) } }} ++ end),
        );
        if (is_right) try result else try std.testing.expectError(error.SlotCheckFailed, result);
    }
}

test "a slot with two names and zeros above it" {
    const byte: Value = .{ .kind = .def, .inst = 1, .loc = .{ .reg = 9 } };
    const dword: Value = .{ .kind = .def, .inst = 2, .loc = .{ .reg = 9 } };
    var slots = [_]Slot{
        .{ .frame = 1, .off = 0, .size = 1, .end = 4, .value = byte },
        .{ .frame = 1, .off = 0, .size = 4, .end = 4, .value = dword },
    };
    var state: State = .{ .regs = undefined, .new_regs = undefined, .slots = .fromOwnedSlice(&slots) };
    const a: Reg = .{ .value = byte, .size = 1, .zero_from = 1 };
    const b: Reg = .{ .value = dword, .size = 4, .zero_from = 1 };
    try std.testing.expect(state.sameInSlot(a, b, 8));
    try std.testing.expect(state.sameInSlot(b, a, 8));
    // Nothing is known about the upper half of one of them.
    try std.testing.expect(!state.sameInSlot(a, .{ .value = dword, .size = 4 }, 8));
    try std.testing.expect(!state.sameInSlot(a, .{ .value = dword, .size = 4, .zero_from = 1, .zero_to = 4 }, 8));
    try std.testing.expect(!state.sameInSlot(.{ .value = byte, .size = 1 }, b, 4));
    // The slot has not all bytes in front of the zeros.
    try std.testing.expect(!state.sameInSlot(a, .{ .value = dword, .size = 6, .zero_from = 6 }, 8));
    slots[1].off = 4;
    try std.testing.expect(!state.sameInSlot(a, b, 8));
}

test "the low bytes of a slot whose upper bytes change" {
    const at = Test.at;
    const slot: bits.Memory.Base = .{ .frame = Test.slot };
    const Case = struct { []const u8, bool, i32, bits.Memory.Size, Register, Register };
    for ([_]Case{
        .{ "the upper half", true, 4, .dword, .ecx, .edx },
        .{ "the second byte", true, 1, .byte, .cl, .dl },
        .{ "a byte behind the one that is read", true, 2, .byte, .cx, .dx },
        .{ "a byte of those that are read", false, 1, .byte, .cx, .dx },
        .{ "the lowest byte", false, 0, .byte, .cl, .dl },
        .{ "the lower half", false, 0, .dword, .ecx, .edx },
    }) |case| {
        const name, const is_right, const offset, const size, const dest, const source = case;
        errdefer std.debug.print("{s}\n", .{name});
        const head = [_]Test.Line{
            .{ .store = .{ at(slot, 0, .dword), .edi } },
            .{ .store = .{ at(slot, 4, .dword), .eax } },
            // All 8 bytes get a new name.
            .{ .load = .{ .rdx, at(slot, 0, .qword) } },
            .{ .fill = .{ at(slot, offset, size), 5 } },
        };
        const read: bits.Memory.Size = switch (dest) {
            .cl => .byte,
            .cx => .word,
            else => .dword,
        };
        const end = [_]Test.Line{ .{ .store = .{ at(.{ .reg = .rsi }, 0, read), dest } }, .{ .number = .{ .mov, .eax, 0 } }, .ret };
        const result = Test.check(
            &(head ++ [_]Test.Line{.{ .load = .{ dest, at(slot, 0, read) } }} ++ end),
            &(head ++ [_]Test.Line{.{ .move = .{ dest, source } }} ++ end),
        );
        if (is_right) try result else try std.testing.expectError(error.SlotCheckFailed, result);
    }
}

test "a copy of a whole register has the low byte that came from a slot" {
    const byte = Test.at(.{ .frame = Test.slot }, 0, .byte);
    for ([_]struct { []const u8, bool, Test.Line }{
        .{ "nothing changes", true, .dead },
        .{ "the slot changes", false, .{ .fill = .{ byte, 5 } } },
        .{ "the low byte of the copy changes", false, .{ .number = .{ .mov, .al, 5 } } },
        .{ "the copy changes", false, .{ .number = .{ .mov, .eax, 5 } } },
    }) |case| {
        const name, const is_right, const change = case;
        errdefer std.debug.print("{s}\n", .{name});
        const head = [_]Test.Line{
            .{ .store = .{ byte, .dil } },
            // The bytes above this one keep what they had.
            .{ .load = .{ .dl, byte } },
            .{ .move = .{ .rax, .rdx } },
            .{ .number = .{ .mov, .edx, 7 } },
            change,
        };
        const end = [_]Test.Line{ .{ .store = .{ Test.at(.{ .reg = .rsi }, 0, .byte), .dl } }, .{ .number = .{ .mov, .eax, 0 } }, .ret };
        const result = Test.check(
            &(head ++ [_]Test.Line{.{ .load = .{ .dl, byte } }} ++ end),
            &(head ++ [_]Test.Line{.{ .move = .{ .dl, .al } }} ++ end),
        );
        if (is_right) try result else try std.testing.expectError(error.SlotCheckFailed, result);
    }
}

test "an index in another register with an address that is part of the instruction" {
    const at = Test.at;
    const rbx: bits.Memory.Base = .{ .reg = .rbx };
    const slot: bits.Memory.Base = .{ .frame = Test.slot };
    const symbol: bits.Memory.Base = .{ .uav = .{ .val = @fromBackingInt(500), .orig_ty = @fromBackingInt(501) } };
    const number = at(slot, 8, .dword);
    const Case = struct { []const u8, bool, Register, Test.Line, bits.Memory };
    for ([_]Case{
        .{ "the same index", true, .ecx, .dead, Test.indexed(symbol, 0, .rcx, .@"4") },
        .{ "an index with other bytes above those of the slot", false, .rcx, .dead, Test.indexed(symbol, 0, .rcx, .@"4") },
        .{ "another scale", false, .ecx, .dead, Test.indexed(symbol, 0, .rcx, .@"8") },
        .{ "another distance", false, .ecx, .dead, Test.indexed(symbol, 8, .rcx, .@"4") },
        .{ "another register", false, .ecx, .dead, Test.indexed(symbol, 0, .rsi, .@"4") },
        .{ "another base", false, .ecx, .dead, Test.indexed(rbx, 0, .rcx, .@"4") },
        .{ "a byte of the index changes", false, .ecx, .{ .number = .{ .mov, .cl, 1 } }, Test.indexed(symbol, 0, .rcx, .@"4") },
        .{ "the slot changes", false, .ecx, .{ .store = .{ number, .esi } }, Test.indexed(symbol, 0, .rcx, .@"4") },
    }) |case| {
        const name, const is_right, const loaded, const between, const address = case;
        errdefer std.debug.print("{s}\n", .{name});
        const head = [_]Test.Line{
            .{ .load = .{ loaded, at(rbx, 0, if (loaded == .rcx) .qword else .dword) } },
            .{ .store = .{ number, .ecx } },
            .{ .jump = .{ ._z, 5 } },
            .{ .load = .{ loaded, at(rbx, 8, if (loaded == .rcx) .qword else .dword) } },
            .{ .store = .{ number, .ecx } },
            // 5: The register and the slot get names of their own here.
            between,
        };
        const result = Test.check(
            &(head ++ [_]Test.Line{ .{ .load = .{ .edx, number } }, .{ .lea = .{ .rdi, at(symbol, 0, .qword) } }, .{ .load = .{ .rax, Test.indexed(.{ .reg = .rdi }, 0, .rdx, .@"4") } }, .ret }),
            &(head ++ [_]Test.Line{ .dead, .dead, .{ .load = .{ .rax, address } }, .ret }),
        );
        if (is_right) try result else try std.testing.expectError(error.SlotCheckFailed, result);
    }
}

test "a register that was stored has the bytes of the slot" {
    const at = Test.at;
    const rbx: bits.Memory.Base = .{ .reg = .rbx };
    const slot: bits.Memory.Base = .{ .frame = Test.slot };
    const word = at(slot, 8, .word);
    const Case = struct { []const u8, bool, Register, Test.Line, Test.Line, Test.Line };
    const load: Test.Line = .{ .load = .{ .ax, word } };
    for ([_]Case{
        .{ "the same bytes", true, .cx, .dead, load, .{ .move = .{ .ax, .cx } } },
        .{ "another register", false, .cx, .dead, load, .{ .move = .{ .ax, .dx } } },
        .{ "more bytes than the store has", false, .cx, .dead, .{ .load = .{ .eax, at(slot, 8, .dword) } }, .{ .move = .{ .eax, .ecx } } },
        .{ "other bytes of the slot", false, .cx, .dead, .{ .load = .{ .ax, at(slot, 10, .word) } }, .{ .move = .{ .ax, .cx } } },
        .{ "the register changes after the store", false, .cx, .{ .number = .{ .mov, .cl, 1 } }, load, .{ .move = .{ .ax, .cx } } },
        .{ "the slot changes after the store", false, .cx, .{ .store = .{ at(slot, 9, .byte), .dl } }, load, .{ .move = .{ .ax, .cx } } },
        .{ "all bytes of the register", false, .cx, .dead, .{ .store = .{ at(rbx, 0, .dword), .ecx } }, .{ .store = .{ at(rbx, 0, .dword), .ecx } } },
        .{ "a store of another register", false, .dx, .dead, load, .{ .move = .{ .ax, .cx } } },
    }) |case| {
        const name, const is_right, const stored, const between, const old, const new = case;
        errdefer std.debug.print("{s}\n", .{name});
        const paths = [_]Test.Line{
            .{ .jump = .{ ._z, 6 } },
            // The first byte has another name than the second one on this path.
            .{ .load = .{ .cx, at(rbx, 8, .word) } },
            .{ .load = .{ .cl, at(slot, 20, .byte) } },
            .{ .jump = .{ ._mp, 7 } },
            // 6
            .{ .load = .{ .cx, at(rbx, 16, .word) } },
        };
        const first: Test.Line = .{ .store = .{ at(slot, 20, .byte), .dl } };
        // Only the old code writes the other bytes of the register.
        const result = Test.check(
            &([_]Test.Line{ first, .{ .number = .{ .mov, .ecx, 7 } } } ++ paths ++ [_]Test.Line{ .{ .store = .{ word, .cx } }, between, old, .ret }),
            &([_]Test.Line{ first, .dead } ++ paths ++ [_]Test.Line{ .{ .store = .{ word, stored } }, between, new, .ret }),
        );
        if (is_right) try result else try std.testing.expectError(error.SlotCheckFailed, result);
    }
}

test "a slot with the same name twice keeps the zeros above it at a label" {
    const at = Test.at;
    const rbx: bits.Memory.Base = .{ .reg = .rbx };
    const slot: bits.Memory.Base = .{ .frame = Test.slot };
    const copy: bits.Memory.Base = .{ .frame = Test.other_slot };
    const Case = struct { []const u8, bool, Test.Line, Test.Line };
    const load: Test.Line = .{ .load = .{ .ecx, at(rbx, 0, .dword) } };
    for ([_]Case{
        .{ "zeros in both", true, load, .dead },
        .{ "a register with other bytes above", false, .{ .load = .{ .rcx, at(rbx, 0, .qword) } }, .dead },
        .{ "a register that changes on one path", false, load, .{ .number = .{ .mov, .cl, 1 } } },
        .{ "a slot whose zeros change on one path", false, load, .{ .store = .{ at(copy, 4, .dword), .edx } } },
        .{ "a slot whose low bytes change on one path", false, load, .{ .store = .{ at(copy, 0, .word), .dx } } },
    }) |case| {
        const name, const is_right, const first, const path = case;
        errdefer std.debug.print("{s}\n", .{name});
        const head = [_]Test.Line{
            first,
            .{ .store = .{ at(slot, 0, .dword), .ecx } },
            // Now the first slot has two names, and the second one gets both beside those of rax.
            .{ .load = .{ .eax, at(slot, 0, .dword) } },
            .{ .store = .{ at(copy, 0, .qword), .rax } },
            .{ .number = .{ .mov, .eax, 5 } },
            .{ .jump = .{ ._z, 7 } },
            path,
        };
        const result = Test.check(
            &(head ++ [_]Test.Line{ .{ .load = .{ .rax, at(copy, 0, .qword) } }, .ret }),
            &(head ++ [_]Test.Line{ .{ .move = .{ .rax, .rcx } }, .ret }),
        );
        if (is_right) try result else try std.testing.expectError(error.SlotCheckFailed, result);
    }
}

test "a search for a bit reads as many bytes of its target as it can leave" {
    const Line = Test.Line;
    const at = Test.at;
    const out: bits.Memory.Base = .{ .reg = .rsi };
    const low: Line = .{ .number = .{ .mov, .cx, 31 } };
    const scan: Line = .{ .scan = .{ .cx, .dx } };
    const Case = struct { []const u8, bool, [4]Line, [4]Line };
    for ([_]Case{
        .{ "the bytes above are not read", true, .{ .{ .number = .{ .mov, .ecx, 7 } }, low, scan, .{ .store = .{ at(out, 0, .word), .cx } } }, .{ .dead, low, scan, .{ .store = .{ at(out, 0, .word), .cx } } } },
        .{ "the bytes above are read", false, .{ .{ .number = .{ .mov, .ecx, 7 } }, low, scan, .{ .store = .{ at(out, 0, .dword), .ecx } } }, .{ .dead, low, scan, .{ .store = .{ at(out, 0, .dword), .ecx } } } },
        .{ "the target has another value", false, .{ .{ .number = .{ .mov, .ecx, 7 } }, low, scan, .{ .store = .{ at(out, 0, .word), .cx } } }, .{ .{ .number = .{ .mov, .ecx, 7 } }, .dead, scan, .{ .store = .{ at(out, 0, .word), .cx } } } },
        // What it does with the upper half then is not documented.
        .{ "the upper half of a target of 4 bytes", false, .{ .{ .load = .{ .rdi, at(.{ .reg = .rbx }, 8, .qword) } }, .{ .move = .{ .edi, .edi } }, .{ .scan = .{ .edi, .edx } }, .{ .store = .{ at(out, 0, .dword), .edi } } }, .{ .{ .load = .{ .rdi, at(.{ .reg = .rbx }, 8, .qword) } }, .dead, .{ .scan = .{ .edi, .edx } }, .{ .store = .{ at(out, 0, .dword), .edi } } } },
    }) |case| {
        const name, const is_right, const before, const after = case;
        errdefer std.debug.print("{s}\n", .{name});
        const end = [_]Line{ .{ .number = .{ .mov, .eax, 0 } }, .ret };
        const result = Test.check(&(before ++ end), &(after ++ end));
        if (is_right) try result else try std.testing.expectError(error.SlotCheckFailed, result);
    }
}

test "loads are merged with extensions if nothing else reads them" {
    for (extensions.list) |case| {
        const name, _, const expected, const before, _ = case;
        errdefer std.debug.print("{s}\n", .{name});
        try std.testing.expectEqual(expected, try Test.extensionsAfterPass(before, .none));
    }
}

/// What the code was, what it could be, and whether that is right.
const folds = struct {
    const at = Test.qword;
    const indexed = Test.indexed;
    const rbx: bits.Memory.Base = .{ .reg = .rbx };
    const rcx: bits.Memory.Base = .{ .reg = .rcx };
    const rsp: bits.Memory.Base = .{ .reg = .rsp };
    const slot: bits.Memory.Base = .{ .frame = Test.slot };
    const other_slot: bits.Memory.Base = .{ .frame = Test.other_slot };
    const symbol: bits.Memory.Base = .{ .uav = .{ .val = @fromBackingInt(500), .orig_ty = @fromBackingInt(501) } };
    const other_symbol: bits.Memory.Base = .{ .uav = .{ .val = @fromBackingInt(502), .orig_ty = @fromBackingInt(501) } };
    const lea: Test.Line = .{ .lea = .{ .rcx, at(rbx, 8) } };
    const load: Test.Line = .{ .load = .{ .rax, at(rcx, 16) } };
    const folded: Test.Line = .{ .load = .{ .rax, at(rbx, 24) } };

    const narrow: bits.Memory = .{ .base = rbx, .mod = .{ .rm = .{ .size = .dword, .disp = 24 } } };

    const Case = struct { []const u8, bool, []const Test.Line, []const Test.Line };
    const list = [_]Case{
        .{ "base and offset", true, &.{ lea, load, .ret }, &.{ .dead, folded, .ret } },
        .{ "the end of a function", true, &.{ lea, load, .restore, .cfi, .ret }, &.{ .dead, folded, .restore, .cfi, .ret } },
        .{
            "a base that is restored",
            false,
            &.{ .{ .lea = .{ .rcx, at(.{ .reg = Test.saved }, 8) } }, .restore, load, .ret },
            &.{ .dead, .restore, .{ .load = .{ .rax, at(.{ .reg = Test.saved }, 24) } }, .ret },
        },
        .{ "another offset", false, &.{ lea, load, .ret }, &.{ .dead, .{ .load = .{ .rax, at(rbx, 16) } }, .ret } },
        .{ "another size", false, &.{ lea, .{ .fill = .{ at(rcx, 16), 1 } }, .ret }, &.{ .dead, .{ .fill = .{ narrow, 1 } }, .ret } },
        .{ "a number", true, &.{ lea, .{ .fill = .{ at(rcx, 16), 1 } }, .ret }, &.{ .dead, .{ .fill = .{ at(rbx, 24), 1 } }, .ret } },
        .{ "two uses", true, &.{ lea, load, .{ .store = .{ at(rcx, 0), .rax } }, .ret }, &.{ .dead, folded, .{ .store = .{ at(rbx, 8), .rax } }, .ret } },
        .{ "a use that is left", false, &.{ lea, load, .{ .store = .{ at(rcx, 0), .rax } }, .ret }, &.{ .dead, folded, .{ .store = .{ at(rcx, 0), .rax } }, .ret } },
        .{ "a copy of the address", true, &.{ lea, .{ .move = .{ .rdx, .rcx } }, .{ .load = .{ .rax, at(.{ .reg = .rdx }, 16) } }, .ret }, &.{ .dead, .dead, folded, .ret } },
        .{ "two after each other", true, &.{ lea, .{ .lea = .{ .rdx, at(rcx, 8) } }, .{ .load = .{ .rax, at(.{ .reg = .rdx }, 8) } }, .ret }, &.{ .dead, .dead, folded, .ret } },
        .{
            "the index",
            true,
            &.{ .{ .lea = .{ .rcx, indexed(rbx, 8, .rdx, .@"4") } }, load, .ret },
            &.{ .dead, .{ .load = .{ .rax, indexed(rbx, 24, .rdx, .@"4") } }, .ret },
        },
        .{
            "another scale",
            false,
            &.{ .{ .lea = .{ .rcx, indexed(rbx, 8, .rdx, .@"4") } }, load, .ret },
            &.{ .dead, .{ .load = .{ .rax, indexed(rbx, 24, .rdx, .@"2") } }, .ret },
        },
        .{
            "the index of the use",
            true,
            &.{ lea, .{ .load = .{ .rax, indexed(rcx, 16, .rdx, .@"8") } }, .ret },
            &.{ .dead, .{ .load = .{ .rax, indexed(rbx, 24, .rdx, .@"8") } }, .ret },
        },
        .{
            "one index of two",
            false,
            &.{ .{ .lea = .{ .rcx, indexed(rbx, 8, .rsi, .@"1") } }, .{ .load = .{ .rax, indexed(rcx, 16, .rdx, .@"8") } }, .ret },
            &.{ .dead, .{ .load = .{ .rax, indexed(rbx, 24, .rdx, .@"8") } }, .ret },
        },
        .{
            "a scaled address",
            true,
            &.{ lea, .{ .load = .{ .rax, indexed(.{ .reg = .rdx }, 0, .rcx, .@"2") } }, .ret },
            &.{ .dead, .{ .load = .{ .rax, indexed(.{ .reg = .rdx }, 16, .rbx, .@"2") } }, .ret },
        },
        .{
            "the scale only for the base",
            false,
            &.{ lea, .{ .load = .{ .rax, indexed(.{ .reg = .rdx }, 0, .rcx, .@"2") } }, .ret },
            &.{ .dead, .{ .load = .{ .rax, indexed(.{ .reg = .rdx }, 8, .rbx, .@"2") } }, .ret },
        },
        .{
            "the scale only for the offset",
            false,
            &.{ lea, .{ .load = .{ .rax, indexed(.{ .reg = .rdx }, 0, .rcx, .@"2") } }, .ret },
            &.{ .dead, .{ .load = .{ .rax, indexed(.{ .reg = .rdx }, 16, .rbx, .@"1") } }, .ret },
        },
        .{
            "an offset that wraps around",
            false,
            &.{ .{ .lea = .{ .rcx, at(rbx, std.math.maxInt(i32)) } }, load, .ret },
            &.{ .dead, .{ .load = .{ .rax, at(rbx, std.math.minInt(i32) + 15) } }, .ret },
        },
        .{ "an address of 32 bits", false, &.{ .{ .lea = .{ .ecx, at(rbx, 8) } }, load, .ret }, &.{ .dead, folded, .ret } },

        .{ "a new base", false, &.{ lea, .{ .number = .{ .mov, .ebx, 1 } }, load, .{ .store = .{ at(.{ .reg = .rsi }, 0), .rbx } }, .ret }, &.{ .dead, .{ .number = .{ .mov, .ebx, 1 } }, folded, .{ .store = .{ at(.{ .reg = .rsi }, 0), .rbx } }, .ret } },
        .{ "a new low byte of the base", false, &.{ lea, .{ .number = .{ .mov, .bl, 1 } }, load, .{ .store = .{ at(.{ .reg = .rsi }, 0), .rbx } }, .ret }, &.{ .dead, .{ .number = .{ .mov, .bl, 1 } }, folded, .{ .store = .{ at(.{ .reg = .rsi }, 0), .rbx } }, .ret } },
        .{
            "a new index",
            false,
            &.{ .{ .lea = .{ .rcx, indexed(rbx, 8, .rdx, .@"4") } }, .{ .number = .{ .add, .rdx, 1 } }, load, .{ .store = .{ at(.{ .reg = .rsi }, 0), .rdx } }, .ret },
            &.{ .dead, .{ .number = .{ .add, .rdx, 1 } }, .{ .load = .{ .rax, indexed(rbx, 24, .rdx, .@"4") } }, .{ .store = .{ at(.{ .reg = .rsi }, 0), .rdx } }, .ret },
        },
        .{ "a base that a call writes", false, &.{ .{ .lea = .{ .r13, at(rcx, 8) } }, .call, .{ .load = .{ .rax, at(.{ .reg = .r13 }, 0) } }, .{ .number = .{ .mov, .r13d, 1 } }, .ret }, &.{ .dead, .call, .{ .load = .{ .rax, at(rcx, 8) } }, .{ .number = .{ .mov, .r13d, 1 } }, .ret } },
        .{ "a base that is made from itself", false, &.{ .{ .lea = .{ .rbx, at(rbx, 8) } }, .{ .load = .{ .rax, at(rbx, 16) } }, .ret }, &.{ .{ .lea = .{ .rbx, at(rbx, 8) } }, folded, .ret } },

        .{ "an argument of a call", false, &.{ .{ .lea = .{ .rdi, at(rbx, 8) } }, .{ .load = .{ .rax, at(.{ .reg = .rdi }, 16) } }, .call, .ret }, &.{ .dead, folded, .call, .ret } },
        .{ "the result", false, &.{ .{ .lea = .{ .rax, at(rbx, 8) } }, .{ .store = .{ at(.{ .reg = .rax }, 16), .rdx } }, .ret }, &.{ .dead, .{ .store = .{ at(rbx, 24), .rdx } }, .ret } },
        .{ "a variable", false, &.{ .{ .variable = .rcx }, lea, load, .ret }, &.{ .{ .variable = .rcx }, .dead, folded, .ret } },
        .{ "a variable whose `lea` stays", true, &.{ .{ .variable = .rcx }, lea, load, .ret }, &.{ .{ .variable = .rcx }, lea, folded, .ret } },

        .{ "a use behind a jump", false, &.{ lea, .{ .jump = .{ ._z, 3 } }, load, load, .ret }, &.{ .dead, .{ .jump = .{ ._z, 3 } }, folded, load, .ret } },
        .{ "all uses behind a jump", true, &.{ lea, .{ .jump = .{ ._z, 3 } }, load, load, .ret }, &.{ .dead, .{ .jump = .{ ._z, 3 } }, folded, folded, .ret } },
        .{
            "another address on one path",
            false,
            &.{ lea, .{ .jump = .{ ._z, 3 } }, .{ .lea = .{ .rcx, at(rbx, 0) } }, load, .ret },
            &.{ .dead, .{ .jump = .{ ._z, 3 } }, .{ .lea = .{ .rcx, at(rbx, 0) } }, folded, .ret },
        },
        .{
            "a base that a loop changes",
            false,
            &.{ lea, load, .{ .number = .{ .add, .rbx, 8 } }, .{ .jump = .{ ._z, 1 } }, .ret },
            &.{ .dead, folded, .{ .number = .{ .add, .rbx, 8 } }, .{ .jump = .{ ._z, 1 } }, .ret },
        },
        .{
            "a loop that computes the address again",
            true,
            &.{ lea, load, .{ .number = .{ .add, .rbx, 8 } }, .{ .jump = .{ ._z, 0 } }, .ret },
            &.{ .dead, folded, .{ .number = .{ .add, .rbx, 8 } }, .{ .jump = .{ ._z, 0 } }, .ret },
        },

        .{ "rsp behind a push", false, &.{ .{ .lea = .{ .rcx, at(rsp, 8) } }, .{ .push = .rdx }, load, .ret }, &.{ .dead, .{ .push = .rdx }, .{ .load = .{ .rax, at(rsp, 24) } }, .ret } },
        .{ "rsp behind a pop", false, &.{ .{ .lea = .{ .rcx, at(rsp, 8) } }, .{ .pop = .rdx }, load, .ret }, &.{ .dead, .{ .pop = .rdx }, .{ .load = .{ .rax, at(rsp, 24) } }, .ret } },
        .{ "rsp behind a change of the frame", false, &.{ .{ .lea = .{ .rcx, at(rsp, 8) } }, .{ .number = .{ .sub, .rsp, 16 } }, load, .ret }, &.{ .dead, .{ .number = .{ .sub, .rsp, 16 } }, .{ .load = .{ .rax, at(rsp, 24) } }, .ret } },
        .{ "a slot", true, &.{ .{ .lea = .{ .rcx, at(slot, 8) } }, load, .ret }, &.{ .dead, .{ .load = .{ .rax, at(slot, 24) } }, .ret } },
        .{ "a slot behind a push", false, &.{ .{ .lea = .{ .rcx, at(slot, 8) } }, .{ .push = .rdx }, load, .ret }, &.{ .dead, .{ .push = .rdx }, .{ .load = .{ .rax, at(slot, 24) } }, .ret } },
        .{ "a slot behind a pop", false, &.{ .{ .lea = .{ .rcx, at(slot, 8) } }, .{ .pop = .rdx }, load, .ret }, &.{ .dead, .{ .pop = .rdx }, .{ .load = .{ .rax, at(slot, 24) } }, .ret } },
        .{ "a slot behind a change of the frame", false, &.{ .{ .lea = .{ .rcx, at(slot, 8) } }, .{ .number = .{ .sub, .rsp, 16 } }, load, .ret }, &.{ .dead, .{ .number = .{ .sub, .rsp, 16 } }, .{ .load = .{ .rax, at(slot, 24) } }, .ret } },
        .{ "another slot", false, &.{ .{ .lea = .{ .rcx, at(slot, 8) } }, load, .ret }, &.{ .dead, .{ .load = .{ .rax, at(other_slot, 24) } }, .ret } },

        .{
            "a store to a slot that a pointer reads",
            false,
            &.{ .{ .lea = .{ .rdi, at(slot, 0) } }, .{ .lea = .{ .rcx, at(slot, 0) } }, .{ .store = .{ at(rcx, 16), .rdx } }, .call, .ret },
            &.{ .{ .lea = .{ .rdi, at(slot, 0) } }, .dead, .dead, .call, .ret },
        },
        .{
            "a slot that changed through a pointer",
            false,
            &.{ .{ .lea = .{ .rcx, at(slot, 0) } }, .{ .lea = .{ .rsi, at(slot, 0) } }, .{ .store = .{ at(rcx, 0), .rdx } }, .{ .store = .{ at(.{ .reg = .rsi }, 0), .rbx } }, .{ .load = .{ .rax, at(rcx, 0) } }, .ret },
            &.{ .dead, .{ .lea = .{ .rsi, at(slot, 0) } }, .{ .store = .{ at(slot, 0), .rdx } }, .{ .store = .{ at(.{ .reg = .rsi }, 0), .rbx } }, .{ .move = .{ .rax, .rdx } }, .ret },
        },
        .{
            "a slot that is loaded again",
            true,
            &.{ .{ .lea = .{ .rcx, at(slot, 0) } }, .{ .lea = .{ .rsi, at(slot, 0) } }, .{ .store = .{ at(rcx, 0), .rdx } }, .{ .store = .{ at(.{ .reg = .rsi }, 0), .rbx } }, .{ .load = .{ .rax, at(rcx, 0) } }, .ret },
            &.{ .dead, .{ .lea = .{ .rsi, at(slot, 0) } }, .{ .store = .{ at(slot, 0), .rdx } }, .{ .store = .{ at(.{ .reg = .rsi }, 0), .rbx } }, .{ .load = .{ .rax, at(slot, 0) } }, .ret },
        },

        .{ "a symbol", true, &.{ .{ .lea = .{ .rcx, at(symbol, 8) } }, load, .ret }, &.{ .dead, .{ .load = .{ .rax, at(symbol, 24) } }, .ret } },
        .{ "another offset of a symbol", false, &.{ .{ .lea = .{ .rcx, at(symbol, 8) } }, load, .ret }, &.{ .dead, .{ .load = .{ .rax, at(symbol, 16) } }, .ret } },
        .{ "another symbol", false, &.{ .{ .lea = .{ .rcx, at(symbol, 8) } }, load, .ret }, &.{ .dead, .{ .load = .{ .rax, at(other_symbol, 24) } }, .ret } },
        .{ "another offset without a `lea`", false, &.{ .{ .load = .{ .rax, at(symbol, 8) } }, .ret }, &.{ .{ .load = .{ .rax, at(symbol, 16) } }, .ret } },
        .{ "a symbol and an index", true, &.{ .{ .lea = .{ .rcx, at(symbol, 8) } }, .{ .load = .{ .rax, indexed(rcx, 16, .rdx, .@"8") } }, .ret }, &.{ .dead, .{ .load = .{ .rax, indexed(symbol, 24, .rdx, .@"8") } }, .ret } },
        .{ "a call behind the last use", true, &.{ lea, load, .{ .move = .{ .rdi, .rax } }, .call, .ret }, &.{ .dead, folded, .{ .move = .{ .rdi, .rax } }, .call, .ret } },
        .{ "a base that is written behind the last use", true, &.{ lea, load, .{ .number = .{ .mov, .ebx, 1 } }, .{ .store = .{ at(.{ .reg = .rsi }, 0), .rbx } }, .ret }, &.{ .dead, folded, .{ .number = .{ .mov, .ebx, 1 } }, .{ .store = .{ at(.{ .reg = .rsi }, 0), .rbx } }, .ret } },
        .{ "the address is stored", true, &.{ lea, .{ .store = .{ at(rcx, 0), .rcx } }, .ret }, &.{ lea, .{ .store = .{ at(rcx, 0), .rcx } }, .ret } },
        .{ "the address is the index too", true, &.{ lea, .{ .load = .{ .rax, indexed(rcx, 0, .rcx, .@"1") } }, .ret }, &.{ lea, .{ .load = .{ .rax, indexed(rcx, 0, .rcx, .@"1") } }, .ret } },
        .{ "the address is multiplied", true, &.{ .{ .lea = .{ .rax, at(rbx, 8) } }, .{ .multiply = at(.{ .reg = .rax }, 0) }, .ret }, &.{ .{ .lea = .{ .rax, at(rbx, 8) } }, .{ .multiply = at(.{ .reg = .rax }, 0) }, .ret } },
        .{ "a high byte is stored", true, &.{ .{ .lea = .{ .rcx, at(.{ .reg = .r8 }, 8) } }, .{ .store = .{ .{ .base = rcx, .mod = .{ .rm = .{ .size = .byte } } }, .ah } }, .ret }, &.{ .{ .lea = .{ .rcx, at(.{ .reg = .r8 }, 8) } }, .{ .store = .{ .{ .base = rcx, .mod = .{ .rm = .{ .size = .byte } } }, .ah } }, .ret } },
        .{ "only two bytes are written", true, &.{ lea, .{ .load = .{ .cx, .{ .base = rcx, .mod = .{ .rm = .{ .size = .word } } } } }, .{ .store = .{ at(.{ .reg = .rsi }, 0), .rcx } }, .ret }, &.{ lea, .{ .load = .{ .cx, .{ .base = rcx, .mod = .{ .rm = .{ .size = .word } } } } }, .{ .store = .{ at(.{ .reg = .rsi }, 0), .rcx } }, .ret } },
        .{ "a symbol and a number", true, &.{ .{ .lea = .{ .rcx, at(symbol, 8) } }, .{ .fill = .{ at(rcx, 16), 1 } }, .ret }, &.{ .{ .lea = .{ .rcx, at(symbol, 8) } }, .{ .fill = .{ at(rcx, 16), 1 } }, .ret } },
        .{ "a symbol and an index in a `lea`", true, &.{ .{ .lea = .{ .rcx, at(symbol, 8) } }, .{ .lea = .{ .rax, indexed(rcx, 16, .rdx, .@"8") } }, .ret }, &.{ .{ .lea = .{ .rcx, at(symbol, 8) } }, .{ .lea = .{ .rax, indexed(rcx, 16, .rdx, .@"8") } }, .ret } },
        .{ "a symbol in a `lea` of 32 bits", true, &.{ .{ .lea = .{ .rcx, at(symbol, 8) } }, .{ .lea = .{ .eax, at(rcx, 16) } }, .ret }, &.{ .{ .lea = .{ .rcx, at(symbol, 8) } }, .{ .lea = .{ .eax, at(rcx, 16) } }, .ret } },
        .{ "an atomic sum", true, &.{ lea, .{ .add_store = .{ .@"lock _", at(rcx, 16), .rax } }, .ret }, &.{ .dead, .{ .add_store = .{ .@"lock _", at(rbx, 24), .rax } }, .ret } },
        .{ "a sum that is not atomic any more", false, &.{ lea, .{ .add_store = .{ .@"lock _", at(rcx, 16), .rax } }, .ret }, &.{ .dead, .{ .add_store = .{ ._, at(rbx, 24), .rax } }, .ret } },
        .{ "an atomic sum in a symbol", true, &.{ .{ .lea = .{ .rcx, at(symbol, 8) } }, .{ .add_store = .{ .@"lock _", indexed(rcx, 16, .rdx, .@"8"), .rax } }, .ret }, &.{ .dead, .{ .add_store = .{ .@"lock _", indexed(symbol, 24, .rdx, .@"8"), .rax } }, .ret } },
        .{ "a symbol and the largest offset", true, &.{ .{ .lea = .{ .rcx, at(symbol, (1 << 24) - 17) } }, load, .ret }, &.{ .dead, .{ .load = .{ .rax, at(symbol, (1 << 24) - 1) } }, .ret } },
        .{ "a symbol and an offset just above that", true, &.{ .{ .lea = .{ .rcx, at(symbol, (1 << 24) - 16) } }, load, .ret }, &.{ .{ .lea = .{ .rcx, at(symbol, (1 << 24) - 16) } }, load, .ret } },
        .{ "a symbol and the lowest offset", true, &.{ .{ .lea = .{ .rcx, at(symbol, -(1 << 24) - 15) } }, load, .ret }, &.{ .dead, .{ .load = .{ .rax, at(symbol, 1 - (1 << 24)) } }, .ret } },
        .{ "a symbol and an offset just below that", true, &.{ .{ .lea = .{ .rcx, at(symbol, -(1 << 24) - 16) } }, load, .ret }, &.{ .{ .lea = .{ .rcx, at(symbol, -(1 << 24) - 16) } }, load, .ret } },
        .{ "the largest offset of all", true, &.{ .{ .lea = .{ .rcx, at(rbx, std.math.maxInt(i32) - 16) } }, load, .ret }, &.{ .dead, .{ .load = .{ .rax, at(rbx, std.math.maxInt(i32)) } }, .ret } },
        .{ "a symbol and a large offset", true, &.{ .{ .lea = .{ .rcx, at(symbol, 1 << 24) } }, load, .ret }, &.{ .{ .lea = .{ .rcx, at(symbol, 1 << 24) } }, load, .ret } },
    };
};

test "an address that is part of the instruction instead of a `lea`" {
    for (folds.list) |case| {
        const name, const is_right, const before, const after = case;
        errdefer std.debug.print("{s}\n", .{name});
        if (is_right) try Test.check(before, after) else try std.testing.expectError(error.SlotCheckFailed, Test.check(before, after));
    }
}

test "a `lea` goes away if all instructions that use it can have its address" {
    // One `lea` has to stay in the code before the change of these, or both of `stays_twice`.
    const stays = [_][]const u8{
        "one index of two",
        "a scaled address",
        "the scale only for the base",
        "the scale only for the offset",
        "an offset that wraps around",
        "an address of 32 bits",
        "a new base",
        "a base that is restored",
        "a new low byte of the base",
        "a new index",
        "a base that a call writes",
        "a base that is made from itself",
        "an argument of a call",
        "the result",
        "a variable",
        "a variable whose `lea` stays",
        "a use behind a jump",
        "all uses behind a jump",
        "a base that a loop changes",
        "rsp behind a push",
        "rsp behind a pop",
        "rsp behind a change of the frame",
        "a slot behind a push",
        "a slot behind a pop",
        "a slot behind a change of the frame",
        "a store to a slot that a pointer reads",
        "the address is stored",
        "the address is the index too",
        "the address is multiplied",
        "a high byte is stored",
        "only two bytes are written",
        "a symbol and a number",
        "a symbol and a large offset",
        "a symbol and an offset just above that",
        "a symbol and an offset just below that",
    };
    const stays_twice = [_][]const u8{
        "another address on one path",
        "a symbol and an index in a `lea`",
        "a symbol in a `lea` of 32 bits",
    };
    var failed: u32 = 0;
    for (folds.list) |case| {
        const name, _, const before, _ = case;
        const expected: usize = expected: {
            for (stays) |other| if (std.mem.eql(u8, name, other)) break :expected 1;
            for (stays_twice) |other| if (std.mem.eql(u8, name, other)) break :expected 2;
            break :expected 0;
        };
        errdefer std.debug.print("{s}\n", .{name});
        const left = try Test.leasAfterPass(before, .absolute);
        if (left == expected) continue;
        std.debug.print("{s}: {d} are left, not {d}\n", .{ name, left, expected });
        failed += 1;
    }
    try std.testing.expectEqual(0, failed);
}

test "an address relative to the instruction has no index" {
    const lea: Test.Line = .{ .lea = .{ .rcx, Test.qword(.{ .uav = .{ .val = @fromBackingInt(500), .orig_ty = @fromBackingInt(501) } }, 8) } };
    const load: Test.Line = .{ .load = .{ .rax, Test.qword(.{ .reg = .rcx }, 16) } };
    const load_item: Test.Line = .{ .load = .{ .rax, Test.indexed(.{ .reg = .rcx }, 16, .rdx, .@"8") } };
    for ([_]Addresses.Symbols{ .none, .pcrel, .absolute }, [_]usize{ 1, 0, 0 }, [_]usize{ 1, 1, 0 }) |symbols, left, left_with_index| {
        try std.testing.expectEqual(left, try Test.leasAfterPass(&.{ lea, load, .ret }, symbols));
        try std.testing.expectEqual(left_with_index, try Test.leasAfterPass(&.{ lea, load_item, .ret }, symbols));
    }
}

test "a load with a sign from an address that another instruction computed" {
    const symbol: bits.Memory.Base = .{ .uav = .{ .val = @fromBackingInt(500), .orig_ty = @fromBackingInt(501) } };
    for ([_]Addresses.Symbols{ .none, .pcrel, .absolute }, [_]usize{ 1, 0, 0 }) |symbols, left| {
        const lines = [_]Test.Line{
            .{ .lea = .{ .rdx, Test.qword(symbol, 8) } },
            .{ .load = .{ .cx, Test.at(.{ .reg = .rdx }, 2, .word) } },
            .{ .extend = .{ .movsx, .eax, .cx } },
            .ret,
        };
        try std.testing.expectEqual(0, try Test.extensionsAfterPass(&lines, symbols));
        try std.testing.expectEqual(left, try Test.leasAfterPass(&lines, symbols));
        const direct = [_]Test.Line{ .{ .load = .{ .cx, Test.at(symbol, 2, .word) } }, .{ .extend = .{ .movsx, .eax, .cx } }, .ret };
        try std.testing.expectEqual(left, try Test.extensionsAfterPass(&direct, symbols));
    }
}

/// The code of `b += 1` and its like: what it was, how many instructions are left, what it could be, and whether that is
/// right.
/// `b` is r13 and what is computed is in r12, both of which are read at the end.
const retargets = struct {
    const at = Test.at;
    const qword = Test.qword;
    const rbx: bits.Memory.Base = .{ .reg = .rbx };
    const r12: bits.Memory.Base = .{ .reg = .r12 };
    const r13: bits.Memory.Base = .{ .reg = .r13 };
    const copy: Test.Line = .{ .move = .{ .r12, .r13 } };
    const copy_4: Test.Line = .{ .move = .{ .r12d, .r13d } };
    const back: Test.Line = .{ .move = .{ .r13, .r12 } };
    const back_4: Test.Line = .{ .move = .{ .r13d, .r12d } };
    const add: Test.Line = .{ .number = .{ .add, .r12, 1 } };
    const add_4: Test.Line = .{ .number = .{ .add, .r12d, 1 } };
    const add_1: Test.Line = .{ .number = .{ .add, .r12b, 1 } };
    const added: Test.Line = .{ .number = .{ .add, .r13, 1 } };
    const added_4: Test.Line = .{ .number = .{ .add, .r13d, 1 } };
    const added_1: Test.Line = .{ .number = .{ .add, .r13b, 1 } };
    /// Reads all of the result, and nothing reads r12 behind this.
    const use: Test.Line = .{ .store = .{ qword(rbx, 0), .r13 } };
    const zero: Test.Line = .{ .two = .{ .xor, .r13d, .r13d } };
    const store: Test.Line = .{ .store = .{ qword(rbx, 8), .r12 } };
    const stored: Test.Line = .{ .store = .{ qword(rbx, 8), .r13 } };
    const end = [_]Test.Line{ use, .{ .number = .{ .mov, .r12d, 0 } }, .{ .move = .{ .rax, .r12 } }, .ret };

    const Case = struct { []const u8, usize, bool, []const Test.Line, []const Test.Line };
    /// Without `end`.
    const list = [_]Case{
        .{ "8 bytes", 1, true, &.{ copy, add, back }, &.{ .dead, added, .dead } },
        .{ "4 bytes", 1, true, &.{ copy_4, add_4, back_4 }, &.{ .dead, added_4, .dead } },
        .{ "no first copy", 2, true, &.{ .{ .load = .{ .r12, qword(rbx, 8) } }, add, back }, &.{ .{ .load = .{ .r13, qword(rbx, 8) } }, added, .dead } },
        .{ "the address of the load", 1, true, &.{ .{ .load = .{ .r12, qword(r13, 8) } }, back }, &.{ .{ .load = .{ .r13, qword(r13, 8) } }, .dead } },
        .{ "an old value in the address", 1, true, &.{ .{ .load = .{ .r12, qword(r12, 8) } }, back }, &.{ .{ .load = .{ .r13, qword(r12, 8) } }, .dead } },
        .{ "a new value in an address", 3, true, &.{ copy, add, .{ .load = .{ .rdx, qword(r12, 8) } }, .{ .store = .{ qword(rbx, 8), .rdx } }, back }, &.{ .dead, added, .{ .load = .{ .rdx, qword(r13, 8) } }, .{ .store = .{ qword(rbx, 8), .rdx } }, .dead } },

        .{ "a bit above 4 bytes", 4, false, &.{ .{ .move = .{ .r12d, .r13d } }, .{ .bit = .{ ._s, .r12, 32 } }, .{ .store = .{ qword(rbx, 8), .r12 } }, back_4 }, &.{ .{ .move = .{ .r13d, .r13d } }, .{ .bit = .{ ._s, .r13, 32 } }, .{ .store = .{ qword(rbx, 8), .r13 } }, .dead } },
        .{ "a bit above 4 bytes that goes away", 3, true, &.{ copy_4, .{ .bit = .{ ._s, .r12, 32 } }, add_4, back_4 }, &.{ .{ .move = .{ .r13d, .r13d } }, .{ .bit = .{ ._s, .r13, 32 } }, added_4, .dead } },
        .{ "a bit that is only read", 6, false, &.{ copy, .{ .bit = .{ ._s, .r12, 32 } }, .{ .bit = .{ ._, .r12d, 0 } }, .{ .set = .dl }, .{ .store = .{ at(rbx, 8, .byte), .dl } }, back_4 }, &.{ .dead, .{ .bit = .{ ._s, .r13, 32 } }, .{ .bit = .{ ._, .r13d, 0 } }, .{ .set = .dl }, .{ .store = .{ at(rbx, 8, .byte), .dl } }, .dead } },
        .{ "all bytes of a copy of 4", 2, false, &.{ copy_4, add, back }, &.{ .dead, added, .dead } },
        .{ "a copy of 4 that is read before", 3, false, &.{ copy_4, .{ .store = .{ qword(rbx, 8), .r12 } }, add_4, back_4 }, &.{ .dead, .{ .store = .{ qword(rbx, 8), .r13 } }, added_4, .dead } },
        .{ "8 bytes into 4", 3, false, &.{ copy, add, back_4 }, &.{ .dead, added, .dead } },
        .{ "4 of 8 bytes into 8", 1, true, &.{ copy, add_4, back }, &.{ .dead, added_4, .dead } },
        .{ "1 byte that leaves zeros", 2, true, &.{ copy_4, add_4, add_1, back_4 }, &.{ .dead, added_4, added_1, .dead } },
        .{ "all 8 bytes are read behind 1 byte and in front of the zeros", 4, false, &.{ copy_4, add_1, store, add_4, back_4 }, &.{ .dead, added_1, stored, added_4, .dead } },
        .{ "all 8 bytes are read behind the zeros", 3, true, &.{ copy_4, add_1, add_4, store, back_4 }, &.{ .dead, added_1, added_4, stored, .dead } },
        .{ "1 byte of 8", 1, true, &.{ copy, add_1, back }, &.{ .dead, added_1, .dead } },
        .{ "1 byte of 8 into 4", 3, false, &.{ copy, add_1, back_4 }, &.{ .dead, added_1, .dead } },
        .{ "a copy of 1 byte", 3, false, &.{ copy, add_1, .{ .move = .{ .r13b, .r12b } } }, &.{ .dead, added_1, .dead } },
        .{ "a copy of 1 byte to 8", 3, false, &.{ .{ .number = .{ .mov, .r12d, 5 } }, add, .{ .move = .{ .r13b, .r12b } } }, &.{ .{ .number = .{ .mov, .r13d, 5 } }, added, .dead } },
        .{ "a copy of 2 bytes to 8", 3, false, &.{ .{ .number = .{ .mov, .r12d, 5 } }, add, .{ .move = .{ .r13w, .r12w } } }, &.{ .{ .number = .{ .mov, .r13d, 5 } }, added, .dead } },
        .{ "an extension at the end", 3, false, &.{ copy, add, .{ .extend = .{ .movzx, .r13d, .r12b } } }, &.{ .dead, added, .dead } },
        .{ "an extension in between", 2, true, &.{ copy, add, .{ .extend = .{ .movsx, .r12d, .r12b } }, back_4 }, &.{ .dead, added, .{ .extend = .{ .movsx, .r13d, .r13b } }, .dead } },
        .{ "an extension at the start", 2, true, &.{ .{ .extend = .{ .movzx, .r12d, .r13b } }, add_4, back_4 }, &.{ .{ .extend = .{ .movzx, .r13d, .r13b } }, added_4, .dead } },

        // r12 gets another value, so the extension can not read it instead of r13.
        .{ "the source is read as 4 bytes behind the copy, and the target as 1", 6, true, &.{ .{ .number = .{ .mov, .r12d, 256 } }, .{ .number = .{ .mov, .r12b, 1 } }, back_4, .{ .number = .{ .cmp, .r12d, 1 } }, .{ .set = .dl }, .{ .store = .{ at(rbx, 8, .byte), .dl } }, .{ .number = .{ .mov, .r12d, 7 } }, .{ .extend = .{ .movzx, .r13d, .r13b } } }, &.{ .{ .number = .{ .mov, .r13d, 256 } }, .{ .number = .{ .mov, .r13b, 1 } }, .dead, .{ .number = .{ .cmp, .r13d, 1 } }, .{ .set = .dl }, .{ .store = .{ at(rbx, 8, .byte), .dl } }, .{ .number = .{ .mov, .r12d, 7 } }, .{ .extend = .{ .movzx, .r13d, .r13b } } } },
        .{ "the same without the other 3 bytes", 6, false, &.{ .{ .number = .{ .mov, .r12d, 256 } }, .{ .number = .{ .mov, .r12b, 1 } }, back_4, .{ .number = .{ .cmp, .r12d, 1 } }, .{ .set = .dl }, .{ .store = .{ at(rbx, 8, .byte), .dl } }, .{ .number = .{ .mov, .r12d, 7 } }, .{ .extend = .{ .movzx, .r13d, .r13b } } }, &.{ .dead, .{ .number = .{ .mov, .r13b, 1 } }, .dead, .{ .number = .{ .cmp, .r13d, 1 } }, .{ .set = .dl }, .{ .store = .{ at(rbx, 8, .byte), .dl } }, .{ .number = .{ .mov, .r12d, 7 } }, .{ .extend = .{ .movzx, .r13d, .r13b } } } },
        .{ "the old value is read before the change", 2, true, &.{ copy, .{ .store = .{ qword(rbx, 8), .r13 } }, add, back }, &.{ .dead, .{ .store = .{ qword(rbx, 8), .r13 } }, added, .dead } },
        .{ "the old value is read behind the change", 4, false, &.{ copy, add, .{ .store = .{ qword(rbx, 8), .r13 } }, back }, &.{ .dead, added, .{ .store = .{ qword(rbx, 8), .r13 } }, .dead } },
        .{ "the old value is read behind a change of 1 byte", 4, false, &.{ copy, add_1, .{ .store = .{ qword(rbx, 8), .r13 } }, back }, &.{ .dead, added_1, .{ .store = .{ qword(rbx, 8), .r13 } }, .dead } },
        .{ "1 byte of the old value changes", 5, false, &.{ copy, .{ .number = .{ .add, .r13b, 1 } }, .{ .store = .{ qword(rbx, 8), .r13 } }, add, back }, &.{ .dead, .{ .number = .{ .add, .r13b, 1 } }, .{ .store = .{ qword(rbx, 8), .r13 } }, added, .dead } },
        .{ "a sum with the old value", 1, true, &.{ copy, .{ .two = .{ .add, .r12, .r13 } }, back }, &.{ .dead, .{ .two = .{ .add, .r13, .r13 } }, .dead } },
        .{ "a sum with the old value behind the change", 4, false, &.{ copy, add, .{ .two = .{ .add, .r12, .r13 } }, back }, &.{ .dead, added, .{ .two = .{ .add, .r13, .r13 } }, .dead } },
        .{ "a comparison with the old value", 6, false, &.{ copy, add, .{ .two = .{ .cmp, .r12, .r13 } }, .{ .set = .dl }, .{ .store = .{ at(rbx, 8, .byte), .dl } }, back }, &.{ .dead, added, .{ .two = .{ .cmp, .r13, .r13 } }, .{ .set = .dl }, .{ .store = .{ at(rbx, 8, .byte), .dl } }, .dead } },
        .{ "an address with the old value", 5, false, &.{ copy, add, .{ .load = .{ .rdx, Test.indexed(r12, 0, .r13, .@"1") } }, .{ .store = .{ qword(rbx, 8), .rdx } }, back }, &.{ .dead, added, .{ .load = .{ .rdx, Test.indexed(r13, 0, .r13, .@"1") } }, .{ .store = .{ qword(rbx, 8), .rdx } }, .dead } },

        .{ "only 1 byte is set", 3, false, &.{ .{ .number = .{ .cmp, .rdx, 0 } }, .{ .set = .r12b }, back_4 }, &.{ .{ .number = .{ .cmp, .rdx, 0 } }, .{ .set = .r13b }, .dead } },
        .{ "zero and 1 byte", 3, true, &.{ .{ .two = .{ .xor, .r12d, .r12d } }, .{ .number = .{ .cmp, .rdx, 0 } }, .{ .set = .r12b }, back_4 }, &.{ .{ .two = .{ .xor, .r13d, .r13d } }, .{ .number = .{ .cmp, .rdx, 0 } }, .{ .set = .r13b }, .dead } },
        .{ "a register that is not zero", 1, false, &.{ .{ .two = .{ .xor, .r12d, .r12d } }, back_4 }, &.{ .{ .two = .{ .xor, .r13d, .r12d } }, .dead } },

        .{ "the end of a function", 3, true, &.{ copy, add, back, .restore, .cfi }, &.{ .dead, added, .dead, .restore, .cfi } },
        .{ "a conversion behind the copy", 2, true, &.{ copy, add, back, .{ .convert = .{ .edx, at(rbx, 8, .dword) } } }, &.{ .dead, added, .dead, .{ .convert = .{ .edx, at(rbx, 8, .dword) } } } },
        .{ "zero from two copies of a value", 2, true, &.{ .{ .load = .{ .r13, qword(rbx, 8) } }, copy, .{ .two = .{ .xor, .r12, .r13 } }, back }, &.{ .{ .load = .{ .r13, qword(rbx, 8) } }, .dead, .{ .two = .{ .xor, .r13, .r13 } }, .dead } },
        .{ "a jump that needs neither", 5, true, &.{ .{ .jump = .{ ._mp, 3 } }, zero, .{ .jump = .{ ._mp, 8 } }, copy, add, .{ .jump = .{ ._z, 1 } }, back }, &.{ .{ .jump = .{ ._mp, 3 } }, zero, .{ .jump = .{ ._mp, 8 } }, .dead, added, .{ .jump = .{ ._z, 1 } }, .dead } },
        .{
            "a jump that needs the flags, in front of the zeros",
            9,
            true,
            &.{ .{ .jump = .{ ._mp, 5 } }, .{ .set = .dl }, .{ .store = .{ at(rbx, 8, .byte), .dl } }, zero, .{ .jump = .{ ._mp, 11 } }, .{ .number = .{ .cmp, .rdx, 0 } }, copy_4, add_1, .{ .jump = .{ ._z, 1 } }, add_4, back_4 },
            &.{ .{ .jump = .{ ._mp, 5 } }, .{ .set = .dl }, .{ .store = .{ at(rbx, 8, .byte), .dl } }, zero, .{ .jump = .{ ._mp, 11 } }, .{ .number = .{ .cmp, .rdx, 0 } }, .dead, added_1, .{ .jump = .{ ._z, 1 } }, added_4, .dead },
        },
        .{
            "a jump that needs the flags and the old value, in front of the zeros",
            11,
            false,
            &.{ .{ .jump = .{ ._mp, 5 } }, .{ .set = .dl }, .{ .store = .{ at(rbx, 8, .byte), .dl } }, stored, .{ .jump = .{ ._mp, 11 } }, .{ .number = .{ .cmp, .rdx, 0 } }, copy_4, add_1, .{ .jump = .{ ._z, 1 } }, add_4, back_4 },
            &.{ .{ .jump = .{ ._mp, 5 } }, .{ .set = .dl }, .{ .store = .{ at(rbx, 8, .byte), .dl } }, stored, .{ .jump = .{ ._mp, 11 } }, .{ .number = .{ .cmp, .rdx, 0 } }, .dead, added_1, .{ .jump = .{ ._z, 1 } }, added_4, .dead },
        },
        .{ "a jump that needs the old value", 4, false, &.{ copy, add, .{ .jump = .{ ._z, 4 } }, back }, &.{ .dead, added, .{ .jump = .{ ._z, 4 } }, .dead } },
        .{ "a label", 5, true, &.{ copy, .{ .jump = .{ ._z, 3 } }, add, .{ .number = .{ .add, .r12, 2 } }, back }, &.{ copy, .{ .jump = .{ ._z, 3 } }, add, .{ .number = .{ .add, .r12, 2 } }, back } },
        .{ "a call", 4, true, &.{ copy, .call, add, back }, &.{ copy, .call, add, back } },
        .{ "a loop", 3, true, &.{ copy, add, back, .{ .number = .{ .cmp, .r13, 9 } }, .{ .jump = .{ ._nz, 0 } } }, &.{ .dead, added, .dead, .{ .number = .{ .cmp, .r13, 9 } }, .{ .jump = .{ ._nz, 0 } } } },
        .{ "a loop that needs the result", 6, false, &.{ .{ .number = .{ .add, .r12, 3 } }, .{ .store = .{ qword(rbx, 8), .r12 } }, copy, add, back, .{ .jump = .{ ._nz, 0 } } }, &.{ .{ .number = .{ .add, .r12, 3 } }, .{ .store = .{ qword(rbx, 8), .r12 } }, .dead, added, .dead, .{ .jump = .{ ._nz, 0 } } } },
        .{ "an overflow that needs the old value", 4, false, &.{ copy, add, .{ .jump = .{ ._o, 4 } }, back }, &.{ .dead, added, .{ .jump = .{ ._o, 4 } }, .dead } },
        .{ "an overflow that needs only the new value", 8, false, &.{ .{ .jump = .{ ._mp, 4 } }, zero, .{ .store = .{ qword(rbx, 8), .r12 } }, .{ .jump = .{ ._mp, 8 } }, copy, add, .{ .jump = .{ ._o, 1 } }, back }, &.{ .{ .jump = .{ ._mp, 4 } }, zero, .{ .store = .{ qword(rbx, 8), .r12 } }, .{ .jump = .{ ._mp, 8 } }, .dead, added, .{ .jump = .{ ._o, 1 } }, .dead } },
        .{ "an overflow that needs neither", 5, true, &.{ .{ .jump = .{ ._mp, 3 } }, zero, .{ .jump = .{ ._mp, 7 } }, copy, add, .{ .jump = .{ ._o, 1 } }, back }, &.{ .{ .jump = .{ ._mp, 3 } }, zero, .{ .jump = .{ ._mp, 7 } }, .dead, added, .{ .jump = .{ ._o, 1 } }, .dead } },

        .{ "a sum with memory", 2, true, &.{ .{ .move = .{ .r12, .rdx } }, .{ .add_load = .{ .r12, qword(rbx, 8) } }, back }, &.{ .{ .move = .{ .r13, .rdx } }, .{ .add_load = .{ .r13, qword(rbx, 8) } }, .dead } },
        .{ "a copy of 4 without another write of 4", 2, false, &.{ copy_4, add_1, back_4 }, &.{ .dead, added_1, .dead } },
        .{ "a copy of 4 next to the 8 bytes", 4, false, &.{ copy_4, .{ .store = .{ qword(rbx, 8), .r13 } }, add_1, back_4 }, &.{ .{ .move = .{ .r13d, .r13d } }, .{ .store = .{ qword(rbx, 8), .r13 } }, added_1, .dead } },

        .{ "the source is read behind a label that others reach", 5, false, &.{ .{ .jump = .{ ._z, 4 } }, copy, add, back, store }, &.{ .{ .jump = .{ ._z, 4 } }, .dead, added, .dead, stored } },
        .{ "1 byte of the source is new behind the copy", 5, false, &.{ copy, add, back, .{ .number = .{ .mov, .r12b, 1 } }, store }, &.{ .dead, added, .dead, .{ .number = .{ .mov, .r13b, 1 } }, stored } },
        .{ "several copies", 3, true, &.{ .{ .load = .{ .r12, qword(rbx, 8) } }, .{ .move = .{ .rdx, .r12 } }, .{ .number = .{ .add, .rdx, 1 } }, .{ .move = .{ .r12, .rdx } }, add, back }, &.{ .{ .load = .{ .r13, qword(rbx, 8) } }, .dead, added, .dead, added, .dead } },

        .{ "the source is read behind the copy", 2, true, &.{ copy, add, back, store }, &.{ .dead, added, .dead, stored } },
        .{ "the source changes behind the copy", 5, false, &.{ copy, add, back, add, store }, &.{ .dead, added, .dead, added, stored } },
        .{ "1 byte of the source changes behind the copy", 5, false, &.{ copy, add, back, add_1, store }, &.{ .dead, added, .dead, added_1, stored } },
        .{ "the result changes behind the copy", 5, false, &.{ copy, add, back, added, store }, &.{ .dead, added, .dead, added, stored } },
        .{ "1 byte of the result changes behind the copy", 5, false, &.{ copy, add, back, added_1, store }, &.{ .dead, added, .dead, added_1, stored } },
        .{ "a call through the source behind the copy", 5, false, &.{ copy, add, back, .call, store }, &.{ .dead, added, .dead, .call, stored } },
        .{ "another path reads the source", 6, false, &.{ copy, add, back, .{ .jump = .{ ._z, 5 } }, added, store }, &.{ .dead, added, .dead, .{ .jump = .{ ._z, 5 } }, added, stored } },
        .{ "the source is read behind a label", 5, true, &.{ copy, add, back, .{ .jump = .{ ._z, 4 } }, store }, &.{ copy, add, back, .{ .jump = .{ ._z, 4 } }, store } },
        .{ "variables", 4, true, &.{ .{ .variable = .r12 }, copy, add, back }, &.{ .{ .variable = .r12 }, copy, add, back } },
    };

    /// Only for the check: the pass does not do these.
    const other = [_]Case{
        .{ "all 8 bytes are read, with a copy to itself", 0, true, &.{ copy_4, add_1, store, add_4, back_4 }, &.{ .{ .move = .{ .r13d, .r13d } }, added_1, stored, added_4, .dead } },
        .{ "8 bytes behind a write of 1, of which 4 were the same", 0, false, &.{ copy_4, add_1, store, zero }, &.{ .dead, added_1, stored, zero } },
        .{ "4 bytes behind a write of 1, of which 4 were the same", 0, true, &.{ copy_4, add_1, .{ .store = .{ at(rbx, 8, .dword), .r12d } }, zero }, &.{ .dead, added_1, .{ .store = .{ at(rbx, 8, .dword), .r13d } }, zero } },
        .{ "1 byte in a register with other bytes", 0, false, &.{ .{ .number = .{ .cmp, .rdx, 0 } }, .{ .set = .r12b }, store, zero }, &.{ .{ .number = .{ .cmp, .rdx, 0 } }, .{ .set = .r13b }, stored, zero } },
        .{ "1 byte in a register with the same bytes", 0, true, &.{ copy, .{ .number = .{ .cmp, .rdx, 0 } }, .{ .set = .r12b }, store, zero }, &.{ copy, .{ .number = .{ .cmp, .rdx, 0 } }, .{ .set = .r13b }, stored, zero } },
        .{ "the register that has the result no more", 0, false, &.{ copy, add, store, zero }, &.{ copy, added, store, zero } },
        .{ "the register that has it now", 0, true, &.{ copy, add, store, zero }, &.{ copy, added, stored, zero } },
        .{ "flags of the other register", 0, true, &.{ .{ .number = .{ .add, .rdx, 1 } }, copy, add, .{ .set = .dl }, .{ .store = .{ at(rbx, 8, .byte), .dl } }, back }, &.{ .dead, .dead, added, .{ .set = .dl }, .{ .store = .{ at(rbx, 8, .byte), .dl } }, .dead } },
        .{ "zero from 4 bytes of a value", 0, true, &.{ copy_4, .{ .two = .{ .sub, .r12d, .r13d } }, back_4 }, &.{ .dead, .{ .two = .{ .sub, .r13d, .r13d } }, .dead } },
        .{ "zero from two values of which 4 bytes are the same", 0, false, &.{ copy_4, .{ .two = .{ .xor, .r12, .r13 } }, back }, &.{ .dead, .{ .two = .{ .xor, .r13, .r13 } }, .dead } },
        .{ "zero from two values", 0, false, &.{ copy, add, .{ .two = .{ .sub, .r12, .r13 } }, back }, &.{ .dead, added, .{ .two = .{ .sub, .r13, .r13 } }, .dead } },
        .{ "the same value twice, but another one in the new code", 0, false, &.{ copy, .{ .two = .{ .xor, .r12, .r13 } }, back }, &.{ .dead, .{ .two = .{ .xor, .r13, .rdx } }, .dead } },
        .{ "zero from two values that are the same only in the new code", 0, false, &.{ copy, add, .{ .two = .{ .xor, .r12, .r13 } }, back }, &.{ copy, .dead, .{ .two = .{ .xor, .r13, .r13 } }, .dead } },
        .{ "zero from two values of 1 byte", 0, false, &.{ copy, .{ .number = .{ .cmp, .rdx, 0 } }, .{ .set = .r12b }, .{ .two = .{ .xor, .r12d, .r13d } }, back_4 }, &.{ .dead, .{ .number = .{ .cmp, .rdx, 0 } }, .{ .set = .r13b }, .{ .two = .{ .xor, .r13d, .r13d } }, .dead } },
        .{ "the stack pointer", 0, false, &.{ .{ .lea = .{ .r12, qword(.{ .reg = .rsp }, 8) } }, store, zero }, &.{ .{ .lea = .{ .rsp, qword(.{ .reg = .rsp }, 8) } }, .{ .store = .{ qword(rbx, 8), .rsp } }, zero } },
    };

    /// The count of a shift has to be in cl, and ah to bh cannot be next to r13.
    const fixed = [_]Case{
        .{ "the count of a shift", 3, false, &.{ .{ .load = .{ .rcx, qword(rbx, 8) } }, .{ .shift = .{ ._l, .rdx, .cl } }, .{ .move = .{ .r13, .rcx } } }, &.{} },
        .{ "a shift by cl", 1, true, &.{ copy, .{ .shift = .{ ._l, .r12, .cl } }, back }, &.{ .dead, .{ .shift = .{ ._l, .r13, .cl } }, .dead } },
        .{ "a high byte", 4, false, &.{ .{ .load = .{ .rdx, qword(rbx, 8) } }, .{ .store = .{ at(rbx, 8, .byte), .dh } }, .{ .number = .{ .add, .rdx, 1 } }, .{ .move = .{ .r13, .rdx } } }, &.{} },
        .{ "a high byte next to it", 4, false, &.{ .{ .load = .{ .rdx, qword(rbx, 8) } }, .{ .store = .{ at(.{ .reg = .rdx }, 8, .byte), .ah } }, .{ .number = .{ .add, .rdx, 1 } }, .{ .move = .{ .r13, .rdx } } }, &.{} },
        .{ "the product", 2, false, &.{ .{ .multiply = qword(rbx, 8) }, .{ .move = .{ .r13, .rax } } }, &.{} },
    };
};

test "a result that is computed where a copy put it" {
    for (retargets.list ++ retargets.fixed ++ retargets.other) |case| {
        const name, _, const is_right, const before, const after = case;
        if (after.len == 0) continue;
        errdefer std.debug.print("{s}\n", .{name});
        const old = try std.mem.concat(Test.gpa, Test.Line, &.{ before, &retargets.end });
        defer Test.gpa.free(old);
        const new = try std.mem.concat(Test.gpa, Test.Line, &.{ after, &retargets.end });
        defer Test.gpa.free(new);
        if (is_right) try Test.check(old, new) else try std.testing.expectError(error.SlotCheckFailed, Test.check(old, new));
    }
}

test "copies go away if what they copy can be computed in place" {
    var failed: u32 = 0;
    for (retargets.list ++ retargets.fixed) |case| {
        const name, const expected, _, const before, _ = case;
        errdefer std.debug.print("{s}\n", .{name});
        const lines = try std.mem.concat(Test.gpa, Test.Line, &.{ before, &retargets.end });
        defer Test.gpa.free(lines);
        const left = try Test.countAfterPass(lines);
        // The three at the end are not counted.
        if (left == expected + 3) continue;
        std.debug.print("{s}: {d} are left, not {d}\n", .{ name, left, expected + 3 });
        failed += 1;
    }
    try std.testing.expectEqual(0, failed);
}

/// Two switches: one jumps to lines that read rcx, the other one to lines that read rdx.
const jump_tables = struct {
    const Line = Test.Line;
    const ecx: Line = .{ .number = .{ .mov, .ecx, 1 } };
    const edx: Line = .{ .number = .{ .mov, .edx, 2 } };
    const targets = [_]Line{
        // 5
        .{ .move = .{ .rax, .rcx } },
        .ret,
        // 7
        .{ .move = .{ .rax, .rdx } },
        .ret,
        // 9
        .{ .number = .{ .mov, .eax, 3 } },
        .ret,
    };
    const reads_rcx = [_]Index{ 5, 9, 5 };
    const reads_rdx = [_]Index{ 9, 7 };
    const both = reads_rcx ++ reads_rdx;

    fn entry(disp: i32) bits.Memory {
        return Test.indexed(.table, disp, .rsi, .@"8");
    }

    fn code(first: Line, first_jump: Line, second: Line, second_jump: Line) [11]Line {
        return [_]Line{ .{ .jump = .{ ._z, 3 } }, first, first_jump, second, second_jump } ++ targets;
    }

    const to_rcx: Line = .{ .table_jump = entry(0) };
    const to_rdx: Line = .{ .table_jump = entry(3 * 8) };

    /// The tables, the code before and after, whether that is right, and whether the passes do it.
    const Case = struct { []const u8, []const Index, [11]Line, [11]Line, bool, bool };
    const list = [_]Case{
        .{ "only the other table needs it", &both, code(edx, to_rcx, ecx, to_rdx), code(.dead, to_rcx, .dead, to_rdx), true, true },
        .{ "the tables in another order", &(reads_rdx ++ reads_rcx), code(edx, .{ .table_jump = entry(2 * 8) }, ecx, .{ .table_jump = entry(0) }), code(.dead, .{ .table_jump = entry(2 * 8) }, .dead, .{ .table_jump = entry(0) }), true, true },
        .{ "its own table needs it", &both, code(ecx, to_rcx, edx, to_rdx), code(ecx, to_rcx, edx, to_rdx), true, true },
        .{ "the first table needs it", &both, code(ecx, to_rcx, edx, to_rdx), code(.dead, to_rcx, edx, to_rdx), false, false },
        .{ "the second table needs it", &both, code(ecx, to_rcx, edx, to_rdx), code(ecx, to_rcx, .dead, to_rdx), false, false },
        .{ "the first jump takes the second table", &both, code(ecx, to_rcx, edx, to_rdx), code(ecx, to_rdx, edx, to_rdx), false, false },
        .{ "the second jump takes the first table", &both, code(ecx, to_rcx, edx, to_rdx), code(ecx, to_rcx, edx, to_rcx), false, false },
        .{ "two jumps through one table", &reads_rcx, code(ecx, to_rcx, edx, to_rcx), code(ecx, to_rcx, .dead, to_rcx), true, true },
        .{ "a second jump through a table", &both, code(edx, to_rdx, edx, to_rdx), code(edx, to_rdx, .dead, to_rdx), false, false },
        .{ "distances", &both, code(edx, .{ .distance_jump = .{ .rdi, entry(0) } }, ecx, .{ .distance_jump = .{ .rdi, entry(3 * 8) } }), code(.dead, .{ .distance_jump = .{ .rdi, entry(0) } }, .dead, .{ .distance_jump = .{ .rdi, entry(3 * 8) } }), true, true },
        .{ "distances to where it is needed", &both, code(ecx, .{ .distance_jump = .{ .rdi, entry(0) } }, edx, .{ .distance_jump = .{ .rdi, entry(3 * 8) } }), code(ecx, .{ .distance_jump = .{ .rdi, entry(0) } }, .dead, .{ .distance_jump = .{ .rdi, entry(3 * 8) } }), false, false },
        // Nothing says where the first table ends.
        .{ "no jump through the second table", &both, code(edx, to_rcx, ecx, to_rcx), code(edx, to_rcx, ecx, to_rcx), true, true },
        .{ "a register for a table without a jump", &both, code(edx, to_rcx, ecx, to_rcx), code(.dead, to_rcx, ecx, to_rcx), false, false },
        // Nothing says which table it is.
        .{ "a jump into the middle of an entry", &both, code(edx, .{ .table_jump = entry(4) }, ecx, to_rdx), code(edx, .{ .table_jump = entry(4) }, .dead, to_rdx), true, true },
        .{ "a jump behind the tables", &both, code(edx, .{ .table_jump = entry(5 * 8) }, ecx, to_rdx), code(edx, .{ .table_jump = entry(5 * 8) }, .dead, to_rdx), true, true },
        .{ "a jump in front of the tables", &both, code(edx, .{ .table_jump = entry(-8) }, ecx, to_rdx), code(edx, .{ .table_jump = entry(-8) }, .dead, to_rdx), true, true },
        .{ "a register for an unknown table", &both, code(edx, .{ .table_jump = entry(4) }, ecx, to_rdx), code(.dead, .{ .table_jump = entry(4) }, .dead, to_rdx), false, false },
        // Line 3 or 0 is a target of the first table, so what it leads to counts too.
        .{ "a table that leads to the other jump", &([_]Index{ 9, 3 } ++ reads_rdx), code(edx, .{ .table_jump = entry(0) }, ecx, .{ .table_jump = entry(2 * 8) }), code(edx, .{ .table_jump = entry(0) }, .dead, .{ .table_jump = entry(2 * 8) }), true, true },
        .{ "a table that leads back", &([_]Index{ 9, 0 } ++ reads_rcx), code(ecx, .{ .table_jump = entry(0) }, edx, .{ .table_jump = entry(2 * 8) }), code(ecx, .{ .table_jump = entry(0) }, .dead, .{ .table_jump = entry(2 * 8) }), true, true },
    };
};

test "registers that only the targets of another jump table read" {
    for (&jump_tables.list) |*case| {
        const name, const table, const before, const after, const is_right, _ = case.*;
        errdefer std.debug.print("{s}\n", .{name});
        const result = Test.checkTables(table, &before, &after);
        if (is_right) try result else try std.testing.expectError(error.SlotCheckFailed, result);
    }
}

test "a register that only an unknown instruction could read" {
    const move: Test.Line = .{ .move = .{ .r12, .rcx } };
    // The caller needs this one.
    const back: Test.Line = .{ .move = .{ .r12, .rax } };
    for ([_]struct { []const u8, u16, []const Test.Line, bool }{
        .{ "an instruction that uses what it does not name", 1 << 12, &.{ move, .cpuid, back, .ret }, true },
        .{ "one that can read it", 0, &.{ move, .cpuid, back, .ret }, false },
    }) |case| {
        const name, const unnamed, const lines, const is_right = case;
        errdefer std.debug.print("{s}\n", .{name});
        var old: Test = try .init(lines);
        defer old.deinit();
        var new: Test = try .init(lines);
        defer new.deinit();
        try new.set(0, .dead);
        const result = run(Test.gpa, undefined, &encoder.test_target, .{ .calls = &.{}, .ret = DeadMoves.bitOf(.rax), .cc = .auto, .unnamed = unnamed }, old.mir(&.{}), new.mir(&.{}));
        if (is_right) try result else try std.testing.expectError(error.SlotCheckFailed, result);
    }
}

test "a jump through a table needs what the targets in it read" {
    for (&jump_tables.list) |*case| {
        const name, const table, const before, const after, _, const is_done = case.*;
        errdefer std.debug.print("{s}\n", .{name});
        if (is_done) try Test.expectAfterPass(table, &before, &after);
    }
}
