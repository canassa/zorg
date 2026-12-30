//! What is known before the current instruction because of the conditions on every path to it: those of
//! safety checks, and those of branches and loops.
//!
//! An instruction keeps its value, so a condition stays true for the values that it compared. Two
//! loads give the same value only if they read the same local, nothing but loads and stores uses the
//! address of that local, and no store to it can run between them. Loads of any other memory never do.

conditions: [capacity]Condition = undefined,
/// Whether to use several conditions together. That takes too long for a debug build.
follow: bool = false,
/// How many conditions hold here. Those that no longer fit in `conditions` are forgotten.
len: u32 = 0,
/// `len` at the end of the body that was left last.
last_len: u32 = 0,
/// No condition below this is in `conditions` anymore.
first: u32 = 0,

/// For each instruction of the original AIR, depending on its tag:
/// - `alloc`: when it was stored to last, or 0 if its address is used for something else.
/// - `load` of such a local: when the value that it reads was stored.
/// - `block` that replaces an `int_cast_safe`: the operand, a `Ref`.
/// Otherwise 0. Empty if there are no locals.
notes: []u32 = &.{},
/// Goes up with every store to a local and every start of a loop.
clock: u32 = 1,
/// When the last loop started. A store further down in it can run before what comes next, so
/// every local counts as stored to then.
loop_start: u32 = 0,

/// `--debug-proven-checks`
pub const Mode = enum {
    on,
    off,
    /// Keep every check that is proven, but as an illegal instruction instead of a panic if it fails.
    verify,
    /// Print how many checks of each function are gone.
    count,
};

/// A check that was removed.
pub const Removed = union(enum) {
    /// The `cond_br` that was the body of a block, and where the `br` that replaces it is in `extra`.
    check: struct { cond_br: Air.Inst.Index, extra_index: u32 },
    /// One or both limits of an `int_cast_safe`, which had this data.
    cast: struct { inst: Air.Inst.Index, ty_op: @FieldType(Air.Inst.Data, "ty_op"), min: bool, max: bool },
    /// The overflow of what is an `add` or `sub` now.
    overflow: Air.Inst.Index,
};

const capacity = 16;
/// How far to compare the instructions that compute two operands.
const max_depth = 3;
/// The longest body to look for a way out in.
const max_body_len = 32;

const Condition = struct {
    inst: Air.Inst.Index,
    /// Whether it is true or false.
    holds: bool,
    less: ?Less,
};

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

pub fn init(gpa: Allocator, air: *const Air, follow: bool) Allocator.Error!ProvenChecks {
    const tags = air.instructions.items(.tag);
    if (std.mem.findScalar(Air.Inst.Tag, tags, .alloc) == null) return .{ .follow = follow };
    var proven: ProvenChecks = .{ .follow = follow, .notes = try gpa.alloc(u32, tags.len) };
    for (proven.notes, tags) |*note, tag| note.* = @intFromBool(tag == .alloc);
    if (!proven.findEscapes(air)) @memset(proven.notes, 0);
    return proven;
}

pub fn deinit(proven: *ProvenChecks, gpa: Allocator) void {
    gpa.free(proven.notes);
}

/// Forgets the locals whose address is used by anything but loads and stores. Returns false if that
/// is not possible to tell.
fn findEscapes(proven: *ProvenChecks, air: *const Air) bool {
    for (air.instructions.items(.tag), air.instructions.items(.data)) |tag, data| switch (tag) {
        .alloc, .load, .dbg_var_ptr => {},
        .store, .store_safe => proven.escape(data.bin_op.rhs),
        else => switch (Inline.shape(tag) orelse Forward.ownShape(tag) orelse return false) {
            .un_op => proven.escape(data.un_op),
            .bin_op => {
                proven.escape(data.bin_op.lhs);
                proven.escape(data.bin_op.rhs);
            },
            .ty_op => proven.escape(data.ty_op.operand),
            .atomic_load => proven.escape(data.atomic_load.ptr),
            .prefetch => proven.escape(data.prefetch.ptr),
            .reduce => proven.escape(data.reduce.operand),
            .br => proven.escape(data.br.operand),
            .pl_op_bin,
            .pl_op_call,
            .pl_op_atomic_rmw,
            .pl_op_cond_br,
            .pl_op_switch_br,
            .pl_op_try,
            .pl_op_name,
            .pl_op_immediate,
            => proven.escape(data.pl_op.operand),
            .none, .ty, .arg, .ty_nav, .dbg_stmt, .repeat => {},
            // The operands are all in `extra`.
            .ty_pl_bin,
            .ty_pl_struct_field,
            .ty_pl_field_parent_ptr,
            .ty_pl_vector_cmp,
            .ty_pl_cmpxchg,
            .ty_pl_union_init,
            .ty_pl_aggregate_init,
            .ty_pl_shuffle_one,
            .ty_pl_shuffle_two,
            .ty_pl_asm,
            .ty_pl_try_ptr,
            .ty_pl_block,
            .ty_pl_dbg_inline_block,
            => {},
        },
    };
    // Something else in `extra` that looks like an operand only makes this know less.
    for (air.extra.items) |word| proven.escape(@fromBackingInt(word));
    return true;
}

fn escape(proven: *ProvenChecks, ref: Air.Inst.Ref) void {
    const index = @backingInt(ref.toIndexAllowNone() orelse return);
    if (index < proven.notes.len) proven.notes[index] = 0;
}

fn noteOf(proven: *const ProvenChecks, inst: Air.Inst.Index) u32 {
    const index = @backingInt(inst);
    return if (index < proven.notes.len) proven.notes[index] else 0;
}

/// Every store has to be reported in the order of the AIR, as do loads and loops.
pub fn store(proven: *ProvenChecks, ptr: Air.Inst.Ref) void {
    const inst = ptr.toIndex() orelse return;
    if (proven.noteOf(inst) == 0) return;
    proven.clock += 1;
    proven.notes[@backingInt(inst)] = proven.clock;
}

pub fn load(proven: *ProvenChecks, inst: Air.Inst.Index, ptr: Air.Inst.Ref) void {
    const stored = proven.noteOf(ptr.toIndex() orelse return);
    if (stored == 0 or @backingInt(inst) >= proven.notes.len) return;
    proven.notes[@backingInt(inst)] = @max(stored, proven.loop_start);
}

pub fn startLoop(proven: *ProvenChecks) void {
    proven.clock += 1;
    proven.loop_start = proven.clock;
}

/// `inst` is about to become a block that checks `operand` and casts it to another integer type.
pub fn cast(proven: *ProvenChecks, inst: Air.Inst.Index, operand: Air.Inst.Ref) void {
    if (@backingInt(inst) < proven.notes.len) proven.notes[@backingInt(inst)] = @backingInt(operand);
}

/// From here on, `condition` is true or false, as `holds` says.
pub fn add(proven: *ProvenChecks, air: *const Air, zcu: *const Zcu, condition: Air.Inst.Ref, holds: bool) void {
    proven.addInner(air, zcu, condition.toIndex() orelse return, holds, max_depth);
}

fn addInner(proven: *ProvenChecks, air: *const Air, zcu: *const Zcu, inst: Air.Inst.Index, holds: bool, depth: u32) void {
    if (depth > 0) switch (air.instructions.items(.tag)[@backingInt(inst)]) {
        .bit_and, .bit_or => |tag| if (holds == (tag == .bit_and)) {
            const bin_op = air.instructions.items(.data)[@backingInt(inst)].bin_op;
            if (bin_op.lhs.toIndex()) |lhs| proven.addInner(air, zcu, lhs, holds, depth - 1);
            if (bin_op.rhs.toIndex()) |rhs| proven.addInner(air, zcu, rhs, holds, depth - 1);
            return;
        },
        .block => return proven.addBlock(air, zcu, inst, holds, depth - 1),
        .not => {
            const operand = air.instructions.items(.data)[@backingInt(inst)].ty_op.operand;
            return if (operand.toIndex()) |source| proven.addInner(air, zcu, source, !holds, depth - 1);
        },
        else => {},
    };
    const less: ?Less = .init(proven, air, zcu, inst, holds);
    if (less == null) {
        if (holds and proven.follow and air.instructions.items(.tag)[@backingInt(inst)] == .cmp_eq) {
            // Neither side is greater. The first of these also is the condition itself.
            const both = Less.initEqual(proven, air, zcu, inst);
            proven.push(.{ .inst = inst, .holds = true, .less = if (both) |less_both| less_both[0] else null });
            if (both) |less_both| proven.push(.{ .inst = inst, .holds = true, .less = less_both[1] });
            return;
        }
        // Everything else can only be compared to the condition of a check, which is always true.
        if (!holds) return;
        switch (air.instructions.items(.tag)[@backingInt(inst)]) {
            .cmp_lt, .cmp_lte, .cmp_eq, .cmp_gte, .cmp_gt, .cmp_neq, .is_null, .is_non_null => {},
            else => return,
        }
    }
    proven.push(.{ .inst = inst, .holds = holds, .less = less });
}

/// The first condition to look at.
fn oldest(proven: *const ProvenChecks) u32 {
    return @min(@max(proven.first, proven.len -| @as(u32, if (proven.follow) capacity else capacity / 2)), proven.len);
}

fn push(proven: *ProvenChecks, condition: Condition) void {
    // Leaving a scope can leave none of the conditions before it.
    proven.first = @min(proven.first, proven.len);
    proven.conditions[proven.len % capacity] = condition;
    proven.len += 1;
    proven.first = @max(proven.first, proven.len -| capacity);
}

/// The conditions of `a and b`, if that is true, and those of `a or b`, if that is false. Both are a
/// block that `a` leaves with the other result, or else `b` with its own.
fn addBlock(proven: *ProvenChecks, air: *const Air, zcu: *const Zcu, block: Air.Inst.Index, holds: bool, depth: u32) void {
    const body = air.unwrapBlock(block).body;
    if (body.len == 0 or !isSimple(air, body[0 .. body.len - 1], max_depth)) return;
    const last = body[body.len - 1];
    if (air.instructions.items(.tag)[@backingInt(last)] != .cond_br) return;
    const cond_br = air.unwrapCondBr(last);
    const other: Air.Inst.Ref = if (holds) .bool_false else .bool_true;
    const then_result = resultOf(air, cond_br.then_body, block) orelse return;
    const else_result = resultOf(air, cond_br.else_body, block) orelse return;
    const first_holds, const second = if (else_result == other)
        .{ true, then_result }
    else if (then_result == other)
        .{ false, else_result }
    else
        return;
    if (second == other) return;
    if (cond_br.condition.toIndex()) |inst| proven.addInner(air, zcu, inst, first_holds, depth);
    if (second.toIndex()) |inst| proven.addInner(air, zcu, inst, holds, depth);
}

/// The operand of the `br` to `block` that ends `body`, if there is no other one.
fn resultOf(air: *const Air, body: []const Air.Inst.Index, block: Air.Inst.Index) ?Air.Inst.Ref {
    if (body.len == 0 or !isSimple(air, body[0 .. body.len - 1], max_depth)) return null;
    const last = @backingInt(body[body.len - 1]);
    if (air.instructions.items(.tag)[last] != .br) return null;
    const br = air.instructions.items(.data)[last].br;
    return if (br.block_inst == block) br.operand else null;
}

/// After `block`: adds the condition of the branch at its end, if only one side of it gets there.
pub fn addAfter(proven: *ProvenChecks, air: *const Air, zcu: *const Zcu, block: Air.Inst.Index) void {
    const body = air.unwrapBlock(block).body;
    if (body.len == 0) return;
    const last = body[body.len - 1];
    if (air.instructions.items(.tag)[@backingInt(last)] != .cond_br) return;
    if (!isSimple(air, body[0 .. body.len - 1], max_depth)) return;
    const cond_br = air.unwrapCondBr(last);
    const then_leaves = neverReaches(air, cond_br.then_body, block);
    const else_leaves = neverReaches(air, cond_br.else_body, block);
    if (then_leaves != else_leaves) proven.add(air, zcu, cond_br.condition, else_leaves);
}

/// Whether all of `block` runs before what comes after it, so that its conditions hold there too. The body of
/// a function that was inlined often is like that.
pub fn runsToEnd(air: *const Air, block: Air.Inst.Index) bool {
    const body = air.unwrapBlock(block).body;
    return body.len > 1 and resultOf(air, body, block) != null;
}

/// Whether it is certain that no path through `body` gets to the end of `block`.
fn neverReaches(air: *const Air, body: []const Air.Inst.Index, block: Air.Inst.Index) bool {
    if (body.len == 0 or !isSimple(air, body[0 .. body.len - 1], max_depth)) return false;
    const last = @backingInt(body[body.len - 1]);
    return switch (air.instructions.items(.tag)[last]) {
        .br => air.instructions.items(.data)[last].br.block_inst != block,
        .ret, .ret_safe, .ret_load, .repeat, .unreach, .trap => true,
        else => false,
    };
}

/// Whether `insts` always run one after the other, except that a safety check can panic. This looks
/// into blocks up to `depth` deep.
fn isSimple(air: *const Air, insts: []const Air.Inst.Index, depth: u32) bool {
    if (insts.len > max_body_len) return false;
    for (insts) |inst| switch (air.instructions.items(.tag)[@backingInt(inst)]) {
        .block => if (depth == 0 or !isClosed(air, inst, depth - 1)) return false,
        .loop,
        .cond_br,
        .switch_br,
        .loop_switch_br,
        .@"try",
        .try_cold,
        .try_ptr,
        .try_ptr_cold,
        .dbg_inline_block,
        => return false,
        else => {},
    };
    return true;
}

/// Whether every path into `block` gets to its end or panics. That is so for a check, a cast with a
/// check, `a and b` and `a or b`.
fn isClosed(air: *const Air, block: Air.Inst.Index, depth: u32) bool {
    const body = air.unwrapBlock(block).body;
    if (body.len == 0 or !isSimple(air, body[0 .. body.len - 1], depth)) return false;
    const last = body[body.len - 1];
    switch (air.instructions.items(.tag)[@backingInt(last)]) {
        .br => return air.instructions.items(.data)[@backingInt(last)].br.block_inst == block,
        .cond_br => {
            const cond_br = air.unwrapCondBr(last);
            for ([2][]const Air.Inst.Index{ cond_br.then_body, cond_br.else_body }) |side| {
                if (side.len == 0 or !isSimple(air, side[0 .. side.len - 1], depth)) return false;
                const end = @backingInt(side[side.len - 1]);
                switch (air.instructions.items(.tag)[end]) {
                    .br => if (air.instructions.items(.data)[end].br.block_inst != block) return false,
                    .unreach, .trap => {},
                    else => return false,
                }
            }
            return true;
        },
        else => return false,
    }
}

/// Whether the condition of a check is true.
pub fn contains(proven: *const ProvenChecks, air: *const Air, zcu: *const Zcu, condition: Air.Inst.Index) bool {
    if (Less.init(proven, air, zcu, condition, true)) |goal| if (proven.implied(air, zcu, goal)) return true;
    const oldest_index = proven.oldest();
    var index = proven.len;
    while (index > oldest_index) {
        index -= 1;
        const known = &proven.conditions[index % capacity];
        if (known.holds and proven.sameInst(air, known.inst, condition, max_depth)) return true;
    }
    return false;
}

/// Whether the integer `operand` is at least or at most `limit`.
pub fn isInRange(proven: *const ProvenChecks, air: *const Air, zcu: *const Zcu, operand: Air.Inst.Ref, side: enum { min, max }, limit: Air.Inst.Ref) bool {
    const value: Less.Side = .init(proven, air, zcu, operand);
    const bound: Less.Side = .init(proven, air, zcu, limit);
    return proven.implied(air, zcu, switch (side) {
        .min => .{ .lhs = bound, .rhs = value, .strict = false },
        .max => .{ .lhs = value, .rhs = bound, .strict = false },
    });
}

pub const Operation = enum { add, sub, mul };

/// Whether `lhs + rhs`, `lhs - rhs` or `lhs * rhs` of integers fits in their type. LLVM finds that out in
/// `CorrelatedValuePropagation` and `ConstraintElimination`, for sums and ranges of any form.
pub fn fits(proven: *const ProvenChecks, air: *const Air, zcu: *const Zcu, op: Operation, lhs: Air.Inst.Ref, rhs: Air.Inst.Ref) bool {
    if (proven.alwaysFits(air, zcu, op, lhs, rhs)) return true;
    const range = Less.Range.ofType(air, zcu, lhs) orelse return false;
    const a: Less.Side = .init(proven, air, zcu, lhs);
    const b: Less.Side = .init(proven, air, zcu, rhs);
    const value, const change = switch (op) {
        .add => if (b == .number) .{ a, b.number } else if (a == .number) .{ b, a.number } else return false,
        .sub => if (b == .number)
            .{ a, -b.number }
        else
            // `rhs <= lhs` is all it takes if neither is negative.
            return range.min == 0 and proven.implied(air, zcu, .{ .lhs = b, .rhs = a, .strict = false }),
        .mul => return false,
    };
    return proven.implied(air, zcu, if (change >= 0)
        .{ .lhs = value, .rhs = .{ .number = range.max - change }, .strict = false }
    else
        .{ .lhs = .{ .number = range.min - change }, .rhs = value, .strict = false });
}

/// The same without any condition: the types that the operands were cast from are small enough.
fn alwaysFits(proven: *const ProvenChecks, air: *const Air, zcu: *const Zcu, op: Operation, lhs: Air.Inst.Ref, rhs: Air.Inst.Ref) bool {
    const ty = air.typeOf(lhs, &zcu.intern_pool);
    if (ty.zigTypeTag(zcu) != .int) return false;
    const info = ty.intInfo(zcu);
    if (info.bits == 0 or info.bits > 128) return false;
    const a = proven.rangeOf(air, zcu, lhs) orelse return false;
    const b = proven.rangeOf(air, zcu, rhs) orelse return false;
    const min: i256, const max: i256 = switch (op) {
        .add => .{ a.min + b.min, a.max + b.max },
        .sub => .{ a.min - b.max, a.max - b.min },
        .mul => products: {
            const products: [4]i256 = .{ @as(i256, a.min) * b.min, @as(i256, a.min) * b.max, @as(i256, a.max) * b.min, @as(i256, a.max) * b.max };
            break :products .{ std.mem.min(i256, &products), std.mem.max(i256, &products) };
        },
    };
    const one: i256 = 1;
    return switch (info.signedness) {
        .unsigned => min >= 0 and max < one << @intCast(info.bits),
        .signed => min >= -(one << @intCast(info.bits - 1)) and max < one << @intCast(info.bits - 1),
    };
}

/// The values that `operand` can have, from its type and those that it was cast from.
fn rangeOf(proven: *const ProvenChecks, air: *const Air, zcu: *const Zcu, operand: Air.Inst.Ref) ?Less.Range {
    var ref = operand;
    var range: ?Less.Range = null;
    while (true) {
        if (Less.Side.numberOf(zcu, ref)) |number| return .{ .min = number, .max = number };
        if (Less.Range.ofType(air, zcu, ref)) |here| range = if (range) |outer|
            .{ .min = @max(outer.min, here.min), .max = @min(outer.max, here.max) }
        else
            here;
        ref = proven.castSource(air, zcu, ref) orelse return range;
    }
}

/// The integer that `ref` is the cast of, with the same value.
fn castSource(proven: *const ProvenChecks, air: *const Air, zcu: *const Zcu, ref: Air.Inst.Ref) ?Air.Inst.Ref {
    const inst = ref.toIndex() orelse return null;
    switch (air.instructions.items(.tag)[@backingInt(inst)]) {
        // The cast of a number that does not fit is illegal, so if this runs, it did.
        .int_cast => {
            const source = air.instructions.items(.data)[@backingInt(inst)].ty_op.operand;
            return if (air.typeOf(source, &zcu.intern_pool).zigTypeTag(zcu) == .int) source else null;
        },
        // Comparisons have these between `usize` and `u64`.
        .bit_cast => {
            const ty_op = air.instructions.items(.data)[@backingInt(inst)].ty_op;
            const source_ty = air.typeOf(ty_op.operand, &zcu.intern_pool);
            if (source_ty.zigTypeTag(zcu) != .int or ty_op.ty.zigTypeTag(zcu) != .int) return null;
            return if (std.meta.eql(source_ty.intInfo(zcu), ty_op.ty.intInfo(zcu))) ty_op.operand else null;
        },
        .block => return switch (proven.noteOf(inst)) {
            0 => null,
            else => |source| @fromBackingInt(source),
        },
        else => return null,
    }
}

/// Goes from the left side of `goal` to the right one, over any of the conditions that hold: from `a < b` and `b <= c`
/// follows `a < c`. Every condition is used once at most, by the first way that gets to it, so this can miss something
/// but takes at most `capacity * capacity` comparisons. LLVM solves the same as a system of inequalities, in
/// `ConstraintElimination`.
fn implied(proven: *const ProvenChecks, air: *const Air, zcu: *const Zcu, goal: Less) bool {
    const wanted: i128 = @intFromBool(goal.strict);
    if (Less.distance(goal.lhs, goal.rhs, proven, air, zcu)) |distance| if (distance >= wanted) return true;
    const count = proven.len - proven.oldest();
    if (count == 0) return false;

    // `goal.lhs + distance <= side`
    var reached: [capacity]struct { side: Less.Side, distance: i128 } = undefined;
    var reached_len: usize = 0;
    var used: std.bit_set.IntegerBitSet(capacity) = .empty;
    var current = goal.lhs;
    var current_distance: i128 = 0;
    var next: usize = 0;
    while (true) {
        for (0..count) |back| {
            if (used.isSet(back)) continue;
            const less = proven.conditions[(proven.len - 1 - back) % capacity].less orelse continue;
            const distance = current_distance + (Less.distance(current, less.lhs, proven, air, zcu) orelse continue) + @intFromBool(less.strict);
            // Only a limit that is too low by one can still be enough, together with a condition that is strict.
            if (distance < 0) continue;
            used.set(back);
            if (Less.distance(less.rhs, goal.rhs, proven, air, zcu)) |rest| if (distance + rest >= wanted) return true;
            reached[reached_len] = .{ .side = less.rhs, .distance = distance };
            reached_len += 1;
        }
        if (next == reached_len or !proven.follow) return false;
        current = reached[next].side;
        current_distance = reached[next].distance;
        next += 1;
    }
}

/// `lhs < rhs`, or `lhs <= rhs` if not `strict`, of integers as numbers, whatever their types are.
const Less = struct {
    lhs: Side,
    rhs: Side,
    strict: bool,

    /// The smallest and the largest value.
    const Range = struct {
        min: i128,
        max: i128,

        fn ofType(air: *const Air, zcu: *const Zcu, ref: Air.Inst.Ref) ?Range {
            const ty = air.typeOf(ref, &zcu.intern_pool);
            if (ty.zigTypeTag(zcu) != .int) return null;
            const info = ty.intInfo(zcu);
            if (info.bits == 0 or info.bits > 64) return null;
            const one: i128 = 1;
            return switch (info.signedness) {
                .unsigned => .{ .min = 0, .max = (one << @intCast(info.bits)) - 1 },
                .signed => .{ .min = -(one << @intCast(info.bits - 1)), .max = (one << @intCast(info.bits - 1)) - 1 },
            };
        }
    };

    const Side = union(enum) {
        number: i128,
        /// Not the cast of another integer.
        ref: Air.Inst.Ref,

        fn init(proven: *const ProvenChecks, air: *const Air, zcu: *const Zcu, operand: Air.Inst.Ref) Side {
            var ref = operand;
            while (proven.castSource(air, zcu, ref)) |source| ref = source;
            return if (numberOf(zcu, ref)) |number| .{ .number = number } else .{ .ref = ref };
        }

        fn numberOf(zcu: *const Zcu, ref: Air.Inst.Ref) ?i128 {
            return switch (zcu.intern_pool.indexToKey(ref.toInterned() orelse return null)) {
                .int => |int| switch (int.storage) {
                    .big_int => null,
                    inline .u64, .i64 => |number| number,
                },
                else => null,
            };
        }

        fn range(side: Side, air: *const Air, zcu: *const Zcu) ?Range {
            return switch (side) {
                .number => |number| .{ .min = number, .max = number },
                .ref => |ref| .ofType(air, zcu, ref),
            };
        }

        fn eql(a: Side, b: Side, proven: *const ProvenChecks, air: *const Air) bool {
            return switch (a) {
                .number => |number| b == .number and b.number == number,
                .ref => |ref| b == .ref and proven.sameRef(air, ref, b.ref, max_depth),
            };
        }
    };

    /// What `condition` says when it is true or false.
    fn init(proven: *const ProvenChecks, air: *const Air, zcu: *const Zcu, condition: Air.Inst.Index, holds: bool) ?Less {
        const swap, const strict = switch (air.instructions.items(.tag)[@backingInt(condition)]) {
            .cmp_lt => .{ false, true },
            .cmp_lte => .{ false, false },
            .cmp_gt => .{ true, true },
            .cmp_gte => .{ true, false },
            .cmp_eq, .cmp_neq => |tag| return if (holds == (tag == .cmp_neq)) .initUnequal(proven, air, zcu, condition) else null,
            else => return null,
        };
        const bin_op = air.instructions.items(.data)[@backingInt(condition)].bin_op;
        // Not `<` is `>=` for integers, but not for floats.
        if (air.typeOf(bin_op.lhs, &zcu.intern_pool).zigTypeTag(zcu) != .int) return null;
        const lhs: Side = .init(proven, air, zcu, bin_op.lhs);
        const rhs: Side = .init(proven, air, zcu, bin_op.rhs);
        return if (swap == holds)
            .{ .lhs = rhs, .rhs = lhs, .strict = strict == holds }
        else
            .{ .lhs = lhs, .rhs = rhs, .strict = strict == holds };
    }

    /// A value that is not the smallest one of its type is larger than that, and the same for the largest one.
    fn initUnequal(proven: *const ProvenChecks, air: *const Air, zcu: *const Zcu, condition: Air.Inst.Index) ?Less {
        const bin_op = air.instructions.items(.data)[@backingInt(condition)].bin_op;
        const range = Range.ofType(air, zcu, bin_op.lhs) orelse return null;
        const lhs: Side = .init(proven, air, zcu, bin_op.lhs);
        const rhs: Side = .init(proven, air, zcu, bin_op.rhs);
        const value, const number = if (rhs == .number) .{ lhs, rhs.number } else if (lhs == .number) .{ rhs, lhs.number } else return null;
        if (number == range.min) return .{ .lhs = .{ .number = number }, .rhs = value, .strict = true };
        if (number == range.max) return .{ .lhs = value, .rhs = .{ .number = number }, .strict = true };
        return null;
    }

    /// Both `lhs <= rhs` and `rhs <= lhs`, for a condition that says that they are equal.
    fn initEqual(proven: *const ProvenChecks, air: *const Air, zcu: *const Zcu, condition: Air.Inst.Index) ?[2]Less {
        const bin_op = air.instructions.items(.data)[@backingInt(condition)].bin_op;
        if (air.typeOf(bin_op.lhs, &zcu.intern_pool).zigTypeTag(zcu) != .int) return null;
        const lhs: Side = .init(proven, air, zcu, bin_op.lhs);
        const rhs: Side = .init(proven, air, zcu, bin_op.rhs);
        return .{ .{ .lhs = lhs, .rhs = rhs, .strict = false }, .{ .lhs = rhs, .rhs = lhs, .strict = false } };
    }

    /// The largest number that is known without any condition to satisfy `a + number <= b`, from the values that their
    /// types have. Null if there is none.
    fn distance(a: Side, b: Side, proven: *const ProvenChecks, air: *const Air, zcu: *const Zcu) ?i128 {
        if (a == .ref and b == .ref) {
            // The smallest value of a type is never more than the largest one of another.
            return if (a.eql(b, proven, air)) 0 else null;
        }
        const a_range = a.range(air, zcu) orelse return null;
        const b_range = b.range(air, zcu) orelse return null;
        return b_range.min - a_range.max;
    }
};

fn sameRef(proven: *const ProvenChecks, air: *const Air, a: Air.Inst.Ref, b: Air.Inst.Ref, depth: u32) bool {
    if (a == b) return true;
    return proven.sameInst(air, a.toIndex() orelse return false, b.toIndex() orelse return false, depth);
}

/// Whether two instructions compute the same value because they do the same with the same operands.
fn sameInst(proven: *const ProvenChecks, air: *const Air, a: Air.Inst.Index, b: Air.Inst.Index, depth: u32) bool {
    if (a == b) return true;
    if (depth == 0) return false;
    const tag = air.instructions.items(.tag)[@backingInt(a)];
    if (tag != air.instructions.items(.tag)[@backingInt(b)]) return false;
    const a_data = air.instructions.items(.data)[@backingInt(a)];
    const b_data = air.instructions.items(.data)[@backingInt(b)];
    return switch (tag) {
        // Nothing with an effect belongs here, or a dependency on memory that others can write.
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
        => proven.sameRef(air, a_data.bin_op.lhs, b_data.bin_op.lhs, depth - 1) and
            proven.sameRef(air, a_data.bin_op.rhs, b_data.bin_op.rhs, depth - 1),
        .is_null,
        .is_non_null,
        => proven.sameRef(air, a_data.un_op, b_data.un_op, depth - 1),
        .slice_len,
        .slice_ptr,
        .int_cast,
        .bit_cast,
        .trunc,
        => a_data.ty_op.ty.toIntern() == b_data.ty_op.ty.toIntern() and
            proven.sameRef(air, a_data.ty_op.operand, b_data.ty_op.operand, depth - 1),
        .load => a_data.ty_op.operand == b_data.ty_op.operand and
            proven.noteOf(a) != 0 and proven.noteOf(a) == proven.noteOf(b),
        else => false,
    };
}

const Air = @import("../Air.zig");
const Allocator = std.mem.Allocator;
const Forward = @import("Forward.zig");
const Inline = @import("Inline.zig");
const ProvenChecks = @This();
const Zcu = @import("../Zcu.zig");
const std = @import("std");
