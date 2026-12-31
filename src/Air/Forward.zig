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
//! `try` on the address of such a local, as in `(try f())[0..n]`, becomes `try` on the value.
//!
//! No access of any other memory moves, so it does not matter what is written in between.
//!
//! In Debug, a local with a name for the debugger stays as it is. In the other modes, a name is no
//! use of a value. It stays for the debugger, but without the value if that is no longer in one place.
//!
//! On the way, it loads only the needed parts of structs and unions. If all uses of a load read one
//! field or the tag, also through a forwarded local, only these are loaded:
//!
//!     %1 = load(%0)                    %1 = struct_field_ptr(%0, 1)
//!     ...                              %2 = load(%1)
//!     %3 = agg_field_val(%1, 1)        ...
//!
//! They are loaded where the whole was loaded, so what is written before a use does not matter.
//!
//! If fields of such a field are read, the pass runs again and splits the load of that field too.
//!
//! A large parameter has no load to split. With the calling convention of Zig, it is memory that nothing
//! writes until the function returns, and a large field of it is a place in this memory, without a copy:
//!
//!     %1 = alloc(*S)
//!     %2 = store(%1, %0)
//!     %3 = struct_field_ptr(%1, 1)     %3 = agg_field_val(%0, 1)
//!     %4 = struct_field_ptr(%3, 2)
//!     %5 = load(%4)                    %5 = agg_field_val(%3, 2)

const Forward = @This();

pt: Zcu.PerThread,
zcu: *Zcu,
air: *const Air,
/// For each instruction, the index in `locals` of the local that the pointer it returns points into,
/// or `load_bit` and the index in `loads` of the load that it is.
roots: []u32,
locals: std.ArrayList(Local) = .empty,
loads: std.ArrayList(Load) = .empty,
/// What is loaded for each part of each load that is split.
part_values: std.ArrayList(Air.Inst.Ref) = .empty,
next_scope_id: u32 = 0,
/// There are reads of fields inside of the fields of a load.
has_nested: bool = false,
options: Options,

pub const Options = struct {
    /// Each name for the debugger is a use of its value.
    keeps_variables: bool,
    /// For the backend, a large field of a large parameter is a place in the parameter.
    params_are_places: bool,
};

const no_root = std.math.maxInt(u32);
const load_bit = 1 << 31;

/// Which fields of a struct or union are used, by index, and `tag_part`.
const Parts = std.bit_set.Integer(64);
const tag_part = 63;

/// A load of a struct or union that is larger than a register.
const Load = struct {
    inst: Air.Inst.Index,
    ptr: Air.Inst.Ref,
    ty: Type,
    parts: Parts = .empty,
    /// There are uses of more than one part at a time.
    whole: bool = false,
    is_split: bool = false,
    /// The index in `part_values` of the first part.
    first_part: u32 = undefined,
};

const Local = struct {
    /// The `Scope.id` of the body with the store.
    scope_id: u32 = undefined,
    loop_depth: u32 = undefined,
    /// The stored value.
    value: Air.Inst.Ref = .none,
    has_load: bool = false,
    failed: bool = false,
    /// What is read of `value` other than by loads of all of it, if it is one of `loads`.
    parts: Parts = .empty,
    whole: bool = false,
    /// Fields inside of its fields are read, which is only good if the stored load is split.
    nested: bool = false,
    /// `value` points into another local, as in `const p = &local`. That local can only be forwarded
    /// when this one is gone.
    holds_address: bool = false,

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

/// How many levels of fields inside of fields `run` follows.
const max_depth = 4;

pub fn run(pt: Zcu.PerThread, air: *Air, options: Options) Allocator.Error!void {
    for (0..max_depth) |_| if (!try runOnce(pt, air, options)) return;
}

/// Returns whether there is more to do: it left loads of fields of which only parts can be needed, or
/// it removed locals with the addresses of others.
fn runOnce(pt: Zcu.PerThread, air: *Air, options: Options) Allocator.Error!bool {
    for (air.instructions.items(.tag)) |tag| switch (tag) {
        .alloc, .agg_field_val, .get_union_tag => break,
        else => {},
    } else return false;

    const zcu = pt.zcu;
    const gpa = zcu.gpa;
    const roots = try gpa.alloc(u32, air.instructions.len);
    defer gpa.free(roots);
    @memset(roots, no_root);
    var forward: Forward = .{ .pt = pt, .zcu = zcu, .air = air, .roots = roots, .options = options };
    defer forward.locals.deinit(gpa);
    defer forward.loads.deinit(gpa);
    defer forward.part_values.deinit(gpa);
    forward.analyzeBody(air.getMainBody(), null, 0) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Unsupported => return false,
    };
    const has_split = try forward.splitLoads();
    var has_forward = false;
    var has_address = false;
    for (forward.locals.items) |local| if (local.canForward()) {
        has_forward = true;
        if (local.holds_address) has_address = true;
    };
    if (!has_forward and !has_split) return false;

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
        error.Unsupported => return false,
    };
    extra.items[@backingInt(Air.ExtraIndex.main_block)] = main_block;

    owned = false;
    air.deinit(gpa);
    air.* = .{ .instructions = instructions.slice(), .extra = extra };
    return has_address or (has_split and forward.has_nested);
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
            const local = f.rootOf(data.bin_op.lhs) orelse return f.escape(data.bin_op.rhs);
            // `splitLoads` decides about a stored load.
            const stored_load = f.loadOf(data.bin_op.rhs);
            const holds_address = f.rootOf(data.bin_op.rhs) != null;
            if (stored_load == null) f.escape(data.bin_op.rhs);
            const value_ty = air.typeOf(data.bin_op.rhs, &zcu.intern_pool);
            if (local.value != .none or !f.isLocal(data.bin_op.lhs) or
                value_ty.toIntern() != air.typeOf(data.bin_op.lhs, &zcu.intern_pool).childType(zcu).toIntern())
            {
                if (stored_load) |load| load.whole = true;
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
            local.holds_address = holds_address;
        },
        .load => {
            try f.addLoad(inst, data.ty_op.ty, data.ty_op.operand);
            f.analyzeLoad(data.ty_op.operand, inst, scope);
        },
        .slice_elem_val, .ptr_elem_val => {
            f.escape(data.bin_op.lhs);
            f.escape(data.bin_op.rhs);
            try f.addLoad(inst, air.typeOf(data.bin_op.lhs, &zcu.intern_pool).childType(zcu), data.bin_op.lhs);
        },
        .agg_field_val => {
            const field = air.extraData(Air.StructField, data.ty_pl.payload).data;
            if (f.loadOf(field.struct_operand)) |load| load.parts.set(field.field_index) else f.noteNested(field.struct_operand);
        },
        .get_union_tag => if (f.loadOf(data.ty_op.operand)) |load| load.parts.set(tag_part) else f.noteNested(data.ty_op.operand),
        .unwrap_errunion_err_ptr => f.analyzeLoad(data.ty_op.operand, null, scope),
        .is_null_ptr,
        .is_non_null_ptr,
        .is_err_ptr,
        .is_non_err_ptr,
        => f.analyzeLoad(data.un_op, null, scope),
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

/// A part of `ref` is read.
fn noteNested(f: *Forward, ref: Air.Inst.Ref) void {
    const inst = ref.toIndex() orelse return;
    if (f.air.instructions.items(.tag)[@backingInt(inst)] != .agg_field_val) return;
    const payload = f.air.instructions.items(.data)[@backingInt(inst)].ty_pl.payload;
    if (f.loadOf(f.air.extraData(Air.StructField, payload).data.struct_operand) != null) f.has_nested = true;
}

/// `load`: the instruction, if it reads all that `ptr` points to.
fn analyzeLoad(f: *Forward, ptr: Air.Inst.Ref, load: ?Air.Inst.Index, scope: *const Scope) void {
    const zcu = f.zcu;
    const local = f.rootOf(ptr) orelse return;
    if (local.value == .none or !scope.isIn(local.scope_id)) {
        local.failed = true;
        return;
    }
    const value_ty = f.air.typeOf(local.value, &zcu.intern_pool);
    if (load != null and f.isLocal(ptr)) {
        // A backend can keep a scalar local that a loop reads in a register for all of it. The address of
        // a local needs none.
        if (scope.loop_depth > local.loop_depth and !local.holds_address and isScalar(value_ty, zcu)) local.failed = true;
    } else {
        // Such values are in registers, and constants have no parts that can be read at run time.
        if (value_ty.abiSize(zcu) <= 8 or local.value.toInterned() != null) local.failed = true;
    }
    local.has_load = true;
    if (f.loadOf(local.value) == null) return;
    if (f.fieldOf(ptr)) |index| local.parts.set(index) else if (load == null or f.loadOf(load.?.toRef()) == null) local.whole = true;
}

/// The index of the outermost field of a local that `ptr` points into, null for all of it.
fn fieldOf(f: *const Forward, ptr: Air.Inst.Ref) ?u32 {
    const inst = ptr.toIndex().?;
    const data = f.air.instructions.items(.data)[@backingInt(inst)];
    const tag = f.air.instructions.items(.tag)[@backingInt(inst)];
    const operand = switch (tag) {
        .alloc => return null,
        .struct_field_ptr => f.air.extraData(Air.StructField, data.ty_pl.payload).data.struct_operand,
        .ptr_elem_ptr => f.air.extraData(Air.Bin, data.ty_pl.payload).data.lhs,
        else => data.ty_op.operand,
    };
    return f.fieldOf(operand) orelse switch (tag) {
        .struct_field_ptr => f.air.extraData(Air.StructField, data.ty_pl.payload).data.field_index,
        .struct_field_ptr_index_0 => 0,
        .struct_field_ptr_index_1 => 1,
        .struct_field_ptr_index_2 => 2,
        .struct_field_ptr_index_3 => 3,
        else => null,
    };
}

/// `inst` loads a `ty` from `ptr`, or from an element of it.
fn addLoad(f: *Forward, inst: Air.Inst.Index, ty: Type, ptr: Air.Inst.Ref) Error!void {
    const zcu = f.zcu;
    const field_count = switch (ty.zigTypeTag(zcu)) {
        .@"struct" => ty.structFieldCount(zcu),
        .@"union" => zcu.typeToUnion(ty).?.field_types.len,
        else => return,
    };
    if (field_count > tag_part or ty.abiSize(zcu) <= 8) return;
    const ptr_info = f.air.typeOf(ptr, &zcu.intern_pool).ptrInfo(zcu);
    if (ptr_info.flags.is_volatile or ptr_info.flags.vector_index != .none or ptr_info.packed_offset.host_size != 0 or
        ptr_info.flags.address_space != .generic) return;
    f.roots[@backingInt(inst)] = load_bit | @as(u32, @intCast(f.loads.items.len));
    try f.loads.append(zcu.gpa, .{ .inst = inst, .ptr = ptr, .ty = ty });
}

/// Finds the loads of which only parts are needed. Returns whether there are any.
fn splitLoads(f: *Forward) Allocator.Error!bool {
    for (f.locals.items) |local| {
        const load = f.loadOf(local.value) orelse continue;
        load.parts.setUnion(local.parts);
        if (local.whole or !local.canForward()) load.whole = true;
    }
    var any = false;
    var i = f.loads.items.len;
    // The uses of a load from a local are uses of the one that was stored there, which comes before it.
    while (i > 0) {
        i -= 1;
        const load = &f.loads.items[i];
        if (f.forwardedFrom(load)) |local| {
            if (f.loadOf(local.value)) |stored| if (f.isLocal(load.ptr)) {
                stored.parts.setUnion(load.parts);
                if (load.whole) stored.whole = true;
            };
        } else if (!load.whole and load.parts.mask != 0 and f.isWorthSplitting(load)) {
            load.is_split = true;
            load.first_part = @intCast(f.part_values.items.len);
            try f.part_values.appendNTimes(f.zcu.gpa, .none, load.parts.count());
            any = true;
        }
    }
    // Without a split, each read of a nested field would copy all of the outer one.
    for (f.locals.items) |*local| if (local.nested and local.canForward()) {
        if (f.splitLoadOf(local.value) == null) local.failed = true else f.has_nested = true;
    };
    return any;
}

fn isWorthSplitting(f: *const Forward, load: *const Load) bool {
    const zcu = f.zcu;
    var size: u64 = 0;
    var it = load.parts.iterator(.{});
    while (it.next()) |part| {
        if (load.ty.zigTypeTag(zcu) == .@"struct" and load.ty.structFieldIsComptime(part, zcu)) return false;
        const part_ty = f.partType(load.ty, part);
        if (!part_ty.hasRuntimeBits(zcu)) return false;
        size += part_ty.abiSize(zcu);
    }
    // Fields of a union overlap, and each is loaded even if the tag says that another one is active.
    return size <= load.ty.abiSize(zcu);
}

fn partType(f: *const Forward, ty: Type, part: usize) Type {
    return if (part == tag_part) ty.unionTagTypeRuntime(f.zcu).? else ty.fieldType(part, f.zcu);
}

fn loadOf(f: *const Forward, ref: Air.Inst.Ref) ?*Load {
    const inst = ref.toIndexAllowNone() orelse return null;
    const root = f.roots[@backingInt(inst)];
    return if (root == no_root or root & load_bit == 0) null else &f.loads.items[root & ~@as(u32, load_bit)];
}

/// The forwarded local that `load` reads.
fn forwardedFrom(f: *const Forward, load: *const Load) ?*Local {
    if (f.air.instructions.items(.tag)[@backingInt(load.inst)] != .load) return null;
    const local = f.rootOf(load.ptr) orelse return null;
    return if (local.canForward()) local else null;
}

/// The split load whose value `ref` is.
fn splitLoadOf(f: *const Forward, ref: Air.Inst.Ref) ?*const Load {
    var load = f.loadOf(ref) orelse return null;
    while (f.forwardedFrom(load)) |local| {
        if (!f.isLocal(load.ptr)) return null;
        load = f.loadOf(local.value) orelse return null;
    }
    return if (load.is_split) load else null;
}

fn partValue(f: *const Forward, load: *const Load, part: u32) *Air.Inst.Ref {
    const before = load.parts.mask & ((@as(u64, 1) << @intCast(part)) - 1);
    return &f.part_values.items[load.first_part + @popCount(before)];
}

/// Adds the loads of the parts of `load`.
fn addParts(f: *Forward, c: *Copier, load: *const Load) Copier.CopyError!void {
    const pt = f.pt;
    const zcu = f.zcu;
    const ip = &zcu.intern_pool;
    const data = f.air.instructions.items(.data)[@backingInt(load.inst)];
    var ptr = try c.ref(load.ptr);
    var ptr_ty = f.air.typeOf(load.ptr, ip);
    const tag = f.air.instructions.items(.tag)[@backingInt(load.inst)];
    if (tag != .load) {
        ptr_ty = try ptr_ty.elemPtrType(null, pt);
        ptr = try addBin(c, if (tag == .slice_elem_val) .slice_elem_ptr else .ptr_elem_ptr, ptr_ty, ptr, try c.ref(data.bin_op.rhs));
    }
    var it = load.parts.iterator(.{});
    while (it.next()) |part| {
        const part_ty = f.partType(load.ty, part);
        const part_ptr = if (part == tag_part) tag_ptr: {
            const offset = load.ty.unionGetLayout(zcu).tagOffset();
            const ptr_align = ptr_ty.ptrInfo(zcu).flags.alignment;
            const tag_ptr_ty = try pt.ptrType(.{ .child = part_ty.toIntern(), .flags = .{
                .alignment = if (ptr_align == .none) .none else ptr_align.minStrict(part_ty.abiAlignment(zcu)),
                .is_const = true,
            } });
            const start = if (offset == 0) ptr else start: {
                const bytes = try add(c, .{ .tag = .ptr_cast, .data = .{ .ty_op = .{ .ty = .manyptr_const_u8, .operand = ptr } } });
                break :start try addBin(c, .ptr_add, .manyptr_const_u8, bytes, .fromValue(try pt.intValue(.usize, offset)));
            };
            break :tag_ptr try add(c, .{ .tag = .ptr_cast, .data = .{ .ty_op = .{ .ty = tag_ptr_ty, .operand = start } } });
        } else field_ptr: {
            const payload: u32 = @intCast(c.extra.items.len);
            try c.extra.appendSlice(c.gpa, &.{ @backingInt(ptr), @intCast(part) });
            const field_ptr_ty = try ptr_ty.fieldPtrType(@intCast(part), pt);
            break :field_ptr try add(c, .{ .tag = .struct_field_ptr, .data = .{ .ty_pl = .{ .ty = field_ptr_ty, .payload = payload } } });
        };
        f.partValue(load, @intCast(part)).* = try add(c, .{ .tag = .load, .data = .{ .ty_op = .{ .ty = part_ty, .operand = part_ptr } } });
    }
}

fn addBin(c: *Copier, tag: Air.Inst.Tag, ty: Type, lhs: Air.Inst.Ref, rhs: Air.Inst.Ref) Copier.CopyError!Air.Inst.Ref {
    const payload: u32 = @intCast(c.extra.items.len);
    try c.extra.appendSlice(c.gpa, &.{ @backingInt(lhs), @backingInt(rhs) });
    return add(c, .{ .tag = tag, .data = .{ .ty_pl = .{ .ty = ty, .payload = payload } } });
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
        if (f.isLocal(ptr) or f.isTryPayload(ptr) or parent_ty.abiSize(zcu) <= max_nested_size) break :ok true;
        if (f.isPlace(ptr, local)) break :ok true;
        // Reading a part of a part reads all of the outer one first, unless its load can be split again.
        if (!f.isNestedField(ptr) or (local.value != .none and f.loadOf(local.value) == null)) break :ok false;
        local.nested = true;
        break :ok true;
    };
    if (ok) f.roots[@backingInt(inst)] = f.roots[@backingInt(ptr.toIndex().?)] else local.failed = true;
}

/// `try` on the stored value gives the payload, which all loads through the returned pointer can use.
/// If the pointer has other uses, for example to slice an array, the local stays in memory.
fn analyzeTryPtr(f: *Forward, inst: Air.Inst.Index, scope: *const Scope) void {
    const zcu = f.zcu;
    const try_ptr = f.air.unwrapTryPtr(inst);
    const local = f.rootOf(try_ptr.error_union_ptr) orelse return;
    const ptr_info = try_ptr.error_union_payload_ptr_ty.ptrInfo(zcu);
    const payload_ty: Type = .fromInterned(ptr_info.child);
    if (!f.isLocal(try_ptr.error_union_ptr) or ptr_info.flags.is_volatile or !payload_ty.hasRuntimeBits(zcu) or
        payload_ty.toIntern() != f.air.typeOf(try_ptr.error_union_ptr, &zcu.intern_pool).childType(zcu).errorUnionPayload(zcu).toIntern())
    {
        local.failed = true;
        return;
    }
    f.analyzeLoad(try_ptr.error_union_ptr, null, scope);
    f.roots[@backingInt(inst)] = f.roots[@backingInt(try_ptr.error_union_ptr.toIndex().?)];
}

const max_nested_size = 16;

/// Whether `ptr` points to a large field of `local`, which holds a parameter, so its value needs no copy.
/// Parameters come before all other instructions, so their fields are there wherever `ptr` is.
fn isPlace(f: *const Forward, ptr: Air.Inst.Ref, local: *const Local) bool {
    const zcu = f.zcu;
    if (!f.options.params_are_places) return false;
    const value = local.value.toIndexAllowNone() orelse return false;
    if (f.air.instructions.items(.tag)[@backingInt(value)] != .arg) return false;
    const ty = f.air.typeOf(ptr, &zcu.intern_pool).childType(zcu);
    return switch (ty.zigTypeTag(zcu)) {
        .@"struct", .@"union", .array => ty.abiSize(zcu) > max_nested_size and f.isReachedThroughFields(ptr),
        else => false,
    };
}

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
    if (f.rootOf(ref)) |local| local.failed = true else if (f.loadOf(ref)) |load| load.whole = true;
}

fn rootOf(f: *const Forward, ref: Air.Inst.Ref) ?*Local {
    const inst = ref.toIndexAllowNone() orelse return null;
    const root = f.roots[@backingInt(inst)];
    return if (root & load_bit != 0) null else &f.locals.items[root];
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

/// Whether `ref`, which has a root, points to a struct or union that is reached through fields only.
fn isNestedField(f: *const Forward, ref: Air.Inst.Ref) bool {
    const zcu = f.zcu;
    switch (f.air.typeOf(ref, &zcu.intern_pool).childType(zcu).zigTypeTag(zcu)) {
        .@"struct", .@"union" => {},
        else => return false,
    }
    return f.isReachedThroughFields(ref);
}

fn isReachedThroughFields(f: *const Forward, ref: Air.Inst.Ref) bool {
    var inst = ref.toIndex().?;
    while (true) {
        const data = f.air.instructions.items(.data)[@backingInt(inst)];
        inst = switch (f.air.instructions.items(.tag)[@backingInt(inst)]) {
            .alloc => return true,
            .struct_field_ptr => f.air.extraData(Air.StructField, data.ty_pl.payload).data.struct_operand,
            .ptr_cast,
            .struct_field_ptr_index_0,
            .struct_field_ptr_index_1,
            .struct_field_ptr_index_2,
            .struct_field_ptr_index_3,
            => data.ty_op.operand,
            else => return false,
        }.toIndex().?;
    }
}

/// Whether `ref`, which has a root, points to all of what a `try_ptr` returned.
fn isTryPayload(f: *const Forward, ref: Air.Inst.Ref) bool {
    var inst = ref.toIndex().?;
    while (true) switch (f.air.instructions.items(.tag)[@backingInt(inst)]) {
        .try_ptr, .try_ptr_cold => return true,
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
            f.analyzeTryPtr(inst, scope);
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
        .pl_op_name => if (f.options.keeps_variables) f.escape(data.pl_op.operand),
        .pl_op_immediate => f.escape(data.pl_op.operand),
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

/// Called for each instruction that `c` copies. Returns whether it is part of a forwarded local or a split load.
pub fn replace(f: *Forward, c: *Copier, inst: Air.Inst.Index) Copier.CopyError!bool {
    const data = f.air.instructions.items(.data)[@backingInt(inst)];
    const ptr: Air.Inst.Ref, const result: union(enum) { all, un_op: Air.Inst.Tag, ty_op: Air.Inst.Tag } =
        switch (f.air.instructions.items(.tag)[@backingInt(inst)]) {
            .store, .store_safe => {
                const local = f.rootOf(data.bin_op.lhs) orelse return false;
                return local.canForward();
            },
            .load => load: {
                if (f.splitLoadOf(inst.toRef())) |load| {
                    if (load.inst == inst) try f.addParts(c, load);
                    return true;
                }
                break :load .{ data.ty_op.operand, .all };
            },
            .slice_elem_val, .ptr_elem_val => {
                const load = f.splitLoadOf(inst.toRef()) orelse return false;
                try f.addParts(c, load);
                return true;
            },
            .agg_field_val => {
                const field = f.air.extraData(Air.StructField, data.ty_pl.payload).data;
                const load = f.splitLoadOf(field.struct_operand) orelse return false;
                c.map[@backingInt(inst)] = f.partValue(load, field.field_index).*;
                return true;
            },
            .get_union_tag => {
                const load = f.splitLoadOf(data.ty_op.operand) orelse return false;
                c.map[@backingInt(inst)] = f.partValue(load, tag_part).*;
                return true;
            },
            .unwrap_errunion_err_ptr => .{ data.ty_op.operand, .{ .ty_op = .unwrap_errunion_err } },
            .is_null_ptr => .{ data.un_op, .{ .un_op = .is_null } },
            .is_non_null_ptr => .{ data.un_op, .{ .un_op = .is_non_null } },
            .is_err_ptr => .{ data.un_op, .{ .un_op = .is_err } },
            .is_non_err_ptr => .{ data.un_op, .{ .un_op = .is_non_err } },
            .try_ptr, .try_ptr_cold => return f.replaceTryPtr(c, inst),
            .dbg_var_ptr, .dbg_var_val, .dbg_arg_inline => return f.replaceName(c, inst),
            else => {
                const local = f.rootOf(inst.toRef()) orelse return false;
                if (!local.canForward()) return false;
                // Here and not where it is used, which can be in a loop.
                if (f.isField(inst) and f.isPlace(inst.toRef(), local)) c.map[@backingInt(inst)] = try f.readAt(c, local, inst.toRef());
                return true;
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

/// Keeps the name and the type of a variable whose value is no longer in one place.
fn replaceName(f: *Forward, c: *Copier, inst: Air.Inst.Index) Copier.CopyError!bool {
    const pl_op = f.air.instructions.items(.data)[@backingInt(inst)].pl_op;
    if (f.rootOf(pl_op.operand)) |local| {
        if (!local.canForward()) return false;
    } else if (f.splitLoadOf(pl_op.operand) == null) return false;
    const ty = f.air.typeOf(pl_op.operand, &f.zcu.intern_pool);
    const tag = f.air.instructions.items(.tag)[@backingInt(inst)];
    const old_name: Air.NullTerminatedString = @fromBackingInt(pl_op.payload);
    const payload = if (old_name == .none) pl_op.payload else payload: {
        const name = old_name.toSlice(f.air.*);
        const start = c.extra.items.len;
        // With a zero after it, and no undefined bytes.
        try c.extra.appendNTimes(c.gpa, 0, name.len / 4 + 1);
        @memcpy(std.mem.sliceAsBytes(c.extra.items[start..])[0..name.len], name);
        break :payload @as(u32, @intCast(start));
    };
    _ = try add(c, .{ .tag = if (tag == .dbg_var_ptr) .dbg_var_val else tag, .data = .{ .pl_op = .{
        .operand = try f.pt.undefRef(if (tag == .dbg_var_ptr) ty.childType(f.zcu) else ty),
        .payload = payload,
    } } });
    return true;
}

fn replaceTryPtr(f: *Forward, c: *Copier, inst: Air.Inst.Index) Copier.CopyError!bool {
    const try_ptr = f.air.unwrapTryPtr(inst);
    const local = f.rootOf(try_ptr.error_union_ptr) orelse return false;
    if (!local.canForward()) return false;
    const value = try f.valueAt(c, local, try_ptr.error_union_ptr);
    const is_cold = f.air.instructions.items(.tag)[@backingInt(inst)] == .try_ptr_cold;
    const index = try c.reserve(inst, if (is_cold) .try_cold else .@"try");
    const payload = try c.copyBlockBody(try_ptr.else_body, &.{});
    c.instructions.items(.data)[@backingInt(index)] = .{ .pl_op = .{ .operand = value, .payload = payload } };
    return true;
}

fn isField(f: *const Forward, inst: Air.Inst.Index) bool {
    return switch (f.air.instructions.items(.tag)[@backingInt(inst)]) {
        .struct_field_ptr,
        .struct_field_ptr_index_0,
        .struct_field_ptr_index_1,
        .struct_field_ptr_index_2,
        .struct_field_ptr_index_3,
        => true,
        else => false,
    };
}

/// The value of what `ptr` points to in `local`.
fn valueAt(f: *Forward, c: *Copier, local: *const Local, ptr: Air.Inst.Ref) Copier.CopyError!Air.Inst.Ref {
    if (f.isField(ptr.toIndex().?) and f.isPlace(ptr, local)) return c.ref(ptr);
    return f.readAt(c, local, ptr);
}

/// Adds the instructions that read what `ptr` points to from the value of `local`.
fn readAt(f: *Forward, c: *Copier, local: *const Local, ptr: Air.Inst.Ref) Copier.CopyError!Air.Inst.Ref {
    const inst = ptr.toIndex().?;
    const tag = f.air.instructions.items(.tag)[@backingInt(inst)];
    const data = f.air.instructions.items(.data)[@backingInt(inst)];
    switch (tag) {
        .alloc => return c.ref(local.value),
        .ptr_cast => return f.valueAt(c, local, data.ty_op.operand),
        // The payload, see `replaceTryPtr`.
        .try_ptr, .try_ptr_cold => return c.ref(ptr),
        .struct_field_ptr => {
            const field = f.air.extraData(Air.StructField, data.ty_pl.payload).data;
            return f.fieldAt(c, local, field.struct_operand, field.field_index, data.ty_pl.ty.childType(f.zcu));
        },
        .struct_field_ptr_index_0,
        .struct_field_ptr_index_1,
        .struct_field_ptr_index_2,
        .struct_field_ptr_index_3,
        => return f.fieldAt(c, local, data.ty_op.operand, switch (tag) {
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

/// The value of the field `index` of what `ptr` points to.
fn fieldAt(f: *Forward, c: *Copier, local: *const Local, ptr: Air.Inst.Ref, index: u32, ty: Type) Copier.CopyError!Air.Inst.Ref {
    if (f.isLocal(ptr)) if (f.splitLoadOf(local.value)) |load| return f.partValue(load, index).*;
    const operand = try f.valueAt(c, local, ptr);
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
