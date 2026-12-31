//! Bounds the distance of forward jumps before the code in between is emitted.

/// An upper bound of the number of code bytes from the end of the jump `from` to `to`, which is
/// after it. Stops counting when it is clear that a one byte offset can not reach that far.
pub fn max(mir: *const Mir, from: Mir.Inst.Index, to: Mir.Inst.Index) u32 {
    // The conditions which take two jumps.
    var distance: u32 = if (mir.instructions.items(.tag)[from] == .pseudo) max_jump_len else 0;
    var index = from + 1;
    while (index < to and distance <= std.math.maxInt(i8)) : (index += 1)
        distance += maxLen(mir, index);
    return distance;
}

const max_jump_len = 6;
const max_inst_len = 15;
const unknown_len = 1 << 8;

/// Whether the instruction has no code.
pub fn isEmpty(op: Mir.Inst.Ops) bool {
    return switch (op) {
        .pseudo_dbg_line_stmt_line_column,
        .pseudo_dbg_line_line_column,
        .pseudo_dbg_enter_block_none,
        .pseudo_dbg_leave_block_none,
        .pseudo_dbg_enter_inline_func,
        .pseudo_dbg_leave_inline_func,
        .pseudo_dbg_moved_from_i,
        .pseudo_dbg_moved_start_i,
        .pseudo_dbg_moved_end_i,
        .pseudo_dbg_var_i_s,
        .pseudo_dbg_var_i_u,
        .pseudo_dbg_var_i_64,
        .pseudo_dbg_var_ro,
        .pseudo_dbg_var_fa,
        .pseudo_dbg_var_pfa,
        .pseudo_dbg_var_m,
        .pseudo_dbg_var_val,
        .pseudo_dbg_var_none,
        .pseudo_dbg_arg_none,
        .pseudo_dead_none,
        => true,
        else => false,
    };
}

/// An upper bound of the length of the code for a MIR instruction.
fn maxLen(mir: *const Mir, index: Mir.Inst.Index) u32 {
    const tag = mir.instructions.items(.tag)[index];
    const op = mir.instructions.items(.ops)[index];
    const data = mir.instructions.items(.data)[index];
    if (isEmpty(op)) return 0;
    return switch (op) {
        .pseudo_j_z_and_np_inst, .pseudo_j_nz_or_p_inst => 2 * max_jump_len,
        .none => if (tag == .nop) 1 else max_inst_len,
        .inst => if (tag == .j) max_jump_len else max_inst_len,
        // `call [rip + disp32]` at most.
        .nav, .uav, .lazy_sym, .extern_func => if (tag == .call) 6 else unknown_len,
        // Prefix, REX, three opcode bytes and ModRM, or an EVEX prefix, opcode and ModRM.
        .r, .rr => 6 + 1,
        .ri_s, .ri_u => 4 + 6,
        // `lea \\ add \\ jmp`, see `Lower.tableJump`.
        .rm => if (tag == .j) 7 + 8 + 3 else maxMemLen(mir, data.rx.payload),
        .mr => maxMemLen(mir, data.rx.payload),
        .m => maxMemLen(mir, data.x.payload),
        .mi_s, .mi_u => 4 + maxMemLen(mir, data.x.payload + 1),
        .rrr, .rri_s, .rri_u, .ri_64, .rrri, .rrrr, .i_s, .i_u => max_inst_len,
        .pseudo_push_reg_list, .pseudo_pop_reg_list => if (data.reg_list.count() == 0) 0 else unknown_len,
        else => unknown_len,
    };
}

fn maxMemLen(mir: *const Mir, payload: u32) u32 {
    const mem = mir.resolveMemoryExtra(payload);
    if (mem.info.mod != .rm) return max_inst_len;
    return switch (mem.info.base) {
        // One more for the SIB byte, and one for a segment prefix.
        .reg => 6 + 2 + @as(u32, if (std.math.cast(i8, @as(i32, @bitCast(mem.off))) != null) 1 else 4),
        .none, .frame, .table, .rip_inst => 6 + 2 + 4,
        // Can take several instructions.
        .nav, .uav, .lazy_sym, .extern_func => unknown_len,
    };
}

const Mir = @import("Mir.zig");
const std = @import("std");
