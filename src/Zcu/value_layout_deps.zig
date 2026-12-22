//! Finds the container types whose *layout* decides which bytes a comptime-known value lowers to.
//!
//! An interned value names struct fields and union fields by index, not by offset. So its index can
//! stay the same while an incremental update changes its bytes: `&global.field` when a field before
//! it grows, or a constant array of structs when the alignment of a field changes. Units which use
//! such a value must declare dependencies on these layouts, because the value itself never compares
//! as changed; and the linker must not reuse the bytes it emitted in an earlier update.

/// Calls `visitor.container(ty)` for every struct, union and enum type found, possibly repeatedly.
/// Types nested in a container are not visited, because its layout already depends on theirs.
/// `val` may be a type, in which case only the comptime-known fields of tuple types matter.
pub fn visit(ip: *const InternPool, val: InternPool.Index, visitor: anytype) @TypeOf(visitor).Error!void {
    if (val == .none) return;
    switch (ip.indexToKey(val)) {
        // Types
        .array_type => |array| try visit(ip, array.child, visitor),
        .opt_type => |child| try visit(ip, child, visitor),
        .error_union_type => |eu| try visit(ip, eu.payload_type, visitor),
        .ptr_type => |ptr| try visit(ip, ptr.child, visitor),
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
                for (aggregate.storage.values()) |elem| {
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
        .ptr => |ptr| switch (ptr.base_addr) {
            .int, .comptime_alloc, .comptime_field => {},
            // A pointer to something with no runtime bits is a constant.
            .nav => |nav| if (ip.getNav(nav).resolved) |r| try visitType(ip, r.type, visitor),
            .uav => |uav| {
                try visitType(ip, ip.typeOf(uav.val), visitor);
                try visit(ip, uav.val, visitor);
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

/// Visits the containers which decide the size and alignment of `ty`.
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
        else => {},
    }
}

/// Whether the bytes of `val` can differ between two incremental updates.
pub fn dependsOnLayout(ip: *const InternPool, val: InternPool.Index) bool {
    const Find = struct {
        pub const Error = error{Found};
        pub fn container(_: @This(), _: InternPool.Index) Error!void {
            return error.Found;
        }
    };
    visit(ip, val, Find{}) catch return true;
    return false;
}

/// Whether `val`, interned in an earlier update, does not fit its type anymore, for example because
/// a struct has another number of fields now. Only units and constants which nothing references
/// anymore can have such values. Asserts that the layouts found by `visit` are up to date.
pub fn isStale(ip: *const InternPool, val: InternPool.Index) bool {
    return switch (ip.indexToKey(val)) {
        .slice => |slice| isStale(ip, slice.ptr),
        .opt => |opt| opt.val != .none and isStale(ip, opt.val),
        .error_union => |eu| switch (eu.val) {
            .err_name => false,
            .payload => |payload| isStale(ip, payload),
        },
        .enum_tag => |enum_tag| {
            const loaded_enum = ip.loadEnumType(enum_tag.ty);
            if (ip.typeOf(enum_tag.int) != loaded_enum.int_tag_type) return true;
            return !loaded_enum.nonexhaustive and loaded_enum.tagValueIndex(ip, enum_tag.int) == null;
        },
        .un => |un| {
            if (un.tag == .none) return isStale(ip, un.val);
            const loaded_union = ip.loadUnionType(un.ty);
            if (ip.typeOf(un.tag) != loaded_union.enum_tag_type or isStale(ip, un.tag)) return true;
            const field_index = ip.loadEnumType(loaded_union.enum_tag_type)
                .tagValueIndex(ip, ip.indexToKey(un.tag).enum_tag.int) orelse return true;
            const field_types = loaded_union.field_types.get(ip);
            return field_index >= field_types.len or
                ip.typeOf(un.val) != field_types[field_index] or
                isStale(ip, un.val);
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
            for (elems) |elem| if (isStale(ip, elem)) return true;
            return false;
        },
        .ptr => |ptr| switch (ptr.base_addr) {
            .nav, .int, .comptime_alloc, .comptime_field => false,
            .uav => |uav| isStale(ip, uav.val),
            .eu_payload, .opt_payload => |base| isStale(ip, base),
            .arr_elem => |elem| isStale(ip, elem.base),
            .field => |field| {
                const fields_len = switch (ip.indexToKey(ip.typeOf(field.base))) {
                    .ptr_type => |base_ptr| switch (ip.indexToKey(base_ptr.child)) {
                        .struct_type => ip.loadStructType(base_ptr.child).field_types.len,
                        .union_type => ip.loadUnionType(base_ptr.child).field_types.len,
                        else => std.math.maxInt(u32),
                    },
                    else => std.math.maxInt(u32),
                };
                return field.index >= fields_len or isStale(ip, field.base);
            },
        },
        else => false,
    };
}

/// Remembers the result of `visit` during one update, because large tables are used all over a program.
pub const Cache = struct {
    generation: u32,
    /// Has the start and length of a part of `containers`.
    values: std.array_hash_map.Auto(InternPool.Index, struct { u32, u32 }),
    containers: std.ArrayList(InternPool.Index),
    /// The containers of the value being visited.
    seen: std.array_hash_map.Auto(InternPool.Index, void),

    pub const empty: Cache = .{ .generation = 0, .values = .empty, .containers = .empty, .seen = .empty };

    pub fn deinit(cache: *Cache, gpa: Allocator) void {
        cache.values.deinit(gpa);
        cache.containers.deinit(gpa);
        cache.seen.deinit(gpa);
        cache.* = undefined;
    }

    pub const Range = struct { start: u32, len: u32 };

    /// The result indexes `containers.items`, which grows when this is called again.
    pub fn get(cache: *Cache, gpa: Allocator, ip: *const InternPool, generation: u32, val: InternPool.Index) Allocator.Error!Range {
        if (cache.generation != generation) {
            cache.values.clearRetainingCapacity();
            cache.containers.clearRetainingCapacity();
            cache.generation = generation;
        }
        if (cache.values.get(val)) |range| return .{ .start = range[0], .len = range[1] };

        const Collect = struct {
            cache: *Cache,
            gpa: Allocator,
            pub const Error = Allocator.Error;
            pub fn container(collect: @This(), ty: InternPool.Index) Error!void {
                try collect.cache.seen.put(collect.gpa, ty, {});
            }
        };
        cache.seen.clearRetainingCapacity();
        try visit(ip, val, Collect{ .cache = cache, .gpa = gpa });

        const start: u32 = @intCast(cache.containers.items.len);
        const len: u32 = @intCast(cache.seen.count());
        try cache.containers.appendSlice(gpa, cache.seen.keys());
        try cache.values.put(gpa, val, .{ start, len });
        return .{ .start = start, .len = len };
    }
};

const std = @import("std");
const Allocator = std.mem.Allocator;

const InternPool = @import("../InternPool.zig");
