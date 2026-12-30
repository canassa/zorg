//! Makes the jumps of finished MIR fewer.

/// Sends every jump to where it ends up, and removes the jumps which this leaves without effect:
/// - `jcc a; ... a: jmp b` becomes `jcc b`
/// - `jcc a; jmp b; a:` becomes `jncc b`
/// - `jmp a; a:` goes away, and so does `jmp b` in `jmp a; jmp b`
/// A jump with a statement of its own stays, so that a debugger can stop at it.
pub fn simplify(insts: Slice, table: []Mir.Inst.Index) void {
    const tags = insts.items(.tag);
    const ops = insts.items(.ops);
    const datas = insts.items(.data);

    for (0..insts.len) |index| {
        if (!isJump(tags[index], ops[index])) continue;
        const target = &datas[index].inst.inst;
        // Give up on `while (true) {}`, whose jump would otherwise count as skippable.
        target.* = destination(insts, target.*) orelse return;
    }
    for (table) |*entry| entry.* = destination(insts, entry.*) orelse return;

    // No label is in front of a `jmp` anymore, it is only reached from the instruction before.
    var index: Mir.Inst.Index = 0;
    while (index < insts.len) : (index += 1) {
        if (!isJump(tags[index], ops[index])) continue;
        var next = skipEmpty(insts, index + 1);
        const data = &datas[index].inst;
        if (isUnconditional(insts, index)) {
            while (next < insts.len and isUnconditional(insts, next)) : (next = skipEmpty(insts, next)) kill(insts, next);
            if (data.inst == next and !startsStatement(insts, index)) kill(insts, index);
            continue;
        }
        if (next == insts.len or !isUnconditional(insts, next)) continue;
        if (data.inst != skipEmpty(insts, next + 1)) continue;
        negate(insts, index);
        data.inst = datas[next].inst.inst;
        kill(insts, next);
    }
}

/// A jump and its target.
pub const Jump = struct { from: Mir.Inst.Index, to: Mir.Inst.Index };

/// Adds all jumps between instructions, in order.
pub fn list(gpa: Allocator, insts: Slice, jumps: *std.ArrayList(Jump)) Allocator.Error!void {
    const ops = insts.items(.ops);
    for (insts.items(.tag), 0..) |tag, index| switch (tag) {
        .j, .pseudo => if (isJump(tag, ops[index])) try jumps.append(gpa, .{
            .from = @intCast(index),
            .to = insts.items(.data)[index].inst.inst,
        }),
        else => {},
    };
}

pub fn isJump(tag: Mir.Inst.Tag, op: Mir.Inst.Ops) bool {
    return switch (tag) {
        .j => op == .inst,
        .pseudo => op == .pseudo_j_z_and_np_inst or op == .pseudo_j_nz_or_p_inst,
        else => false,
    };
}

pub fn isUnconditional(insts: Slice, index: Mir.Inst.Index) bool {
    return insts.items(.tag)[index] == .j and insts.items(.ops)[index] == .inst and
        insts.items(.data)[index].inst.fixes == ._mp;
}

/// The first instruction from `start` on which emits code or belongs to a statement.
fn skipEmpty(insts: Slice, start: Mir.Inst.Index) Mir.Inst.Index {
    const ops = insts.items(.ops);
    var index = start;
    while (index < insts.len) : (index += 1) switch (ops[index]) {
        .pseudo_dbg_enter_block_none, .pseudo_dbg_leave_block_none, .pseudo_dbg_moved_from_i, .pseudo_dead_none => {},
        else => break,
    };
    return index;
}

/// Where a jump to `start` ends up, or null if that takes too long to find out.
fn destination(insts: Slice, start: Mir.Inst.Index) ?Mir.Inst.Index {
    var target = skipEmpty(insts, start);
    for (0..100) |_| {
        if (target == insts.len or !isUnconditional(insts, target)) return target;
        target = skipEmpty(insts, insts.items(.data)[target].inst.inst);
    }
    return null;
}

/// Whether the instruction is the only place for a debugger to stop at a statement.
fn startsStatement(insts: Slice, index: Mir.Inst.Index) bool {
    var prev = index;
    while (prev > 0) {
        prev -= 1;
        if (insts.items(.tag)[prev] != .pseudo) return false;
        switch (insts.items(.ops)[prev]) {
            .pseudo_dbg_enter_block_none, .pseudo_dbg_leave_block_none, .pseudo_dbg_moved_from_i, .pseudo_dead_none => {},
            else => return true,
        }
    }
    return true;
}

fn kill(insts: Slice, index: Mir.Inst.Index) void {
    insts.items(.tag)[index] = .pseudo;
    insts.items(.ops)[index] = .pseudo_dead_none;
    insts.items(.data)[index] = .{ .none = .{} };
}

/// Whether there is a jump for the opposite condition. There is none for `jrcxz`.
pub fn canNegate(insts: Slice, index: Mir.Inst.Index) bool {
    if (insts.items(.ops)[index] != .inst) return true;
    return switch (insts.items(.data)[index].inst.fixes) {
        ._cxz, ._ecxz, ._rcxz => false,
        else => true,
    };
}

/// Makes a conditional jump jump when it did not before. See `canNegate`.
pub fn negate(insts: Slice, index: Mir.Inst.Index) void {
    const op = &insts.items(.ops)[index];
    switch (op.*) {
        .inst => {
            const fixes = &insts.items(.data)[index].inst.fixes;
            fixes.* = negateFixes(fixes.*);
        },
        .pseudo_j_z_and_np_inst => op.* = .pseudo_j_nz_or_p_inst,
        .pseudo_j_nz_or_p_inst => op.* = .pseudo_j_z_and_np_inst,
        else => unreachable,
    }
}

fn negateFixes(fixes: Mir.Inst.Fixes) Mir.Inst.Fixes {
    return switch (fixes) {
        inline else => |tag| if (@hasField(bits.Condition, @tagName(tag)["_".len..]))
            .fromCond(@field(bits.Condition, @tagName(tag)["_".len..]).negate())
        else
            unreachable,
    };
}

const Slice = std.MultiArrayList(Mir.Inst).Slice;

const Allocator = std.mem.Allocator;
const bits = @import("bits.zig");
const Mir = @import("Mir.zig");
const std = @import("std");
