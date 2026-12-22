//! Forwards the value of locals that are stored once: an AIR-to-AIR pass before code generation.
//!
//! Sema makes a local for each value that is used through its address, such as the operand of a
//! method that takes a pointer, and for many results. If nothing uses the address of a local but
//! one store, loads, and pointers to parts for loads, no other instruction can reach its memory.
//! If the store also comes before the loads on every path, they read the stored value:
//!
//!     %1 = alloc(*S)
//!     %2 = store(%1, %0)
//!     %3 = struct_field_ptr(%1, 1)
//!     %4 = load(%3)                    %4 = agg_field_val(%0, 1)
//!
//! No access of any other memory moves, so it does not matter what is written in between. A local
//! with a name for the debugger stays as it is.

const Forward = @This();

zcu: *Zcu,
air: *const Air,
/// For each instruction, the index in `locals` of the local that the pointer it returns points into.
roots: []u32,
locals: std.ArrayList(Local) = .empty,
next_scope_id: u32 = 0,

const no_root = std.math.maxInt(u32);

const Local = struct {
    /// The `Scope.id` of the body with the store.
    scope_id: u32 = undefined,
    loop_depth: u32 = undefined,
    /// The stored value.
    value: Air.Inst.Ref = .none,
    has_load: bool = false,
    failed: bool = false,

    fn canForward(local: Local) bool {
        return local.has_load and !local.failed;
    }
};

/// A body and the bodies around it.
const Scope = struct {
    parent: ?*const Scope,
    id: u32,
    loop_depth: u32,

    fn isIn(scope: *const Scope, id: u32) bool {
        var it: ?*const Scope = scope;
        while (it) |s| : (it = s.parent) if (s.id == id) return true;
        return false;
    }
};

const Error = Allocator.Error || error{Unsupported};

pub fn run(zcu: *Zcu, air: *Air) Allocator.Error!void {
    if (std.mem.findScalar(Air.Inst.Tag, air.instructions.items(.tag), .alloc) == null) return;

    const gpa = zcu.gpa;
    const roots = try gpa.alloc(u32, air.instructions.len);
    defer gpa.free(roots);
    @memset(roots, no_root);
    var forward: Forward = .{ .zcu = zcu, .air = air, .roots = roots };
    defer forward.locals.deinit(gpa);
    forward.analyzeBody(air.getMainBody(), null, 0) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Unsupported => return,
    };
    for (forward.locals.items) |local| {
        if (local.canForward()) break;
    } else return;

    var instructions: std.MultiArrayList(Air.Inst) = .empty;
    var extra: std.ArrayList(u32) = .empty;
    var owned = true;
    defer if (owned) {
        instructions.deinit(gpa);
        extra.deinit(gpa);
    };
    try instructions.ensureTotalCapacity(gpa, air.instructions.len);
    try extra.ensureTotalCapacity(gpa, air.extra.items.len);
    // The reserved extra entries come first, as in every `Air`.
    extra.appendNTimesAssumeCapacity(0, @typeInfo(Air.ExtraIndex).@"enum".field_names.len);

    var copier: Copier = try .init(gpa, zcu, air, &instructions, &extra, .{ .forward = &forward });
    defer copier.deinit();
    const main_block = copier.copyMainBody(air.getMainBody()) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Unsupported => return,
    };
    extra.items[@backingInt(Air.ExtraIndex.main_block)] = main_block;

    owned = false;
    air.deinit(gpa);
    air.* = .{ .instructions = instructions.slice(), .extra = extra };
}

fn analyzeBody(f: *Forward, body: []const Air.Inst.Index, parent: ?*const Scope, loop_depth: u32) Error!void {
    const scope: Scope = .{ .parent = parent, .id = f.next_scope_id, .loop_depth = loop_depth };
    f.next_scope_id += 1;
    for (body) |inst| try f.analyzeInst(inst, &scope);
}

fn analyzeInst(f: *Forward, inst: Air.Inst.Index, scope: *const Scope) Error!void {
    const air = f.air;
    const zcu = f.zcu;
    const tag = air.instructions.items(.tag)[@backingInt(inst)];
    const data = air.instructions.items(.data)[@backingInt(inst)];
    switch (tag) {
        .alloc => {
            const ty = data.ty.childType(zcu);
            if (data.ty.isVolatilePtr(zcu) or !ty.hasRuntimeBits(zcu)) return;
            f.roots[@backingInt(inst)] = @intCast(f.locals.items.len);
            return f.locals.append(zcu.gpa, .{});
        },
        .store, .store_safe => {
            f.escape(data.bin_op.rhs);
            const local = f.rootOf(data.bin_op.lhs) orelse return;
            const value_ty = air.typeOf(data.bin_op.rhs, &zcu.intern_pool);
            if (local.value != .none or !f.isLocal(data.bin_op.lhs) or
                value_ty.toIntern() != air.typeOf(data.bin_op.lhs, &zcu.intern_pool).childType(zcu).toIntern())
            {
                local.failed = true;
                return;
            }
            if (data.bin_op.rhs.toInterned()) |value| if (zcu.intern_pool.isUndef(value)) {
                local.failed = true;
                return;
            };
            local.value = data.bin_op.rhs;
            local.scope_id = scope.id;
            local.loop_depth = scope.loop_depth;
        },
        .load, .unwrap_errunion_err_ptr => f.analyzeLoad(data.ty_op.operand, tag == .load, scope),
        .is_null_ptr,
        .is_non_null_ptr,
        .is_err_ptr,
        .is_non_err_ptr,
        => f.analyzeLoad(data.un_op, false, scope),
        .ptr_cast,
        .struct_field_ptr_index_0,
        .struct_field_ptr_index_1,
        .struct_field_ptr_index_2,
        .struct_field_ptr_index_3,
        .optional_payload_ptr,
        .unwrap_errunion_payload_ptr,
        .ptr_slice_len_ptr,
        .ptr_slice_ptr_ptr,
        => f.analyzePart(inst, data.ty_op.operand, data.ty_op.ty, tag == .ptr_cast),
        .struct_field_ptr => {
            const struct_operand = air.extraData(Air.StructField, data.ty_pl.payload).data.struct_operand;
            f.analyzePart(inst, struct_operand, data.ty_pl.ty, false);
        },
        .ptr_elem_ptr => {
            const bin = air.extraData(Air.Bin, data.ty_pl.payload).data;
            f.escape(bin.rhs);
            if (air.typeOf(bin.lhs, &zcu.intern_pool).childType(zcu).zigTypeTag(zcu) == .array) {
                f.analyzePart(inst, bin.lhs, data.ty_pl.ty, false);
            } else f.escape(bin.lhs);
        },
        else => try f.analyzeOther(inst, scope),
    }
}

/// `whole`: the load reads all that `ptr` points to.
fn analyzeLoad(f: *Forward, ptr: Air.Inst.Ref, whole: bool, scope: *const Scope) void {
    const zcu = f.zcu;
    const local = f.rootOf(ptr) orelse return;
    if (local.value == .none or !scope.isIn(local.scope_id)) {
        local.failed = true;
        return;
    }
    const value_ty = f.air.typeOf(local.value, &zcu.intern_pool);
    if (whole and f.isLocal(ptr)) {
        // A backend can keep a scalar local that a loop reads in a register for all of it.
        if (scope.loop_depth > local.loop_depth and isScalar(value_ty, zcu)) local.failed = true;
    } else {
        // Such values are in registers, and constants have no parts that can be read at run time.
        if (value_ty.abiSize(zcu) <= 8 or local.value.toInterned() != null) local.failed = true;
    }
    local.has_load = true;
}

/// `inst` returns a pointer to `ptr_ty`'s child, a part of what `ptr` points to, or all of it if `same`.
fn analyzePart(f: *Forward, inst: Air.Inst.Index, ptr: Air.Inst.Ref, ptr_ty: Type, same: bool) void {
    const zcu = f.zcu;
    const local = f.rootOf(ptr) orelse return;
    const ptr_info = ptr_ty.ptrInfo(zcu);
    const parent_ty = f.air.typeOf(ptr, &zcu.intern_pool).childType(zcu);
    const ok = ok: {
        if (ptr_ty.zigTypeTag(zcu) != .pointer or ptr_info.flags.size != .one or ptr_info.flags.is_volatile or
            ptr_info.flags.vector_index != .none or ptr_info.packed_offset.host_size != 0) break :ok false;
        if (same) break :ok ptr_info.child == parent_ty.toIntern();
        const part_ty: Type = .fromInterned(ptr_info.child);
        if (!part_ty.hasRuntimeBits(zcu)) break :ok false;
        switch (parent_ty.zigTypeTag(zcu)) {
            .@"struct", .@"union" => if (parent_ty.containerLayout(zcu) == .@"packed") break :ok false,
            else => {},
        }
        // Reading a part of a part reads all of the outer one first.
        break :ok f.isLocal(ptr) or parent_ty.abiSize(zcu) <= max_nested_size;
    };
    if (ok) f.roots[@backingInt(inst)] = f.roots[@backingInt(ptr.toIndex().?)] else local.failed = true;
}

const max_nested_size = 16;

fn isScalar(ty: Type, zcu: *const Zcu) bool {
    return switch (ty.zigTypeTag(zcu)) {
        .int, .bool, .@"enum", .error_set => ty.abiSize(zcu) <= 8,
        .pointer => !ty.isSlice(zcu),
        .optional => ty.isPtrLikeOptional(zcu),
        else => false,
    };
}

/// Any use but those above.
fn escape(f: *Forward, ref: Air.Inst.Ref) void {
    if (f.rootOf(ref)) |local| local.failed = true;
}

fn rootOf(f: *Forward, ref: Air.Inst.Ref) ?*Local {
    const inst = ref.toIndexAllowNone() orelse return null;
    const root = f.roots[@backingInt(inst)];
    return if (root == no_root) null else &f.locals.items[root];
}

/// Whether `ref`, which has a root, points to all of it.
fn isLocal(f: *const Forward, ref: Air.Inst.Ref) bool {
    var inst = ref.toIndex().?;
    while (true) switch (f.air.instructions.items(.tag)[@backingInt(inst)]) {
        .alloc => return true,
        .ptr_cast => inst = f.air.instructions.items(.data)[@backingInt(inst)].ty_op.operand.toIndex().?,
        else => return false,
    };
}

fn analyzeOther(f: *Forward, inst: Air.Inst.Index, scope: *const Scope) Error!void {
    const air = f.air;
    const tag = air.instructions.items(.tag)[@backingInt(inst)];
    const data = air.instructions.items(.data)[@backingInt(inst)];
    const depth = scope.loop_depth;
    switch (Inline.shape(tag) orelse ownShape(tag) orelse return error.Unsupported) {
        .none, .ty, .arg, .ty_nav, .dbg_stmt, .repeat => {},
        .un_op => f.escape(data.un_op),
        .bin_op => {
            f.escape(data.bin_op.lhs);
            f.escape(data.bin_op.rhs);
        },
        .ty_op => f.escape(data.ty_op.operand),
        .atomic_load => f.escape(data.atomic_load.ptr),
        .prefetch => f.escape(data.prefetch.ptr),
        .reduce => f.escape(data.reduce.operand),
        .br => f.escape(data.br.operand),
        .ty_pl_bin => f.escapeExtra(Air.Bin, data.ty_pl.payload),
        .ty_pl_struct_field => f.escapeExtra(Air.StructField, data.ty_pl.payload),
        .ty_pl_field_parent_ptr => f.escapeExtra(Air.FieldParentPtr, data.ty_pl.payload),
        .ty_pl_vector_cmp => f.escapeExtra(Air.VectorCmp, data.ty_pl.payload),
        .ty_pl_cmpxchg => f.escapeExtra(Air.Cmpxchg, data.ty_pl.payload),
        .ty_pl_union_init => f.escapeExtra(Air.UnionInit, data.ty_pl.payload),
        .ty_pl_aggregate_init => {
            const len: usize = @intCast(data.ty_pl.ty.arrayLenIp(&f.zcu.intern_pool));
            for (air.extra.items[data.ty_pl.payload..][0..len]) |elem| f.escape(@fromBackingInt(elem));
        },
        .ty_pl_shuffle_one => f.escape(air.unwrapShuffleOne(f.zcu, inst).operand),
        .ty_pl_shuffle_two => {
            const unwrapped = air.unwrapShuffleTwo(f.zcu, inst);
            f.escape(unwrapped.operand_a);
            f.escape(unwrapped.operand_b);
        },
        .ty_pl_asm => {
            const unwrapped = air.unwrapAsm(inst);
            for (unwrapped.outputs) |ref| f.escape(ref);
            for (unwrapped.inputs) |ref| f.escape(ref);
        },
        .ty_pl_try_ptr => {
            const try_ptr = air.unwrapTryPtr(inst);
            f.escape(try_ptr.error_union_ptr);
            try f.analyzeBody(try_ptr.else_body, scope, depth);
        },
        .ty_pl_block => try f.analyzeBody(
            air.unwrapBlock(inst).body,
            scope,
            if (tag == .loop) depth + 1 else depth,
        ),
        .ty_pl_dbg_inline_block => try f.analyzeBody(air.unwrapDbgBlock(inst).body, scope, depth),
        .pl_op_bin => {
            f.escape(data.pl_op.operand);
            f.escapeExtra(Air.Bin, data.pl_op.payload);
        },
        .pl_op_call => {
            f.escape(data.pl_op.operand);
            for (air.unwrapCall(inst).args) |arg| f.escape(arg);
        },
        .pl_op_atomic_rmw => {
            f.escape(data.pl_op.operand);
            f.escapeExtra(Air.AtomicRmw, data.pl_op.payload);
        },
        .pl_op_cond_br => {
            const cond_br = air.unwrapCondBr(inst);
            f.escape(cond_br.condition);
            try f.analyzeBody(cond_br.then_body, scope, depth);
            try f.analyzeBody(cond_br.else_body, scope, depth);
        },
        .pl_op_switch_br => {
            const switch_br = air.unwrapSwitch(inst);
            f.escape(switch_br.operand);
            const case_depth = if (tag == .loop_switch_br) depth + 1 else depth;
            var it = switch_br.iterateCases();
            while (it.next()) |case| {
                for (case.items) |item| f.escape(item);
                for (case.ranges) |range| for (range) |item| f.escape(item);
                try f.analyzeBody(case.body, scope, case_depth);
            }
            try f.analyzeBody(it.elseBody(), scope, case_depth);
        },
        .pl_op_try => {
            f.escape(data.pl_op.operand);
            try f.analyzeBody(air.unwrapTry(inst).else_body, scope, depth);
        },
        .pl_op_name, .pl_op_immediate => f.escape(data.pl_op.operand),
    }
}

fn escapeExtra(f: *Forward, comptime T: type, index: u32) void {
    const extra = f.air.extraData(T, index).data;
    inline for (@typeInfo(T).@"struct".field_names) |name| {
        if (@TypeOf(@field(extra, name)) == Air.Inst.Ref) f.escape(@field(extra, name));
    }
}

/// The operands of instructions that `Inline.shape` leaves out because they cannot move to another function.
pub fn ownShape(tag: Air.Inst.Tag) ?Inline.Shape {
    return switch (tag) {
        .ret_addr, .frame_addr, .c_va_start, .err_return_trace, .save_err_return_trace_index => .none,
        .c_va_arg, .c_va_copy => .ty_op,
        .c_va_end, .set_err_return_trace => .un_op,
        .call_always_tail => .pl_op_call,
        else => null,
    };
}

/// Called for each instruction that `c` copies. Returns whether it is part of a forwarded local.
pub fn replace(f: *Forward, c: *Copier, inst: Air.Inst.Index) Copier.CopyError!bool {
    const data = f.air.instructions.items(.data)[@backingInt(inst)];
    const ptr: Air.Inst.Ref, const result: union(enum) { all, un_op: Air.Inst.Tag, ty_op: Air.Inst.Tag } =
        switch (f.air.instructions.items(.tag)[@backingInt(inst)]) {
            .store, .store_safe => {
                const local = f.rootOf(data.bin_op.lhs) orelse return false;
                return local.canForward();
            },
            .load => .{ data.ty_op.operand, .all },
            .unwrap_errunion_err_ptr => .{ data.ty_op.operand, .{ .ty_op = .unwrap_errunion_err } },
            .is_null_ptr => .{ data.un_op, .{ .un_op = .is_null } },
            .is_non_null_ptr => .{ data.un_op, .{ .un_op = .is_non_null } },
            .is_err_ptr => .{ data.un_op, .{ .un_op = .is_err } },
            .is_non_err_ptr => .{ data.un_op, .{ .un_op = .is_non_err } },
            else => {
                const local = f.rootOf(inst.toRef()) orelse return false;
                return local.canForward();
            },
        };
    const local = f.rootOf(ptr) orelse return false;
    if (!local.canForward()) return false;
    const value = try f.valueAt(c, local, ptr);
    c.map[@backingInt(inst)] = switch (result) {
        .all => value,
        .un_op => |tag| try add(c, .{ .tag = tag, .data = .{ .un_op = value } }),
        .ty_op => |tag| try add(c, .{ .tag = tag, .data = .{ .ty_op = .{ .ty = data.ty_op.ty, .operand = value } } }),
    };
    return true;
}

/// Adds the instructions that read what `ptr` points to from the value of `local`.
fn valueAt(f: *Forward, c: *Copier, local: *const Local, ptr: Air.Inst.Ref) Copier.CopyError!Air.Inst.Ref {
    const inst = ptr.toIndex().?;
    const tag = f.air.instructions.items(.tag)[@backingInt(inst)];
    const data = f.air.instructions.items(.data)[@backingInt(inst)];
    switch (tag) {
        .alloc => return c.ref(local.value),
        .ptr_cast => return f.valueAt(c, local, data.ty_op.operand),
        .struct_field_ptr => {
            const field = f.air.extraData(Air.StructField, data.ty_pl.payload).data;
            return addField(c, try f.valueAt(c, local, field.struct_operand), field.field_index, data.ty_pl.ty.childType(f.zcu));
        },
        .struct_field_ptr_index_0,
        .struct_field_ptr_index_1,
        .struct_field_ptr_index_2,
        .struct_field_ptr_index_3,
        => return addField(c, try f.valueAt(c, local, data.ty_op.operand), switch (tag) {
            .struct_field_ptr_index_0 => 0,
            .struct_field_ptr_index_1 => 1,
            .struct_field_ptr_index_2 => 2,
            .struct_field_ptr_index_3 => 3,
            else => unreachable,
        }, data.ty_op.ty.childType(f.zcu)),
        .ptr_elem_ptr => {
            const bin = f.air.extraData(Air.Bin, data.ty_pl.payload).data;
            return add(c, .{ .tag = .array_elem_val, .data = .{ .bin_op = .{
                .lhs = try f.valueAt(c, local, bin.lhs),
                .rhs = try c.ref(bin.rhs),
            } } });
        },
        else => return add(c, .{
            .tag = switch (tag) {
                .optional_payload_ptr => .optional_payload,
                .unwrap_errunion_payload_ptr => .unwrap_errunion_payload,
                .ptr_slice_len_ptr => .slice_len,
                .ptr_slice_ptr_ptr => .slice_ptr,
                else => unreachable, // not from `analyzePart`
            },
            .data = .{ .ty_op = .{
                .ty = data.ty_op.ty.childType(f.zcu),
                .operand = try f.valueAt(c, local, data.ty_op.operand),
            } },
        }),
    }
}

fn addField(c: *Copier, operand: Air.Inst.Ref, index: u32, ty: Type) Copier.CopyError!Air.Inst.Ref {
    const payload: u32 = @intCast(c.extra.items.len);
    comptime std.debug.assert(std.mem.eql(u8, @typeInfo(Air.StructField).@"struct".field_names[0], "struct_operand"));
    try c.extra.appendSlice(c.gpa, &.{ @backingInt(operand), index });
    return add(c, .{ .tag = .agg_field_val, .data = .{ .ty_pl = .{ .ty = ty, .payload = payload } } });
}

fn add(c: *Copier, inst: Air.Inst) Copier.CopyError!Air.Inst.Ref {
    const index = try c.addInst(inst);
    try c.scratch.append(c.gpa, index);
    return index.toRef();
}

const Air = @import("../Air.zig");
const Allocator = std.mem.Allocator;
const Copier = Inline.Copier;
const Inline = @import("Inline.zig");
const std = @import("std");
const Type = @import("../Type.zig");
const Zcu = @import("../Zcu.zig");
