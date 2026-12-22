//! Promotion of locals to callee-saved registers.
//!
//! An `alloc` of a scalar whose pointer is only the operand of whole-value
//! loads and stores (its address never escapes) can live in a register for the
//! whole function: a load reads the register and a store writes it. The
//! register is reserved in the register manager, so the state at blocks, loops
//! and switches never includes it, calls of every calling convention preserve
//! it, and it is a valid location for the debugger everywhere.
//!
//! Only locals used in loops are promoted. Elsewhere, saving and restoring the
//! register costs as much as the accesses that it saves.

/// The register of each promoted local, by its `alloc` instruction.
registers: std.AutoHashMapUnmanaged(Air.Inst.Index, Register) = .empty,

/// Callee-saved in the zig, System V and Windows calling conventions.
const promotion_regs = [_]Register{ .r15, .r14, .r13, .r12 };

const Local = struct {
    /// Uses weighted by loop depth.
    weight: u32 = 0,
    in_loop: bool = false,
};
const Locals = std.array_hash_map.Auto(Air.Inst.Index, Local);

pub fn deinit(promotion: *Promotion, gpa: std.mem.Allocator) void {
    promotion.registers.deinit(gpa);
}

/// Chooses the locals of `air` to promote and their registers.
pub fn analyze(promotion: *Promotion, gpa: std.mem.Allocator, air: *const Air, zcu: *const Zcu) !void {
    const tags = air.instructions.items(.tag);
    // Without a loop there is nothing to promote. Inline assembly can name or
    // clobber any register.
    var has_loop = false;
    for (tags) |tag| switch (tag) {
        .loop, .loop_switch_br => has_loop = true,
        .assembly => return,
        else => {},
    };
    if (!has_loop) return;

    var locals: Locals = .empty;
    defer locals.deinit(gpa);
    // Rather than know the operands of every instruction, removing the locals whose pointer is used
    // by anything but a load, a store to it or its debug info looks for the reference in all of the
    // words that could hold one. A word that only looks like a reference does no harm.
    try analyzeBody(gpa, &locals, air, zcu, air.getMainBody(), 0);
    if (locals.count() == 0) return;
    for (air.extra.items) |word| removeRef(&locals, @fromBackingInt(word));

    for (promotion_regs) |reg| {
        var heaviest: ?usize = null;
        for (locals.values(), 0..) |local, index| {
            if (!local.in_loop) continue;
            if (heaviest) |other| if (locals.values()[other].weight >= local.weight) continue;
            heaviest = index;
        }
        const index = heaviest orelse break;
        try promotion.registers.putNoClobber(gpa, locals.keys()[index], reg);
        locals.swapRemoveAt(index);
    }
}

fn isPromotable(ptr_ty: Type, zcu: *const Zcu) bool {
    const ptr_info = ptr_ty.ptrInfo(zcu);
    if (ptr_info.flags.is_volatile or ptr_info.flags.vector_index != .none or
        ptr_info.packed_offset.host_size != 0) return false;
    const ty: Type = .fromInterned(ptr_info.child);
    if (!ty.hasRuntimeBits(zcu)) return false;
    switch (ty.abiSize(zcu)) {
        1, 2, 4, 8 => {},
        else => return false,
    }
    return switch (ty.zigTypeTag(zcu)) {
        .int, .bool, .@"enum", .error_set => true,
        .pointer => !ty.isSlice(zcu),
        .optional => ty.isPtrLikeOptional(zcu),
        else => false,
    };
}

/// Collects the promotable locals of `body`, which are declared before their uses, and counts the uses.
/// Instructions outside of all bodies are ignored since they can be undefined.
fn analyzeBody(
    gpa: std.mem.Allocator,
    locals: *Locals,
    air: *const Air,
    zcu: *const Zcu,
    body: []const Air.Inst.Index,
    loop_depth: u5,
) std.mem.Allocator.Error!void {
    for (body) |inst| {
        const data = air.instructions.items(.data)[@backingInt(inst)];
        const tag = air.instructions.items(.tag)[@backingInt(inst)];
        switch (tag) {
            .alloc => if (isPromotable(data.ty, zcu)) try locals.put(gpa, inst, .{}),
            .load => countUse(locals, data.ty_op.operand, loop_depth),
            .store, .store_safe => {
                countUse(locals, data.bin_op.lhs, loop_depth);
                removeRef(locals, data.bin_op.rhs);
            },
            .block => try analyzeBody(gpa, locals, air, zcu, air.unwrapBlock(inst).body, loop_depth),
            .loop => try analyzeBody(gpa, locals, air, zcu, air.unwrapBlock(inst).body, loop_depth +| 1),
            .dbg_inline_block => try analyzeBody(gpa, locals, air, zcu, air.unwrapDbgBlock(inst).body, loop_depth),
            .@"try", .try_cold => {
                removeRef(locals, data.pl_op.operand);
                try analyzeBody(gpa, locals, air, zcu, air.unwrapTry(inst).else_body, loop_depth);
            },
            .try_ptr, .try_ptr_cold => try analyzeBody(gpa, locals, air, zcu, air.unwrapTryPtr(inst).else_body, loop_depth),
            .cond_br => {
                const cond_br = air.unwrapCondBr(inst);
                removeRef(locals, cond_br.condition);
                try analyzeBody(gpa, locals, air, zcu, cond_br.then_body, loop_depth);
                try analyzeBody(gpa, locals, air, zcu, cond_br.else_body, loop_depth);
            },
            .switch_br, .loop_switch_br => {
                const switch_br = air.unwrapSwitch(inst);
                removeRef(locals, switch_br.operand);
                const case_depth = if (tag == .loop_switch_br) loop_depth +| 1 else loop_depth;
                var it = switch_br.iterateCases();
                while (it.next()) |case| try analyzeBody(gpa, locals, air, zcu, case.body, case_depth);
                try analyzeBody(gpa, locals, air, zcu, it.elseBody(), case_depth);
            },
            // The words that these leave unused are undefined, and debug info can use a register.
            .ret_ptr,
            .breakpoint,
            .dbg_empty_stmt,
            .ret_addr,
            .frame_addr,
            .err_return_trace,
            .c_va_start,
            .trap,
            .unreach,
            .repeat,
            .dbg_var_ptr,
            => {},
            .is_null,
            .is_non_null,
            .is_null_ptr,
            .is_non_null_ptr,
            .is_err,
            .is_non_err,
            .is_err_ptr,
            .is_non_err_ptr,
            .is_named_enum_value,
            .tag_name,
            .error_name,
            .sqrt,
            .sin,
            .cos,
            .tan,
            .exp,
            .exp2,
            .log,
            .log2,
            .log10,
            .floor,
            .ceil,
            .round,
            .trunc_float,
            .neg,
            .neg_optimized,
            .cmp_lte_errors_len,
            .set_err_return_trace,
            .c_va_end,
            .ret,
            .ret_safe,
            .ret_load,
            => removeRef(locals, data.un_op),
            .atomic_load => removeRef(locals, data.atomic_load.ptr),
            .prefetch => removeRef(locals, data.prefetch.ptr),
            .reduce, .reduce_optimized => removeRef(locals, data.reduce.operand),
            else => {
                const words: *const [2]u32 = @ptrCast(&data);
                for (words) |word| removeRef(locals, @fromBackingInt(word));
            },
        }
    }
}

fn removeRef(locals: *Locals, ref: Air.Inst.Ref) void {
    _ = locals.swapRemove(ref.toIndexAllowNone() orelse return);
}

fn countUse(locals: *Locals, ptr: Air.Inst.Ref, loop_depth: u5) void {
    const local = locals.getPtr(ptr.toIndex() orelse return) orelse return;
    // The same beyond 6 loops, where the sum would soon saturate.
    const shift: u5 = @min(loop_depth, 6);
    local.weight +|= @as(u32, 1) << (2 * shift);
    if (loop_depth > 0) local.in_loop = true;
}

const Air = @import("../../Air.zig");
const Promotion = @This();
const Register = @import("bits.zig").Register;
const std = @import("std");
const Type = @import("../../Type.zig");
const Zcu = @import("../../Zcu.zig");
