//! Debug info of calls that `Air.Inline` inlined, which should look to a debugger as close as possible
//! to calls: a breakpoint on the function shows its arguments, and code after the call belongs to
//! the caller's line again.
//!
//! Does nothing in modules that the pass does not run for, nor for calls of an `inline fn`.

/// Whether the module has debug info and the call may come from `Air.Inline`.
active: bool,
/// The line of the call.
line: ?Line,

const InlineDebug = @This();
const Line = @FieldType(Mir.Inst.Data, "line_column");

/// Call before the inlined body `body` of `func` starts. In Debug, stores the arguments where the
/// debugger finds them, as they would be when the prologue of a called function ends.
pub fn enter(cg: *CodeGen, func: InternPool.Index, body: []const Air.Inst.Index) !InlineDebug {
    if (cg.mod.strip or !Air.Inline.Mode.mayInline(cg.pt.zcu, cg.mod.optimize_mode, func))
        return .{ .active = false, .line = null };
    if (cg.mod.optimize_mode == .debug) for (body) |inst| switch (cg.air.instructions.items(.tag)[@backingInt(inst)]) {
        .alloc => {},
        .dbg_arg_inline => {
            const operand = cg.air.instructions.items(.data)[@backingInt(inst)].pl_op.operand;
            const mcv = try cg.resolveInst(operand);
            switch (mcv) {
                // Described without a stack slot.
                .none, .immediate, .lea_frame => continue,
                else => {},
            }
            const frame_addr = try cg.valueHome(cg.typeOf(operand), mcv, operand.toIndex());
            try cg.inlined_args.put(cg.gpa, inst, frame_addr);
        },
        else => break,
    };
    return .{ .active = true, .line = currentLine(cg) };
}

/// Generates the debug info of the argument `inst`, a `dbg_arg_inline`, if `enter` stored it.
pub fn genStoredArg(cg: *CodeGen, inst: Air.Inst.Index) !bool {
    const stored = cg.inlined_args.fetchSwapRemove(inst) orelse return false;
    _ = try cg.addInst(.{
        .tag = .pseudo,
        .ops = .pseudo_dbg_arg_m,
        .data = .{ .x = .{
            .payload = try cg.addExtra(Mir.Memory.encode(.{
                .base = .{ .frame = stored.value.index },
                .mod = .{ .rm = .{ .size = .qword, .disp = stored.value.off } },
            })),
        } },
    });
    return true;
}

/// Call at the end of the inlined body. Erases lines that no code follows, which would put a
/// breakpoint in the callee on the caller's next instruction.
pub fn removeTrailingLines(call: InlineDebug, cg: *CodeGen) void {
    if (!call.active) return;
    var index = cg.mir_instructions.len;
    while (index > 0) {
        index -= 1;
        if (cg.mir_instructions.items(.tag)[index] != .pseudo) return;
        switch (cg.mir_instructions.items(.ops)[index]) {
            .pseudo_dbg_line_stmt_line_column, .pseudo_dbg_line_line_column => cg.mir_instructions.set(index, .{
                .tag = .pseudo,
                .ops = .pseudo_dead_none,
                .data = undefined,
            }),
            .pseudo_dbg_leave_block_none, .pseudo_dbg_leave_inline_func, .pseudo_dead_none => {},
            else => return,
        }
    }
}

/// Call after the inlined body. The code that follows is in the caller's statement, which a panic
/// or a breakpoint there should name.
pub fn restoreLine(call: InlineDebug, cg: *CodeGen) !void {
    _ = try cg.addInst(.{
        .tag = .pseudo,
        .ops = .pseudo_dbg_line_line_column,
        .data = .{ .line_column = call.line orelse return },
    });
}

/// The line of the last generated instruction in the current function.
fn currentLine(cg: *const CodeGen) ?Line {
    const ops = cg.mir_instructions.items(.ops);
    // How many inlined calls that already ended the search is in.
    var depth: u32 = 0;
    var index = ops.len;
    while (index > 0) {
        index -= 1;
        switch (ops[index]) {
            .pseudo_dbg_leave_inline_func => depth += 1,
            .pseudo_dbg_enter_inline_func => {
                if (depth == 0) return null;
                depth -= 1;
            },
            .pseudo_dbg_line_stmt_line_column, .pseudo_dbg_line_line_column => if (depth == 0)
                return cg.mir_instructions.items(.data)[index].line_column,
            else => {},
        }
    }
    return null;
}

const Air = @import("../../Air.zig");
const CodeGen = @import("CodeGen.zig");
const InternPool = @import("../../InternPool.zig");
const Mir = @import("Mir.zig");
