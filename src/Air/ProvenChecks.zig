//! The conditions of the safety checks that ran before the current instruction on every path to it.
//! Only remembers the latest ones, which bounds the time to look one up.

conditions: [capacity]Air.Inst.Index = undefined,
/// How many conditions hold here. Those that no longer fit in `conditions` are forgotten.
len: u32 = 0,
/// No condition below this is in `conditions` anymore.
first: u32 = 0,

const capacity = 8;
/// How far to compare the instructions that compute two operands.
const max_depth = 3;

pub const Check = struct {
    /// The instruction that computes whether the check succeeds.
    condition: Air.Inst.Index,
    /// The `br` that leaves the block if it does.
    leave: Air.Inst.Index,
};

/// Recognizes what `Sema.addSafetyCheckExtra` makes: a block that holds only a `cond_br`, which
/// leaves the block or panics.
pub fn unwrap(air: *const Air, block_inst: Air.Inst.Index) ?Check {
    const tags = air.instructions.items(.tag);
    const datas = air.instructions.items(.data);
    const body = air.unwrapBlock(block_inst).body;
    if (body.len != 1 or tags[@backingInt(body[0])] != .cond_br) return null;
    const cond_br = air.unwrapCondBr(body[0]);
    if (cond_br.branch_hints.false != .cold or cond_br.then_body.len != 1) return null;
    const leave = cond_br.then_body[0];
    if (tags[@backingInt(leave)] != .br) return null;
    const br = datas[@backingInt(leave)].br;
    if (br.block_inst != block_inst or br.operand != .void_value) return null;
    if (cond_br.else_body.len == 0) return null;
    switch (tags[@backingInt(cond_br.else_body[cond_br.else_body.len - 1])]) {
        .unreach, .trap => {},
        else => return null,
    }
    return .{ .condition = cond_br.condition.toIndex() orelse return null, .leave = leave };
}

pub fn add(proven: *ProvenChecks, condition: Air.Inst.Index) void {
    // Leaving a scope can leave none of the conditions before it.
    proven.first = @min(proven.first, proven.len);
    proven.conditions[proven.len % capacity] = condition;
    proven.len += 1;
    proven.first = @max(proven.first, proven.len -| capacity);
}

pub fn contains(proven: *const ProvenChecks, air: *const Air, condition: Air.Inst.Index) bool {
    var index = proven.len;
    while (index > proven.first) {
        index -= 1;
        if (sameInst(air, proven.conditions[index % capacity], condition, max_depth)) return true;
    }
    return false;
}

fn sameRef(air: *const Air, a: Air.Inst.Ref, b: Air.Inst.Ref, depth: u32) bool {
    if (a == b) return true;
    return sameInst(air, a.toIndex() orelse return false, b.toIndex() orelse return false, depth);
}

/// Whether two instructions compute the same value because they do the same with the same operands.
fn sameInst(air: *const Air, a: Air.Inst.Index, b: Air.Inst.Index, depth: u32) bool {
    if (a == b) return true;
    if (depth == 0) return false;
    const tag = air.instructions.items(.tag)[@backingInt(a)];
    if (tag != air.instructions.items(.tag)[@backingInt(b)]) return false;
    const a_data = air.instructions.items(.data)[@backingInt(a)];
    const b_data = air.instructions.items(.data)[@backingInt(b)];
    return switch (tag) {
        // Nothing with an effect or a dependency on memory belongs here.
        .cmp_lt,
        .cmp_lte,
        .cmp_eq,
        .cmp_gte,
        .cmp_gt,
        .cmp_neq,
        .add,
        .add_safe,
        .add_wrap,
        .sub,
        .sub_safe,
        .sub_wrap,
        .mul,
        .mul_safe,
        .mul_wrap,
        .bit_and,
        .shr,
        => sameRef(air, a_data.bin_op.lhs, b_data.bin_op.lhs, depth - 1) and
            sameRef(air, a_data.bin_op.rhs, b_data.bin_op.rhs, depth - 1),
        .is_null,
        .is_non_null,
        => sameRef(air, a_data.un_op, b_data.un_op, depth - 1),
        .slice_len,
        .slice_ptr,
        .int_cast,
        .bit_cast,
        .trunc,
        => a_data.ty_op.ty.toIntern() == b_data.ty_op.ty.toIntern() and
            sameRef(air, a_data.ty_op.operand, b_data.ty_op.operand, depth - 1),
        else => false,
    };
}

const Air = @import("../Air.zig");
const ProvenChecks = @This();
