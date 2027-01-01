/// Helper type for debug information implementations (such as `link.Dwarf`) to help them emit
/// information about comptime-known values (constants), including types.
///
/// Every constant with associated debug information is assigned an `Index` by calling `get`. The
/// pool will track which container types do and do not have a resolved layout, as well as which
/// constants in the pool depend on which types, and call into the implementation to emit debug
/// information for a constant only when all information is available.
///
/// Indices into the pool are dense, and constants are never removed from the pool, so the debug
/// info implementation can store information for each one with a simple `ArrayList`.
///
/// To use `ConstPool`, the debug info implementation is required to:
/// * forward `updateContainerType` calls to its `ConstPool`
/// * expose some callback functions---see functions in `User`
/// * ensure that any `get` call is eventually followed by a `flushPending` call
/// * call `flushContainerTypes` after the analysis if it writes debug info during incremental updates
const ConstPool = @This();

values: std.array_hash_map.Auto(InternPool.Index, void),
pending: std.ArrayList(Index),
complete_containers: std.array_hash_map.Auto(InternPool.Index, void),
container_deps: std.array_hash_map.Auto(InternPool.Index, ContainerDepEntry.Index),
container_dep_entries: std.ArrayList(ContainerDepEntry),
/// Updated in this incremental update, or in an earlier one that failed. See `flushContainerTypes`.
changed_containers: std.array_hash_map.Auto(InternPool.Index, void),
/// Functions and types from `markChanged`, also those of files that were not alive since then. See
/// `flushContainerTypes`.
changed_decls: std.array_hash_map.Auto(Index, void),

pub const empty: ConstPool = .{
    .values = .empty,
    .pending = .empty,
    .complete_containers = .empty,
    .container_deps = .empty,
    .container_dep_entries = .empty,
    .changed_containers = .empty,
    .changed_decls = .empty,
};

pub fn deinit(pool: *ConstPool, gpa: Allocator) void {
    pool.values.deinit(gpa);
    pool.pending.deinit(gpa);
    pool.complete_containers.deinit(gpa);
    pool.container_deps.deinit(gpa);
    pool.container_dep_entries.deinit(gpa);
    pool.changed_containers.deinit(gpa);
    pool.changed_decls.deinit(gpa);
}

pub const Index = enum(u32) {
    _,
    pub fn val(i: Index, pool: *const ConstPool) InternPool.Index {
        return pool.values.keys()[@backingInt(i)];
    }
};

pub const User = union(enum) {
    elf: *@import("Dwarf.zig"),
    elf2: *@import("Elf2.zig"),
    macho: *@import("Dwarf.zig"),
    c: *@import("C.zig"),
    llvm: @import("../codegen/llvm.zig").Object.Ptr,

    fn devFeature(tag: @typeInfo(User).@"union".tag_type.?) dev.Feature {
        return switch (tag) {
            .elf => .elf_linker,
            .elf2 => .elf2_linker,
            .macho => .macho_linker,
            .c => .c_linker,
            .llvm => .llvm_backend,
        };
    }

    /// Inform the debug info implementation that the new constant `val` was added to the pool at
    /// the given index (which equals the current pool length) due to a `get` call. It is guaranteed
    /// that there will eventually be a call to either `updateConst` or `updateConstIncomplete`
    /// following the `addConst` call, to actually populate the constant's debug info.
    fn addConst(
        user: User,
        pt: Zcu.PerThread,
        index: Index,
        val: InternPool.Index,
    ) link.Error!void {
        switch (user) {
            inline else => |impl, tag| {
                dev.check(devFeature(tag));
                return impl.addConst(pt, index, val);
            },
        }
    }

    /// Tell the debug info implementation to emit information for the constant `val`, which is in
    /// the pool at the given index. `val` is "complete", which means:
    /// * If it is a type, its layout is known.
    /// * Otherwise, the layout of its type is known.
    fn updateConst(
        user: User,
        pt: Zcu.PerThread,
        index: Index,
        val: InternPool.Index,
    ) link.Error!void {
        switch (user) {
            inline else => |impl, tag| {
                dev.check(devFeature(tag));
                return impl.updateConst(pt, index, val);
            },
        }
    }

    /// Tell the debug info implementation to emit information for the constant `val`, which is in
    /// the pool at the given index. `val` is "incomplete", meaning the implementation cannot emit
    /// full information for it (for instance, perhaps it is a struct type which was never actually
    /// initialized so never had its layout resolved). Instead, the implementation must emit some
    /// form of placeholder entry representing an incomplete/unknown constant.
    fn updateConstIncomplete(
        user: User,
        pt: Zcu.PerThread,
        index: Index,
        val: InternPool.Index,
    ) link.Error!void {
        switch (user) {
            inline else => |impl, tag| {
                dev.check(devFeature(tag));
                return impl.updateConstIncomplete(pt, index, val);
            },
        }
    }
};

const ContainerDepEntry = extern struct {
    next: ContainerDepEntry.Index.Optional,
    depender: ConstPool.Index,
    const Index = enum(u32) {
        _,
        const Optional = enum(u32) {
            none = std.math.maxInt(u32),
            _,
            fn unwrap(o: Optional) ?ContainerDepEntry.Index {
                return switch (o) {
                    .none => null,
                    else => @fromBackingInt(@intCast(@backingInt(o))),
                };
            }
        };
        fn toOptional(i: ContainerDepEntry.Index) Optional {
            return @fromBackingInt(@intCast(@backingInt(i)));
        }
        fn ptr(i: ContainerDepEntry.Index, pool: *ConstPool) *ContainerDepEntry {
            return &pool.container_dep_entries.items[@backingInt(i)];
        }
    };
};

/// Calls to `link.File.updateContainerType` must be forwarded to this function so that the debug
/// constant pool has up-to-date information about the resolution status of types.
pub fn updateContainerType(
    pool: *ConstPool,
    pt: Zcu.PerThread,
    user: User,
    container_ty: InternPool.Index,
    success: bool,
) link.Error!void {
    if (success) {
        const gpa = pt.zcu.comp.gpa;
        try pool.complete_containers.put(gpa, container_ty, {});
    } else {
        _ = pool.complete_containers.swapRemove(container_ty);
    }
    switch (user) {
        .elf, .elf2, .macho => if (pt.zcu.generation > 0) {
            // A constant can contain other types which change in this update too. Their analysis may be
            // running right now, so wait until it is done.
            return pool.changed_containers.put(pt.zcu.comp.gpa, container_ty, {});
        },
        .c, .llvm => {},
    }
    var opt_dep = pool.container_deps.get(container_ty);
    while (opt_dep) |dep| : (opt_dep = dep.ptr(pool).next.unwrap()) {
        try pool.update(pt, user, dep.ptr(pool).depender);
    }
}

/// Emits the information for constants whose types or declarations have changed in an incremental
/// update. Call this after all types were analyzed.
pub fn flushContainerTypes(pool: *ConstPool, pt: Zcu.PerThread, user: User) link.Error!void {
    if (pool.changed_containers.count() + pool.changed_decls.count() == 0) return;
    const gpa = pt.zcu.comp.gpa;
    var outdated = try pool.changed_decls.clone(gpa);
    defer outdated.deinit(gpa);
    for (pool.changed_containers.keys()) |container_ty| {
        var opt_dep = pool.container_deps.get(container_ty);
        while (opt_dep) |dep| : (opt_dep = dep.ptr(pool).next.unwrap()) {
            try outdated.put(gpa, dep.ptr(pool).depender, {});
        }
    }
    var waiting: std.array_hash_map.Auto(Index, void) = .empty;
    defer waiting.deinit(gpa);
    for (outdated.keys()) |index| {
        const val = index.val(pool);
        const state: DeclState = switch (user) {
            .elf2 => .init(pt.zcu, val),
            // `Dwarf.zig` has the same problem, but there, more changes of an entry can break other ones.
            .elf, .macho => .current,
            .c, .llvm => .current, // one place for each constant
        };
        switch (state) {
            .current => try pool.update(pt, user, index),
            .lost => try user.updateConstIncomplete(pt, index, val),
            .replaced => {},
            .file_not_alive => try waiting.put(gpa, index, {}),
        }
    }
    try pool.flushPending(pt, user);
    pool.changed_containers.clearRetainingCapacity();
    std.mem.swap(@TypeOf(waiting), &pool.changed_decls, &waiting);
}

/// Functions and named types have their information in the place of their declaration. What changed in an
/// update that failed can be different or gone in the one that writes it.
const DeclState = enum {
    current,
    /// The source does not have the type any more, but nothing else uses its place.
    lost,
    /// The place has other information now, or the information there stays right.
    replaced,
    /// If the file becomes alive again, it can be as it is now. Then nothing in it is analyzed again.
    file_not_alive,

    fn init(zcu: *const Zcu, val: InternPool.Index) DeclState {
        const ip = &zcu.intern_pool;
        switch (ip.indexToKey(val)) {
            .func => |func| {
                // The source has the parameters of the generic function.
                const decl_func = switch (func.generic_owner) {
                    .none => val,
                    else => |generic_owner| generic_owner,
                };
                const nav_index = zcu.funcInfo(decl_func).owner_nav;
                const nav = ip.getNav(nav_index);
                const inst = nav.srcInst(ip);
                if (!zcu.alive_files.contains(inst.resolveFile(ip))) return .file_not_alive;
                if (inst.resolve(ip) == null or func.zir_body_inst.resolve(ip) == null) return .replaced;
                const resolved = nav.resolved orelse return .replaced;
                if (resolved.value != decl_func) return .replaced;
                // If the analysis failed, the value is from before, and the source has something else.
                const unit: InternPool.AnalUnit = .wrap(.{ .nav_val = nav_index });
                if (zcu.failed_analysis.contains(unit) or zcu.transitive_failed_analysis.contains(unit))
                    return .replaced;
                return .current;
            },
            .struct_type, .union_type, .enum_type, .opaque_type => {
                const inst = Type.fromInterned(val).typeDeclInstAllowGeneratedTag(zcu).?;
                if (!zcu.alive_files.contains(inst.resolveFile(ip))) return .file_not_alive;
                if (isReplaced(ip, val)) return .replaced;
                return if (inst.resolve(ip) == null) .lost else .current;
            },
            else => return .current,
        }
    }

    /// If a type changes, for example the number of its fields, it becomes a new type, which is named after
    /// the same declaration.
    fn isReplaced(ip: *const InternPool, ty: InternPool.Index) bool {
        const name_nav = switch (ip.indexToKey(ty)) {
            .struct_type => ip.loadStructType(ty).name_nav,
            .union_type => ip.loadUnionType(ty).name_nav,
            .enum_type => ip.loadEnumType(ty).name_nav,
            .opaque_type => ip.loadOpaqueType(ty).name_nav,
            else => unreachable,
        }.unwrap() orelse return false;
        const resolved = ip.getNav(name_nav).resolved orelse return false;
        if (resolved.value == .none or declaredType(ip, resolved.value) == ty) return false;
        return switch (ip.indexToKey(resolved.value)) {
            .func => |func| func.owner_nav != name_nav, // a function has its own place
            else => true,
        };
    }
};

/// Returns what `const T = ...` declares if its value is `val`, without the optionals and error unions around
/// it: `const T: ?type = struct {}` also names the struct.
pub fn declaredType(ip: *const InternPool, val: InternPool.Index) InternPool.Index {
    var inner = val;
    while (inner != .none) inner = switch (ip.indexToKey(inner)) {
        .opt => |opt| opt.val,
        .error_union => |error_union| switch (error_union.val) {
            .err_name => .none,
            .payload => |payload| payload,
        },
        else => return inner,
    };
    return .none;
}

/// After this is called, there may be a constant for which debug information (complete or not) has
/// not yet been emitted, so the user must call `flushPending` at some point after this call.
pub fn get(pool: *ConstPool, pt: Zcu.PerThread, user: User, val: InternPool.Index) link.Error!ConstPool.Index {
    const zcu = pt.zcu;
    const ip = &zcu.intern_pool;
    const gpa = zcu.comp.gpa;
    const gop = try pool.values.getOrPut(gpa, val);
    const index: ConstPool.Index = @fromBackingInt(@intCast(gop.index));
    if (!gop.found_existing) {
        const ty: Type = switch (ip.typeOf(val)) {
            .type_type => if (ip.isUndef(val)) .type else .fromInterned(val),
            else => |ty| .fromInterned(ty),
        };
        try pool.registerTypeDeps(index, ty, zcu);
        try pool.pending.append(gpa, index);
        try user.addConst(pt, index, val);
    }
    return index;
}
/// Emits the information of a function or a type again in `flushContainerTypes`, if the pool has it. Call this
/// when the declaration that it belongs to was analyzed: its information is in the place of the declaration,
/// so it may be out of date, or that of something else which the declaration had in an earlier update.
pub fn markChanged(pool: *ConstPool, pt: Zcu.PerThread, val: InternPool.Index) Allocator.Error!void {
    if (pt.zcu.generation == 0) return;
    const index = pool.getIfExists(val) orelse return;
    try pool.changed_decls.put(pt.zcu.comp.gpa, index, {});
}
pub fn getIfExists(pool: *ConstPool, val: InternPool.Index) ?ConstPool.Index {
    return @fromBackingInt(@intCast(pool.values.getIndex(val) orelse return null));
}
pub fn flushPending(pool: *ConstPool, pt: Zcu.PerThread, user: User) link.Error!void {
    while (pool.pending.pop()) |pending_ty| {
        try pool.update(pt, user, pending_ty);
    }
}

fn update(pool: *ConstPool, pt: Zcu.PerThread, user: User, index: ConstPool.Index) link.Error!void {
    const zcu = pt.zcu;
    const ip = &zcu.intern_pool;
    const val = index.val(pool);
    const ty: Type = switch (ip.typeOf(val)) {
        .type_type => if (ip.isUndef(val)) .type else .fromInterned(val),
        else => |ty| .fromInterned(ty),
    };
    if (pool.checkType(ty, zcu)) {
        try user.updateConst(pt, index, val);
    } else {
        try user.updateConstIncomplete(pt, index, val);
    }
}
fn checkType(pool: *const ConstPool, ty: Type, zcu: *const Zcu) bool {
    if (ty.isGenericPoison()) return true;
    return switch (ty.zigTypeTag(zcu)) {
        .type,
        .void,
        .bool,
        .noreturn,
        .int,
        .float,
        .pointer,
        .comptime_float,
        .comptime_int,
        .undefined,
        .null,
        .error_set,
        .@"opaque",
        .spirv,
        .frame,
        .@"anyframe",
        .enum_literal,
        => true,

        .array, .vector => pool.checkType(ty.childType(zcu), zcu),
        .optional => pool.checkType(ty.optionalChild(zcu), zcu),
        .error_union => pool.checkType(ty.errorUnionPayload(zcu), zcu),
        .@"fn" => {
            const ip = &zcu.intern_pool;
            const func = ip.indexToKey(ty.toIntern()).func_type;
            for (func.param_types.get(ip)) |param_ty_ip| {
                if (!pool.checkType(.fromInterned(param_ty_ip), zcu)) return false;
            }
            return pool.checkType(.fromInterned(func.return_type), zcu);
        },
        .@"struct" => if (ty.isTuple(zcu)) {
            for (0..ty.structFieldCount(zcu)) |field_index| {
                if (!pool.checkType(ty.fieldType(field_index, zcu), zcu)) return false;
            }
            return true;
        } else {
            return pool.complete_containers.contains(ty.toIntern());
        },
        .@"union", .@"enum" => {
            return pool.complete_containers.contains(ty.toIntern());
        },
    };
}
fn registerTypeDeps(pool: *ConstPool, root: Index, ty: Type, zcu: *const Zcu) Allocator.Error!void {
    if (ty.isGenericPoison()) return;
    switch (ty.zigTypeTag(zcu)) {
        .type,
        .void,
        .bool,
        .noreturn,
        .int,
        .float,
        .pointer,
        .comptime_float,
        .comptime_int,
        .undefined,
        .null,
        .error_set,
        .@"opaque",
        .spirv,
        .frame,
        .@"anyframe",
        .enum_literal,
        => {},

        .array, .vector => try pool.registerTypeDeps(root, ty.childType(zcu), zcu),
        .optional => try pool.registerTypeDeps(root, ty.optionalChild(zcu), zcu),
        .error_union => try pool.registerTypeDeps(root, ty.errorUnionPayload(zcu), zcu),
        .@"fn" => {
            const ip = &zcu.intern_pool;
            const func = ip.indexToKey(ty.toIntern()).func_type;
            for (func.param_types.get(ip)) |param_ty_ip| {
                try pool.registerTypeDeps(root, .fromInterned(param_ty_ip), zcu);
            }
            try pool.registerTypeDeps(root, .fromInterned(func.return_type), zcu);
        },
        .@"struct", .@"union", .@"enum" => if (ty.isTuple(zcu)) {
            for (0..ty.structFieldCount(zcu)) |field_index| {
                try pool.registerTypeDeps(root, ty.fieldType(field_index, zcu), zcu);
            }
        } else {
            // `ty` is a container; register the dependency.

            const gpa = zcu.comp.gpa;
            try pool.container_deps.ensureUnusedCapacity(gpa, 1);
            try pool.container_dep_entries.ensureUnusedCapacity(gpa, 1);
            errdefer comptime unreachable;

            const gop = pool.container_deps.getOrPutAssumeCapacity(ty.toIntern());
            const entry: ContainerDepEntry.Index = @fromBackingInt(@intCast(pool.container_dep_entries.items.len));
            pool.container_dep_entries.appendAssumeCapacity(.{
                .next = if (gop.found_existing) gop.value_ptr.toOptional() else .none,
                .depender = root,
            });
            gop.value_ptr.* = entry;
        },
    }
}

const std = @import("std");
const Allocator = std.mem.Allocator;

const dev = @import("../dev.zig");
const InternPool = @import("../InternPool.zig");
const link = @import("../link.zig");
const Type = @import("../Type.zig");
const Zcu = @import("../Zcu.zig");
