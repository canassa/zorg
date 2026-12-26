//! Promotion of locals to registers.
//!
//! An `alloc` of a scalar whose pointer is only the operand of whole-value
//! loads and stores (its address never escapes) can live in a register for the
//! whole function: a load reads the register and a store writes it. The
//! register is reserved in the register manager, so the state at blocks, loops
//! and switches never includes it.
//!
//! Integers get registers that calls of every calling convention preserve, which
//! are a valid location for the debugger everywhere. There are none for floats
//! and vectors: each call that can return saves and restores them, so they are
//! only promoted if there are few calls in loops. LLVM's allocator also splits
//! such a value around the call, `RAGreedy::tryRegionSplit`. For the debugger,
//! these also have a slot, which each store writes.
//!
//! Only locals used in loops are promoted. Elsewhere, saving and restoring the
//! register costs as much as the accesses that it saves. In a loop, it matters
//! most for a sum: through a slot, each round waits for the store of the last one.

/// The promoted locals, by their `alloc` instruction.
locals: std.array_hash_map.Auto(Air.Inst.Index, Local) = .empty,
/// How many of `locals`, at the end, are in vector registers.
vector_count: u32 = 0,

pub const Local = struct {
    reg: Register,
    ty: Type,
    /// Where calls save the register, if they do not preserve it.
    slot: ?FrameIndex = null,
    /// Every store also writes `slot`, because the debugger looks for the local there.
    is_stored: bool = false,
};

/// Callee-saved in the zig, System V and Windows calling conventions.
const int_regs = [_]Register{ .r15, .r14, .r13, .r12 };
/// Never used for parameters or results.
const vector_regs = [_]Register{ .ymm15, .ymm14, .ymm13, .ymm12 };

const Candidate = struct {
    /// Uses weighted by loop depth.
    weight: u32 = 0,
    in_loop: bool = false,
    /// The debugger looks for it. Only known for `vectors`, since calls preserve the registers of `ints`.
    has_name: bool = false,

    fn count(candidate: *Candidate, loop_depth: u5) void {
        candidate.weight +|= weightOf(loop_depth);
        if (loop_depth > 0) candidate.in_loop = true;
    }
};
const Candidates = std.array_hash_map.Auto(Air.Inst.Index, Candidate);
const Class = enum { int, vector };

const Analysis = struct {
    cg: *CodeGen,
    /// Apart, so that the choice between integers with the same weight does not depend on `vectors`.
    ints: Candidates = .empty,
    vectors: Candidates = .empty,
    /// The calls that can return, weighted by loop depth. A cold one counts as if it were in no loop.
    calls: u32 = 0,
};

const Depth = struct {
    /// How many loops the body is in.
    loops: u5 = 0,
    /// The same, without the loops around a body that returns. That runs once at most, so a call in it costs
    /// little. It only counts for what is compared with the calls.
    rounds: u5 = 0,

    fn next(depth: Depth) Depth {
        return .{ .loops = depth.loops +| 1, .rounds = depth.rounds +| 1 };
    }
};

pub fn deinit(promotion: *Promotion, gpa: std.mem.Allocator) void {
    promotion.locals.deinit(gpa);
}

/// Chooses the locals of the function to promote and their registers.
pub fn analyze(promotion: *Promotion, cg: *CodeGen) std.mem.Allocator.Error!void {
    const gpa = cg.gpa;
    const air = &cg.air;
    // Without a loop there is nothing to promote. Inline assembly can name or
    // clobber any register.
    var has_loop = false;
    for (air.instructions.items(.tag)) |tag| switch (tag) {
        .loop, .loop_switch_br => has_loop = true,
        .assembly => return,
        else => {},
    };
    if (!has_loop) return;

    var analysis: Analysis = .{ .cg = cg };
    defer analysis.ints.deinit(gpa);
    defer analysis.vectors.deinit(gpa);
    // Rather than know the operands of every instruction, removing the locals whose pointer is used
    // by anything but a load, a store to it or its debug info looks for the reference in all of the
    // words that could hold one. A word that only looks like a reference does no harm.
    try analyzeBody(&analysis, air.getMainBody(), .{}, false);
    if (analysis.ints.count() == 0 and analysis.vectors.count() == 0) return;
    for (air.extra.items) |word| removeRef(&analysis, @fromBackingInt(word));

    for (int_regs) |reg| if (!try promotion.promoteHeaviest(cg, &analysis.ints, 0, reg)) break;
    // A call costs a store and a load, as much as two uses.
    for (vector_regs) |reg| if (!try promotion.promoteHeaviest(cg, &analysis.vectors, analysis.calls *| 2, reg)) break else {
        promotion.vector_count += 1;
    };
}

/// Returns false if there is no candidate with more than `min_weight`.
fn promoteHeaviest(
    promotion: *Promotion,
    cg: *CodeGen,
    candidates: *Candidates,
    min_weight: u32,
    reg: Register,
) std.mem.Allocator.Error!bool {
    var heaviest: ?usize = null;
    var weight = min_weight;
    for (candidates.values(), 0..) |candidate, index| {
        if (!candidate.in_loop or candidate.weight <= weight) continue;
        // In Debug, the debugger must be able to write to it too.
        if (candidate.has_name and cg.mod.optimize_mode == .debug) continue;
        heaviest = index;
        weight = candidate.weight;
    }
    const index = heaviest orelse return false;
    const inst = candidates.keys()[index];
    try promotion.locals.putNoClobber(cg.gpa, inst, .{
        .reg = reg,
        .ty = cg.air.instructions.items(.data)[@backingInt(inst)].ty.childType(cg.pt.zcu),
        .is_stored = candidates.values()[index].has_name,
    });
    candidates.swapRemoveAt(index);
    return true;
}

fn classify(ptr_ty: Type, cg: *CodeGen) ?Class {
    const zcu = cg.pt.zcu;
    const ptr_info = ptr_ty.ptrInfo(zcu);
    if (ptr_info.flags.is_volatile or ptr_info.flags.vector_index != .none or
        ptr_info.packed_offset.host_size != 0) return null;
    const ty: Type = .fromInterned(ptr_info.child);
    if (!ty.hasRuntimeBits(zcu)) return null;
    const size = ty.abiSize(zcu);
    const is_int = switch (ty.zigTypeTag(zcu)) {
        .int, .bool, .@"enum", .error_set => true,
        .pointer => !ty.isSlice(zcu),
        .optional => ty.isPtrLikeOptional(zcu),
        // Without `f16c`, all operations of `f16` are calls.
        .float => return if (size <= 8 and cg.hasFeature(if (size == 2) .f16c else .sse2)) .vector else null,
        .vector => return switch (ty.childType(zcu).zigTypeTag(zcu)) {
            .int => if (ty.childType(zcu).intInfo(zcu).bits == 8 * ty.childType(zcu).abiSize(zcu) and
                size == 16 and cg.hasFeature(.sse2)) .vector else null,
            .float => switch (ty.childType(zcu).floatBits(cg.target)) {
                32, 64 => if (size == 16 and cg.hasFeature(.sse2) or size == 32 and cg.hasFeature(.avx)) .vector else null,
                else => null,
            },
            else => null,
        },
        else => false,
    };
    return if (is_int and size <= 8 and std.math.isPowerOfTwo(size)) .int else null;
}

/// Collects the promotable locals of `body`, which are declared before their uses, and counts the uses.
/// Instructions outside of all bodies are ignored since they can be undefined.
fn analyzeBody(
    analysis: *Analysis,
    body: []const Air.Inst.Index,
    outer_depth: Depth,
    is_cold: bool,
) std.mem.Allocator.Error!void {
    const cg = analysis.cg;
    const air = &cg.air;
    const depth: Depth = if (returns(air, body)) .{ .loops = outer_depth.loops, .rounds = 0 } else outer_depth;
    for (body) |inst| {
        const data = air.instructions.items(.data)[@backingInt(inst)];
        const tag = air.instructions.items(.tag)[@backingInt(inst)];
        switch (tag) {
            .alloc => if (classify(data.ty, cg)) |class| switch (class) {
                .int => try analysis.ints.put(cg.gpa, inst, .{}),
                .vector => try analysis.vectors.put(cg.gpa, inst, .{}),
            },
            .load => countUse(analysis, data.ty_op.operand, depth),
            .store, .store_safe => {
                countUse(analysis, data.bin_op.lhs, depth);
                removeRef(analysis, data.bin_op.rhs);
            },
            .block => try analyzeBody(analysis, air.unwrapBlock(inst).body, depth, is_cold),
            .loop => try analyzeBody(analysis, air.unwrapBlock(inst).body, depth.next(), is_cold),
            .dbg_inline_block => try analyzeBody(analysis, air.unwrapDbgBlock(inst).body, depth, is_cold),
            .@"try", .try_cold => {
                removeRef(analysis, data.pl_op.operand);
                try analyzeBody(analysis, air.unwrapTry(inst).else_body, depth, is_cold or tag == .try_cold);
            },
            .try_ptr, .try_ptr_cold => try analyzeBody(analysis, air.unwrapTryPtr(inst).else_body, depth, is_cold or tag == .try_ptr_cold),
            .cond_br => {
                const cond_br = air.unwrapCondBr(inst);
                removeRef(analysis, cond_br.condition);
                try analyzeBody(analysis, cond_br.then_body, depth, is_cold or isUnlikely(cond_br.branch_hints.true));
                try analyzeBody(analysis, cond_br.else_body, depth, is_cold or isUnlikely(cond_br.branch_hints.false));
            },
            .switch_br, .loop_switch_br => {
                const switch_br = air.unwrapSwitch(inst);
                removeRef(analysis, switch_br.operand);
                const case_depth = if (tag == .loop_switch_br) depth.next() else depth;
                var it = switch_br.iterateCases();
                while (it.next()) |case| try analyzeBody(analysis, case.body, case_depth, is_cold or isUnlikely(switch_br.getHint(case.idx)));
                try analyzeBody(analysis, it.elseBody(), case_depth, is_cold or isUnlikely(switch_br.getElseHint()));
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
            => {},
            .dbg_var_ptr => if (analysis.vectors.getPtr(data.pl_op.operand.toIndex() orelse continue)) |local| {
                local.has_name = !cg.mod.strip;
            },
            .call, .call_never_tail, .call_never_inline => {
                removeRef(analysis, data.pl_op.operand);
                if (canReturn(cg, data.pl_op.operand)) analysis.calls +|= if (is_cold) 1 else weightOf(depth.rounds);
            },
            .runtime_nav_ptr => if (cg.callsForAddress(data.ty_nav.nav)) {
                analysis.calls +|= if (is_cold) 1 else weightOf(depth.rounds);
            },
            .legalize_compiler_rt_call => analysis.calls +|= if (is_cold) 1 else weightOf(depth.rounds),
            .sin, .cos, .tan, .exp, .exp2, .log, .log2, .log10 => {
                removeRef(analysis, data.un_op);
                analysis.calls +|= if (is_cold) 1 else weightOf(depth.rounds);
            },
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
            => removeRef(analysis, data.un_op),
            .atomic_load => removeRef(analysis, data.atomic_load.ptr),
            .prefetch => removeRef(analysis, data.prefetch.ptr),
            .reduce, .reduce_optimized => removeRef(analysis, data.reduce.operand),
            else => {
                const words: *const [2]u32 = @ptrCast(&data);
                for (words) |word| removeRef(analysis, @fromBackingInt(word));
            },
        }
    }
}

fn returns(air: *const Air, body: []const Air.Inst.Index) bool {
    if (body.len == 0) return false;
    return switch (air.instructions.items(.tag)[@backingInt(body[body.len - 1])]) {
        .ret, .ret_safe, .ret_load => true,
        else => false,
    };
}

fn isUnlikely(hint: std.lang.BranchHint) bool {
    return hint == .cold or hint == .unlikely;
}

/// Safety checks call functions that do not.
fn canReturn(cg: *CodeGen, callee: Air.Inst.Ref) bool {
    const zcu = cg.pt.zcu;
    const ty = cg.air.typeOf(callee, &zcu.intern_pool);
    const fn_ty = if (ty.zigTypeTag(zcu) == .pointer) ty.childType(zcu) else ty;
    return fn_ty.fnReturnType(zcu).zigTypeTag(zcu) != .noreturn;
}

fn weightOf(depth: u5) u32 {
    // The same beyond 6 loops, where the sum would soon saturate.
    const shift: u5 = @min(depth, 6);
    return @as(u32, 1) << (2 * shift);
}

fn removeRef(analysis: *Analysis, ref: Air.Inst.Ref) void {
    const inst = ref.toIndexAllowNone() orelse return;
    if (!analysis.ints.swapRemove(inst)) _ = analysis.vectors.swapRemove(inst);
}

fn countUse(analysis: *Analysis, ptr: Air.Inst.Ref, depth: Depth) void {
    const inst = ptr.toIndex() orelse return;
    if (analysis.ints.getPtr(inst)) |local|
        local.count(depth.loops)
    else if (analysis.vectors.getPtr(inst)) |local|
        local.count(depth.rounds);
}

const Air = @import("../../Air.zig");
const CodeGen = @import("CodeGen.zig");
const FrameIndex = @import("bits.zig").FrameIndex;
const Promotion = @This();
const Register = @import("bits.zig").Register;
const std = @import("std");
const Type = @import("../../Type.zig");
