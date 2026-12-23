//! Finds the container types whose *layout* decides which bytes a comptime-known value lowers to.
//!
//! An interned value names struct fields and union fields by index, not by offset. So its index can
//! stay the same while an incremental update changes its bytes: `&global.field` when a field before
//! it grows, or a constant array of structs when the alignment of a field changes. Units which use
//! such a value must declare dependencies on these layouts, because the value itself never compares
//! as changed; and the linker must not reuse the bytes it emitted in an earlier update.

/// Calls `visitor.container(ty)` for every struct, union and enum type found, possibly repeatedly, and
/// `visitor.pointee(val)` for every anonymous constant which `val` points to. The visitor decides
/// whether to visit that one too: constants can share the ones they point to, so a walk which does not
/// remember them can take exponential time.
/// Types nested in a container are not visited, because its layout already depends on theirs.
/// `val` may be a type, in which case only the values in it matter: comptime-known fields of tuple
/// types and sentinels.
/// If the visitor declares `only_lowered`, comptime-known fields of tuple values are skipped.
pub fn visit(ip: *const InternPool, val: InternPool.Index, visitor: anytype) @TypeOf(visitor).Error!void {
    if (val == .none) return;
    switch (ip.indexToKey(val)) {
        // Types
        .array_type => |array| {
            try visit(ip, array.child, visitor);
            try visit(ip, array.sentinel, visitor);
        },
        .opt_type => |child| try visit(ip, child, visitor),
        .error_union_type => |eu| try visit(ip, eu.payload_type, visitor),
        .ptr_type => |ptr| {
            try visit(ip, ptr.child, visitor);
            try visit(ip, ptr.sentinel, visitor);
        },
        .func_type => |func| {
            for (func.param_types.get(ip)) |param_ty| try visit(ip, param_ty, visitor);
            try visit(ip, func.return_type, visitor);
        },
        .tuple_type => |tuple| {
            for (tuple.types.get(ip)) |field_ty| try visit(ip, field_ty, visitor);
            for (tuple.values.get(ip)) |field_val| try visit(ip, field_val, visitor);
        },

        // Values
        .undef => |ty| try visitType(ip, ty, visitor),
        .slice => |slice| try visit(ip, slice.ptr, visitor),
        .opt => |opt| {
            try visitType(ip, opt.ty, visitor);
            try visit(ip, opt.val, visitor);
        },
        .error_union => |eu| {
            try visitType(ip, eu.ty, visitor);
            switch (eu.val) {
                .err_name => {},
                .payload => |payload| try visit(ip, payload, visitor),
            }
        },
        .enum_tag => |enum_tag| try visitor.container(enum_tag.ty),
        .bitpack => |bitpack| try visitor.container(bitpack.ty),
        .un => |un| {
            try visitType(ip, un.ty, visitor);
            try visit(ip, un.val, visitor);
        },
        .aggregate => |aggregate| switch (aggregate.storage) {
            .bytes => {},
            .elems, .repeated_elem => {
                try visitType(ip, aggregate.ty, visitor);
                switch (ip.indexToKey(aggregate.ty)) {
                    .array_type => |array| try visit(ip, array.sentinel, visitor),
                    else => {},
                }
                for (aggregate.storage.values(), 0..) |elem, i| {
                    if (@hasDecl(@TypeOf(visitor), "only_lowered")) switch (ip.indexToKey(aggregate.ty)) {
                        .tuple_type => |tuple| if (aggregate.storage == .elems and tuple.values.get(ip)[i] != .none) continue,
                        else => {},
                    };
                    // Usually, all elements of an array are integers or floats.
                    switch (ip.indexToKey(elem)) {
                        .int, .float => switch (ip.indexToKey(aggregate.ty)) {
                            .array_type, .vector_type => break,
                            else => {},
                        },
                        else => try visit(ip, elem, visitor),
                    }
                }
            },
        },
        .func => |func| try visitType(ip, func.ty, visitor),
        .@"extern" => |@"extern"| try visitType(ip, @"extern".ty, visitor),
        .ptr => |ptr| switch (ptr.base_addr) {
            .int, .comptime_alloc, .comptime_field => {},
            // A pointer to something with no runtime bits is a constant.
            .nav => |nav| if (ip.getNav(nav).resolved) |r| try visitType(ip, r.type, visitor),
            .uav => |uav| {
                try visitType(ip, ip.typeOf(uav.val), visitor);
                try visitor.pointee(uav.val);
            },
            .eu_payload, .opt_payload => |base| try visitBase(ip, base, visitor),
            .arr_elem, .field => |base| try visitBase(ip, base.base, visitor),
        },

        else => {},
    }
}

fn visitBase(ip: *const InternPool, base: InternPool.Index, visitor: anytype) @TypeOf(visitor).Error!void {
    switch (ip.indexToKey(ip.typeOf(base))) {
        .ptr_type => |ptr| try visitType(ip, ptr.child, visitor),
        else => {},
    }
    try visit(ip, base, visitor);
}

/// Visits the containers which decide the size and alignment of `ty`, or whether a function of this
/// type exists at runtime.
fn visitType(ip: *const InternPool, ty: InternPool.Index, visitor: anytype) @TypeOf(visitor).Error!void {
    switch (ip.indexToKey(ty)) {
        .struct_type, .union_type, .enum_type => try visitor.container(ty),
        .array_type => |array| try visitType(ip, array.child, visitor),
        .vector_type => |vector| try visitType(ip, vector.child, visitor),
        .opt_type => |child| try visitType(ip, child, visitor),
        .error_union_type => |eu| try visitType(ip, eu.payload_type, visitor),
        .tuple_type => |tuple| for (tuple.types.get(ip)) |field_ty| {
            try visitType(ip, field_ty, visitor);
        },
        .func_type => |func| {
            for (func.param_types.get(ip)) |param_ty| try visitType(ip, param_ty, visitor);
            try visitType(ip, func.return_type, visitor);
        },
        else => {},
    }
}

/// The updates in which existing layouts changed, for the linker. It runs in parallel to the analysis,
/// but uses a constant only after the layouts in it are up to date.
pub const Changes = struct {
    mutex: std.Io.Mutex,
    /// The last `Zcu.generation` in which the layout was analyzed again.
    generations: std.array_hash_map.Auto(InternPool.Index, u32),
    latest: u32,

    pub const empty: Changes = .{ .mutex = .init, .generations = .empty, .latest = 0 };

    pub fn deinit(changes: *Changes, gpa: Allocator) void {
        changes.generations.deinit(gpa);
        changes.* = undefined;
    }

    pub fn add(changes: *Changes, gpa: Allocator, io: std.Io, ty: InternPool.Index, generation: u32) Allocator.Error!void {
        changes.mutex.lockUncancelable(io);
        defer changes.mutex.unlock(io);
        try changes.generations.put(gpa, ty, generation);
        changes.latest = generation;
    }

    /// Whether the bytes of `val`, or of a constant it points to, may have changed after they were
    /// generated in the update `generation`.
    pub fn affect(changes: *Changes, io: std.Io, ip: *const InternPool, val: InternPool.Index, generation: u32) bool {
        changes.mutex.lockUncancelable(io);
        defer changes.mutex.unlock(io);
        if (changes.latest < generation or changes.generations.count() == 0) return false;
        var remaining_pointees: u32 = 1000;
        visit(ip, val, Find{
            .ip = ip,
            .changes = changes,
            .generation = generation,
            .remaining_pointees = &remaining_pointees,
        }) catch return true;
        return false;
    }

    const Find = struct {
        ip: *const InternPool,
        changes: *const Changes,
        generation: u32,
        remaining_pointees: *u32,

        pub const Error = error{Found};
        pub fn container(find: Find, ty: InternPool.Index) Error!void {
            const changed = find.changes.generations.get(ty) orelse return;
            if (changed >= find.generation) return error.Found;
        }
        pub fn pointee(find: Find, val: InternPool.Index) Error!void {
            // Generating the constant again is better than visiting a huge or shared one for long.
            if (find.remaining_pointees.* == 0) return error.Found;
            find.remaining_pointees.* -= 1;
            try visit(find.ip, val, find);
        }
    };
};

pub const Set = std.array_hash_map.Auto(InternPool.Index, void);

/// Whether `val`, interned in an earlier update, does not fit its type anymore, for example because
/// a struct has another number of fields now. Only units and constants which nothing references
/// anymore can have such values. Asserts that the layouts of the containers in `val` are up to date.
/// `fresh` remembers constants which are not stale. It is valid for one update.
pub fn isStale(gpa: Allocator, ip: *const InternPool, fresh: *Set, val: InternPool.Index) Allocator.Error!bool {
    return switch (ip.indexToKey(val)) {
        .slice => |slice| try isStale(gpa, ip, fresh, slice.ptr),
        .opt => |opt| opt.val != .none and try isStale(gpa, ip, fresh, opt.val),
        .error_union => |eu| switch (eu.val) {
            .err_name => false,
            .payload => |payload| try isStale(gpa, ip, fresh, payload),
        },
        .enum_tag => |enum_tag| {
            const loaded_enum = ip.loadEnumType(enum_tag.ty);
            if (ip.typeOf(enum_tag.int) != loaded_enum.int_tag_type) return true;
            return !loaded_enum.nonexhaustive and loaded_enum.tagValueIndex(ip, enum_tag.int) == null;
        },
        .un => |un| {
            if (un.tag == .none) return try isStale(gpa, ip, fresh, un.val);
            const loaded_union = ip.loadUnionType(un.ty);
            if (ip.typeOf(un.tag) != loaded_union.enum_tag_type or try isStale(gpa, ip, fresh, un.tag)) return true;
            const field_index = ip.loadEnumType(loaded_union.enum_tag_type)
                .tagValueIndex(ip, ip.indexToKey(un.tag).enum_tag.int) orelse return true;
            const field_types = loaded_union.field_types.get(ip);
            return field_index >= field_types.len or
                ip.typeOf(un.val) != field_types[field_index] or
                try isStale(gpa, ip, fresh, un.val);
        },
        .aggregate => |aggregate| {
            if (aggregate.storage == .bytes) return false;
            const elems = aggregate.storage.values();
            switch (ip.indexToKey(aggregate.ty)) {
                .struct_type => {
                    const field_types = ip.loadStructType(aggregate.ty).field_types.get(ip);
                    if (aggregate.storage == .elems and elems.len != field_types.len) return true;
                    for (field_types, 0..) |field_ty, i| {
                        if (ip.typeOf(elems[@min(i, elems.len - 1)]) != field_ty) return true;
                    }
                },
                .array_type, .vector_type => if (elems.len > 0) switch (ip.indexToKey(elems[0])) {
                    .int, .float => return false,
                    else => {},
                },
                else => {},
            }
            for (elems) |elem| if (try isStale(gpa, ip, fresh, elem)) return true;
            return false;
        },
        .ptr => |ptr| switch (ptr.base_addr) {
            .nav, .int, .comptime_alloc, .comptime_field => false,
            .uav => |uav| {
                if (fresh.contains(uav.val)) return false;
                if (try isStale(gpa, ip, fresh, uav.val)) return true;
                try fresh.put(gpa, uav.val, {});
                return false;
            },
            .eu_payload, .opt_payload => |base| try isStale(gpa, ip, fresh, base),
            .arr_elem => |elem| try isStale(gpa, ip, fresh, elem.base),
            .field => |field| {
                const fields_len = switch (ip.indexToKey(ip.typeOf(field.base))) {
                    .ptr_type => |base_ptr| switch (ip.indexToKey(base_ptr.child)) {
                        .struct_type => ip.loadStructType(base_ptr.child).field_types.len,
                        .union_type => ip.loadUnionType(base_ptr.child).field_types.len,
                        else => std.math.maxInt(u32),
                    },
                    else => std.math.maxInt(u32),
                };
                return field.index >= fields_len or try isStale(gpa, ip, fresh, field.base);
            },
        },
        else => false,
    };
}

/// Remembers the results during one update, because large tables are used all over a program.
pub const Cache = struct {
    generation: u32,
    /// Has the start and length of a part of `containers`.
    values: std.array_hash_map.Auto(InternPool.Index, Range),
    containers: std.ArrayList(InternPool.Index),
    /// See `isStale`.
    fresh: Set,

    pub const empty: Cache = .{ .generation = 0, .values = .empty, .containers = .empty, .fresh = .empty };

    pub fn deinit(cache: *Cache, gpa: Allocator) void {
        cache.values.deinit(gpa);
        cache.containers.deinit(gpa);
        cache.fresh.deinit(gpa);
        cache.* = undefined;
    }

    pub const Range = struct { start: u32, len: u32 };

    /// Returns the containers which `visit` finds in `val` and in all constants it points to.
    /// The result indexes `containers.items`, which grows when this is called again.
    pub fn get(cache: *Cache, gpa: Allocator, ip: *const InternPool, generation: u32, val: InternPool.Index) Allocator.Error!Range {
        if (cache.generation != generation) {
            cache.values.clearRetainingCapacity();
            cache.containers.clearRetainingCapacity();
            cache.fresh.clearRetainingCapacity();
            cache.generation = generation;
        }
        return cache.getInner(gpa, ip, val);
    }

    fn getInner(cache: *Cache, gpa: Allocator, ip: *const InternPool, val: InternPool.Index) Allocator.Error!Range {
        if (cache.values.get(val)) |range| return range;

        var found: Set = .empty;
        defer found.deinit(gpa);
        const collect: Collect = .{ .cache = cache, .gpa = gpa, .ip = ip, .found = &found };
        try visit(ip, val, collect);
        // Values in its type can be used through `val` too.
        const ty = ip.typeOf(val);
        if (ty != .type_type) try visit(ip, ty, collect);

        const range: Range = .{
            .start = @intCast(cache.containers.items.len),
            .len = @intCast(found.count()),
        };
        try cache.containers.appendSlice(gpa, found.keys());
        try cache.values.put(gpa, val, range);
        return range;
    }

    const Collect = struct {
        cache: *Cache,
        gpa: Allocator,
        ip: *const InternPool,
        found: *Set,

        pub const Error = Allocator.Error;
        pub fn container(collect: Collect, ty: InternPool.Index) Error!void {
            try collect.found.put(collect.gpa, ty, {});
        }
        pub fn pointee(collect: Collect, val: InternPool.Index) Error!void {
            const range = try collect.cache.getInner(collect.gpa, collect.ip, val);
            for (collect.cache.containers.items[range.start..][0..range.len]) |ty| {
                try collect.found.put(collect.gpa, ty, {});
            }
        }
    };
};

const std = @import("std");
const Allocator = std.mem.Allocator;

const InternPool = @import("../InternPool.zig");
