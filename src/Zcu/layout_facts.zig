//! Remembers what each function used of the layouts of container types, so that an incremental update
//! which changes a layout only analyzes the functions again for which it makes a difference.
//!
//! A `Fact` is one property of a type together with its value at the time. While a function is analyzed,
//! and while its code is generated and emitted, a `Recorder` is active on that thread. Whatever loads a
//! container type without saying what it needs is recorded as `.all`, see `InternPool.loadStructType`,
//! and so is every dependency which is not a mere access through a pointer. This way, forgetting to
//! record something can only make updates slower, not wrong.
//!
//! Fields are identified by name, because their indices change whenever a field is added before them.
//! Code which goes through all fields depends on their order, so that is recorded as `.all` too.
//!
//! A function can use a type on whose layout it does not depend directly, like the type of a field. Such
//! a type is contained in one that it depends on, whose layout is resolved again too, but later. That is
//! why all facts of a function are looked at whenever one of its dependencies was resolved again.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const InternPool = @import("../InternPool.zig");
const AnalUnit = InternPool.AnalUnit;
const Type = @import("../Type.zig");
const Zcu = @import("../Zcu.zig");
const value_layout_deps = @import("value_layout_deps.zig");

pub const Fact = extern struct {
    ty: InternPool.Index,
    kind: Kind,
    /// `.empty` if `kind` is about the whole type.
    field: InternPool.NullTerminatedString,
    value: u32,

    pub const Kind = enum(u32) {
        /// Anything. The value is the `Zcu.generation`, and is outdated after every change of the layout.
        all,
        /// The other ones are only used for structs which are not packed.
        container_layout,
        size,
        alignment,
        class,
        /// `no_field` if there is no field with this name. AIR uses fields by index, but the generated
        /// code does not, so another index only matters for functions whose AIR is kept.
        field_index,
        field_type,
        field_explicit_alignment,
        field_offset,
        field_is_comptime,
    };

    pub const no_field = std.math.maxInt(u32);

    pub const State = enum { current, other_index, outdated };

    /// Asserts that the layout of the type is up to date.
    fn state(fact: Fact, ip: *const InternPool) State {
        if (fact.kind == .all) return .outdated;
        const s = ip.loadStructTypeUnrecorded(fact.ty);
        if (s.layout == .@"packed") return .outdated;
        const now: u32 = switch (fact.kind) {
            .all => unreachable,
            .container_layout => @backingInt(s.layout),
            .size => s.size,
            .alignment => @backingInt(s.alignment),
            .class => @backingInt(s.class),
            .field_index => {
                const index = s.nameIndex(ip, fact.field) orelse no_field;
                if (index == fact.value) return .current;
                return if (index == no_field or fact.value == no_field) .outdated else .other_index;
            },
            .field_type,
            .field_explicit_alignment,
            .field_offset,
            .field_is_comptime,
            => now: {
                const index = s.nameIndex(ip, fact.field) orelse return .outdated;
                break :now switch (fact.kind) {
                    .field_type => @backingInt(s.field_types.get(ip)[index]),
                    .field_explicit_alignment => @backingInt(s.field_aligns.getOrNone(ip, index)),
                    .field_offset => s.field_offsets.get(ip)[index],
                    .field_is_comptime => @intFromBool(s.field_is_comptime_bits.get(ip, index)),
                    else => unreachable,
                };
            },
        };
        return if (now == fact.value) .current else .outdated;
    }
};

pub const Recorder = struct {
    gpa: Allocator,
    generation: u32,
    facts: std.array_hash_map.Auto(Fact, void) = .empty,
    /// The last facts, because the same ones are often used many times in a row.
    recent: [64]Fact = @splat(.{ .ty = .none, .kind = .all, .field = .empty, .value = 0 }),
    /// Not everything could be recorded.
    incomplete: bool = false,

    fn add(r: *Recorder, fact: Fact) void {
        const hash = (@backingInt(fact.ty) *% 31 +% @backingInt(fact.field)) *% 16 +% @backingInt(fact.kind);
        const recent = &r.recent[(hash *% 0x9E3779B1) >> 26];
        if (std.meta.eql(recent.*, fact)) return;
        recent.* = fact;
        if (fact.kind != .all and r.facts.contains(.{ .ty = fact.ty, .kind = .all, .field = .empty, .value = r.generation })) return;
        r.facts.put(r.gpa, fact, {}) catch {
            r.incomplete = true;
        };
    }

    /// Records what this thread uses until `end`. Another recorder can begin and end in between.
    pub fn begin(r: *Recorder, store: *const Store) ?*Recorder {
        const outer = current;
        current = if (store.enabled) r else null;
        return outer;
    }
    pub fn end(r: *Recorder, outer: ?*Recorder) void {
        assert(current == null or current == r);
        current = outer;
    }
    pub fn deinit(r: *Recorder) void {
        r.facts.deinit(r.gpa);
        r.* = undefined;
    }
};

threadlocal var current: ?*Recorder = null;

/// For the analysis of another unit in the middle of a function.
pub fn pause() ?*Recorder {
    const outer = current;
    current = null;
    return outer;
}
pub fn unpause(outer: ?*Recorder) void {
    assert(current == null);
    current = outer;
}

pub fn note(ty: InternPool.Index, kind: Fact.Kind, value: u32) void {
    if (current) |r| r.add(.{ .ty = ty, .kind = kind, .field = .empty, .value = value });
}
pub fn noteAll(ty: InternPool.Index) void {
    if (current) |r| r.add(.{ .ty = ty, .kind = .all, .field = .empty, .value = r.generation });
}
pub fn noteField(
    ip: *const InternPool,
    ty: InternPool.Index,
    s: *const InternPool.LoadedStructType,
    index: usize,
    kind: Fact.Kind,
    value: u32,
) void {
    const r = current orelse return;
    if (s.layout == .@"packed") return; // see `loadStruct`
    r.add(.{ .ty = ty, .kind = kind, .field = s.field_names.get(ip)[index], .value = value });
}

/// For callers which record on their own what they use. Packed structs are recorded as a whole.
pub fn loadStruct(ip: *const InternPool, ty: InternPool.Index) InternPool.LoadedStructType {
    const s = ip.loadStructTypeUnrecorded(ty);
    if (s.layout == .@"packed") noteAll(ty);
    return s;
}
pub fn structLayout(ip: *const InternPool, ty: InternPool.Index) std.lang.Type.ContainerLayout {
    const s = loadStruct(ip, ty);
    if (s.layout != .@"packed") note(ty, .container_layout, @backingInt(s.layout));
    return s.layout;
}
pub fn fieldIndex(ip: *const InternPool, ty: InternPool.Index, name: InternPool.NullTerminatedString) ?u32 {
    const s = loadStruct(ip, ty);
    const index = s.nameIndex(ip, name);
    if (s.layout != .@"packed") if (current) |r| r.add(.{
        .ty = ty,
        .kind = .field_index,
        .field = name,
        .value = index orelse Fact.no_field,
    });
    return index;
}
pub fn fieldType(ip: *const InternPool, ty: InternPool.Index, s: *const InternPool.LoadedStructType, index: usize) InternPool.Index {
    const field_ty = s.field_types.get(ip)[index];
    noteField(ip, ty, s, index, .field_type, @backingInt(field_ty));
    return field_ty;
}
pub fn fieldExplicitAlignment(ip: *const InternPool, ty: InternPool.Index, s: *const InternPool.LoadedStructType, index: usize) InternPool.Alignment {
    const alignment = s.field_aligns.getOrNone(ip, index);
    noteField(ip, ty, s, index, .field_explicit_alignment, @backingInt(alignment));
    return alignment;
}
pub fn fieldOffset(ip: *const InternPool, ty: InternPool.Index, s: *const InternPool.LoadedStructType, index: usize) u32 {
    const offset = s.field_offsets.get(ip)[index];
    noteField(ip, ty, s, index, .field_offset, offset);
    return offset;
}
pub fn fieldIsComptime(ip: *const InternPool, ty: InternPool.Index, s: *const InternPool.LoadedStructType, index: usize) bool {
    const is_comptime = s.field_is_comptime_bits.get(ip, index);
    noteField(ip, ty, s, index, .field_is_comptime, @intFromBool(is_comptime));
    return is_comptime;
}

/// The function uses the bytes of the constant `val`, which are only generated again if a function which
/// uses it is.
pub fn noteValue(ip: *const InternPool, val: InternPool.Index) void {
    const r = current orelse return;
    var seen: value_layout_deps.Set = .empty;
    defer seen.deinit(r.gpa);
    value_layout_deps.visit(ip, val, Visitor{ .ip = ip, .gpa = r.gpa, .seen = &seen }) catch {
        r.incomplete = true;
    };
}
const Visitor = struct {
    ip: *const InternPool,
    gpa: Allocator,
    seen: *value_layout_deps.Set,

    /// Skip comptime-known tuple fields. Whoever reads them needs the type.
    pub const only_lowered = {};
    pub const Error = Allocator.Error || error{TooMany};
    pub fn container(_: Visitor, ty: InternPool.Index) Error!void {
        noteAll(ty);
    }
    pub fn pointee(v: Visitor, val: InternPool.Index) Error!void {
        const gop = try v.seen.getOrPut(v.gpa, val);
        if (gop.found_existing) return;
        if (v.seen.count() > 1000) return error.TooMany;
        try value_layout_deps.visit(v.ip, val, v);
    }
};

/// Many small lists in one allocation. As separate ones, they would be spread over the memory of the
/// analysis, which could then not be given back.
fn Lists(comptime T: type) type {
    return struct {
        nodes: std.ArrayList(Node) = .empty,
        unused: Head = .empty,

        const Node = struct { item: T, next: Head };
        const Head = enum(u32) { empty = std.math.maxInt(u32), _ };

        fn prepend(lists: *@This(), gpa: Allocator, head: *Head, item: T) Allocator.Error!void {
            const node = lists.unused;
            if (node == .empty) {
                const new: Head = @fromBackingInt(@intCast(lists.nodes.items.len));
                try lists.nodes.append(gpa, .{ .item = item, .next = head.* });
                head.* = new;
            } else {
                const ptr = &lists.nodes.items[@backingInt(node)];
                lists.unused = ptr.next;
                ptr.* = .{ .item = item, .next = head.* };
                head.* = node;
            }
        }
        fn clear(lists: *@This(), head: *Head) void {
            while (head.* != .empty) {
                const node = head.*;
                const ptr = &lists.nodes.items[@backingInt(node)];
                head.* = ptr.next;
                ptr.next = lists.unused;
                lists.unused = node;
            }
        }
        fn iterate(lists: *const @This(), head: Head) Iterator {
            return .{ .nodes = lists.nodes.items, .node = head };
        }
        const Iterator = struct {
            nodes: []const Node,
            node: Head,
            fn next(it: *Iterator) ?T {
                if (it.node == .empty) return null;
                const node = it.nodes[@backingInt(it.node)];
                it.node = node.next;
                return node.item;
            }
        };
    };
}

/// What all functions used.
pub const Store = struct {
    mutex: std.Io.Mutex = .init,
    /// Otherwise a function always counts as using everything.
    enabled: bool = false,
    /// Functions share their facts. A `FactIndex` indexes this.
    facts: std.array_hash_map.Auto(Fact, Fact.State) = .empty,
    /// The fact `.all` of each type whose layout did not change since it was recorded.
    current_all: std.array_hash_map.Auto(InternPool.Index, FactIndex) = .empty,
    /// The other facts about each type.
    types: std.array_hash_map.Auto(InternPool.Index, std.ArrayList(FactIndex)) = .empty,
    funcs: std.array_hash_map.Auto(InternPool.Index, Entry) = .empty,
    fact_lists: Lists(FactIndex) = .{},
    layout_lists: Lists(InternPool.Dependee) = .{},

    /// For `--debug-check-incremental`: functions which are only analyzed again to compare the result.
    /// Only access from the main thread.
    skipped: std.array_hash_map.Auto(InternPool.Index, void) = .empty,
    /// The ones of these whose code was not generated yet.
    checking: std.array_hash_map.Auto(InternPool.Index, void) = .empty,
    /// The types which the values of `Nav`s use, see `checkDependencies`. Has duplicates.
    navs: std.array_hash_map.Auto(InternPool.Nav.Index, []const InternPool.Index) = .empty,
    code_hashes: std.array_hash_map.Auto(InternPool.Index, u64) = .empty,

    pub const FactIndex = u32;

    pub const Stage = enum { sema, inlining, codegen, emit };

    const Entry = struct {
        facts: Lists(FactIndex).Head = .empty,
        /// Those of its dependencies through which it depends on layouts.
        layouts: Lists(InternPool.Dependee).Head = .empty,
        /// Unless all are there, the function counts as using everything.
        stages: std.EnumSet(Stage) = .empty,
    };

    pub fn deinit(store: *Store, gpa: Allocator) void {
        for (store.types.values()) |*list| list.deinit(gpa);
        store.fact_lists.nodes.deinit(gpa);
        store.layout_lists.nodes.deinit(gpa);
        store.types.deinit(gpa);
        store.current_all.deinit(gpa);
        store.funcs.deinit(gpa);
        store.facts.deinit(gpa);
        store.skipped.deinit(gpa);
        store.checking.deinit(gpa);
        for (store.navs.values()) |types| gpa.free(types);
        store.navs.deinit(gpa);
        store.code_hashes.deinit(gpa);
        store.* = undefined;
    }

    /// Must be called before the function is analyzed again.
    pub fn forget(store: *Store, io: std.Io, func: InternPool.Index) void {
        if (!store.enabled) return;
        store.mutex.lockUncancelable(io);
        defer store.mutex.unlock(io);
        const entry = store.funcs.getPtr(func) orelse return;
        entry.stages = .empty;
        store.fact_lists.clear(&entry.facts);
        store.layout_lists.clear(&entry.layouts);
    }

    /// If this fails, or is not called for every stage, the function counts as using everything.
    pub fn commit(store: *Store, r: *const Recorder, io: std.Io, func: InternPool.Index, stage: Stage) void {
        if (!store.enabled or r.incomplete) return;
        store.mutex.lockUncancelable(io);
        defer store.mutex.unlock(io);
        store.commitInner(r, func, stage) catch {};
    }
    fn commitInner(store: *Store, r: *const Recorder, func: InternPool.Index, stage: Stage) Allocator.Error!void {
        const gpa = r.gpa;
        const gop = try store.funcs.getOrPut(gpa, func);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        const entry = gop.value_ptr;
        for (r.facts.keys()) |fact| {
            if (fact.kind == .all) {
                // Reuse the one from an earlier update if the layout did not change since then.
                const all_gop = try store.current_all.getOrPut(gpa, fact.ty);
                if (!all_gop.found_existing) {
                    errdefer _ = store.current_all.pop();
                    const fact_gop = try store.facts.getOrPut(gpa, fact);
                    fact_gop.value_ptr.* = .current;
                    all_gop.value_ptr.* = @intCast(fact_gop.index);
                }
                try store.fact_lists.prepend(gpa, &entry.facts, all_gop.value_ptr.*);
                continue;
            }
            const fact_gop = try store.facts.getOrPut(gpa, fact);
            if (!fact_gop.found_existing) {
                errdefer _ = store.facts.pop();
                const type_gop = try store.types.getOrPut(gpa, fact.ty);
                if (!type_gop.found_existing) type_gop.value_ptr.* = .empty;
                try type_gop.value_ptr.append(gpa, @intCast(fact_gop.index));
                fact_gop.value_ptr.* = .current;
            }
            try store.fact_lists.prepend(gpa, &entry.facts, @intCast(fact_gop.index));
        }
        entry.stages.insert(stage);
    }

    pub fn addLayouts(store: *Store, gpa: Allocator, io: std.Io, func: InternPool.Index, layouts: []const InternPool.Dependee) Allocator.Error!void {
        store.mutex.lockUncancelable(io);
        defer store.mutex.unlock(io);
        const gop = try store.funcs.getOrPut(gpa, func);
        if (!gop.found_existing) gop.value_ptr.* = .{};
        for (layouts) |dependee| try store.layout_lists.prepend(gpa, &gop.value_ptr.layouts, dependee);
    }
    /// Adds them to `result`.
    pub fn getLayouts(
        store: *Store,
        gpa: Allocator,
        io: std.Io,
        func: InternPool.Index,
        result: *std.array_hash_map.Auto(InternPool.Dependee, void),
    ) Allocator.Error!void {
        store.mutex.lockUncancelable(io);
        defer store.mutex.unlock(io);
        const entry = store.funcs.getPtr(func) orelse return;
        var it = store.layout_lists.iterate(entry.layouts);
        while (it.next()) |dependee| try result.put(gpa, dependee, {});
    }

    /// The layout of `ty` was resolved again.
    pub fn updateType(store: *Store, io: std.Io, ip: *const InternPool, ty: InternPool.Index, success: bool) void {
        store.mutex.lockUncancelable(io);
        defer store.mutex.unlock(io);
        const states = store.facts.values();
        if (store.current_all.fetchSwapRemove(ty)) |all| states[all.value] = .outdated;
        const list = store.types.getPtr(ty) orelse return;
        for (list.items) |fact_index| {
            states[fact_index] = if (success) store.facts.keys()[fact_index].state(ip) else .outdated;
        }
    }
    /// Whether something that the function used is not the same anymore.
    pub fn isOutdated(
        store: *Store,
        io: std.Io,
        func: InternPool.Index,
        /// Whether the AIR of the function may be used again.
        keeps_air: bool,
    ) bool {
        store.mutex.lockUncancelable(io);
        defer store.mutex.unlock(io);
        const entry = store.funcs.getPtr(func) orelse return true;
        if (!entry.stages.eql(.full)) return true;
        const states = store.facts.values();
        var it = store.fact_lists.iterate(entry.facts);
        while (it.next()) |fact_index| switch (states[fact_index]) {
            .current => {},
            .other_index => if (keeps_air) return true,
            .outdated => return true,
        };
        return false;
    }

    /// For `--debug-check-incremental`. Returns whether the code of a function which would have been
    /// skipped is different.
    pub fn codeDiffers(store: *Store, gpa: Allocator, io: std.Io, func: InternPool.Index, hash: u64) Allocator.Error!bool {
        store.mutex.lockUncancelable(io);
        defer store.mutex.unlock(io);
        const gop = try store.code_hashes.getOrPut(gpa, func);
        const differs = gop.found_existing and gop.value_ptr.* != hash;
        gop.value_ptr.* = hash;
        return store.checking.swapRemove(func) and differs;
    }
    pub fn startCheck(store: *Store, gpa: Allocator, io: std.Io, func: InternPool.Index, check: bool) Allocator.Error!void {
        store.mutex.lockUncancelable(io);
        defer store.mutex.unlock(io);
        if (check) try store.checking.put(gpa, func, {}) else _ = store.checking.swapRemove(func);
    }
    pub fn isChecking(store: *Store, io: std.Io, func: InternPool.Index) bool {
        store.mutex.lockUncancelable(io);
        defer store.mutex.unlock(io);
        return store.checking.contains(func);
    }
};

/// For `--debug-check-incremental`. Must be called at the end of the analysis of the value of `nav`.
pub fn setNavTypes(store: *Store, r: *const Recorder, nav: InternPool.Nav.Index) Allocator.Error!void {
    if (!store.enabled) return;
    const types = try r.gpa.alloc(InternPool.Index, r.facts.count());
    errdefer r.gpa.free(types);
    for (types, r.facts.keys()) |*ty, fact| ty.* = fact.ty;
    const gop = try store.navs.getOrPut(r.gpa, nav);
    if (gop.found_existing) r.gpa.free(gop.value_ptr.*);
    gop.value_ptr.* = types;
}

/// For `--debug-check-incremental`. Panics if a function or the value of a global used the layout of a
/// type without a dependency on it, because then a change of the layout can leave it as it was. No other
/// check finds this unless the update happens to change exactly this layout.
/// Must be called when nothing is being analyzed or generated.
pub fn checkDependencies(zcu: *Zcu) Allocator.Error!void {
    const store = &zcu.layout_facts_store;
    if (!store.enabled) return;
    const gpa = zcu.gpa;

    var graph: Graph = .{ .gpa = gpa, .ip = &zcu.intern_pool };
    defer graph.deinit();
    try graph.build();

    var used: value_layout_deps.Set = .empty;
    defer used.deinit(gpa);
    for (store.funcs.keys(), store.funcs.values()) |func, *entry| {
        const unit: AnalUnit = .wrap(.{ .func = func });
        if (!isCurrent(zcu, unit)) continue;
        used.clearRetainingCapacity();
        var it = store.fact_lists.iterate(entry.facts);
        while (it.next()) |fact_index| try used.put(gpa, store.facts.keys()[fact_index].ty, {});
        try graph.checkUnit(zcu, unit, used.keys());
    }
    for (store.navs.keys(), store.navs.values()) |nav, types| {
        const unit: AnalUnit = .wrap(.{ .nav_val = nav });
        if (!isCurrent(zcu, unit)) continue;
        used.clearRetainingCapacity();
        for (types) |ty| try used.put(gpa, ty, {});
        try graph.checkUnit(zcu, unit, used.keys());
    }
}
fn isCurrent(zcu: *const Zcu, unit: AnalUnit) bool {
    return !zcu.outdated.contains(unit) and !zcu.potentially_outdated.contains(unit) and
        !zcu.failed_analysis.contains(unit) and !zcu.transitive_failed_analysis.contains(unit);
}

/// The dependencies on layouts, which `InternPool` only stores in the other direction. Only follows units
/// which always mark what depends on them as outdated, so a changed layout reaches everything above it.
const Graph = struct {
    gpa: Allocator,
    ip: *const InternPool,
    dependees: std.array_hash_map.Auto(AnalUnit, std.ArrayList(AnalUnit)) = .empty,
    /// Everything that a layout or the defaults of a struct depend on.
    reachable: std.array_hash_map.Auto(AnalUnit, UnitSet) = .empty,

    const UnitSet = std.array_hash_map.Auto(AnalUnit, void);

    fn deinit(graph: *Graph) void {
        for (graph.dependees.values()) |*list| list.deinit(graph.gpa);
        graph.dependees.deinit(graph.gpa);
        for (graph.reachable.values()) |*set| set.deinit(graph.gpa);
        graph.reachable.deinit(graph.gpa);
        graph.* = undefined;
    }

    fn build(graph: *Graph) Allocator.Error!void {
        const ip = graph.ip;
        for (ip.type_layout_deps.keys()) |ty| try graph.add(.{ .type_layout = ty }, .wrap(.{ .type_layout = ty }));
        for (ip.struct_defaults_deps.keys()) |ty| try graph.add(.{ .struct_defaults = ty }, .wrap(.{ .struct_defaults = ty }));
        for (std.enums.values(InternPool.MemoizedStateStage)) |stage| {
            try graph.add(.{ .memoized_state = stage }, .wrap(.{ .memoized_state = stage }));
        }
    }
    fn add(graph: *Graph, dependee: InternPool.Dependee, unit: AnalUnit) Allocator.Error!void {
        var it = graph.ip.dependencyIterator(dependee);
        while (it.next()) |depender| {
            const gop = try graph.dependees.getOrPutValue(graph.gpa, depender, .empty);
            try gop.value_ptr.append(graph.gpa, unit);
        }
    }

    fn reachableFrom(graph: *Graph, unit: AnalUnit) Allocator.Error!*const UnitSet {
        if (graph.reachable.getPtr(unit)) |set| return set;
        var set: UnitSet = .empty;
        errdefer set.deinit(graph.gpa);
        try set.put(graph.gpa, unit, {});
        var i: usize = 0;
        while (i < set.count()) : (i += 1) {
            const list = graph.dependees.get(set.keys()[i]) orelse continue;
            for (list.items) |dependee| try set.put(graph.gpa, dependee, {});
        }
        try graph.reachable.put(graph.gpa, unit, set);
        return graph.reachable.getPtr(unit).?;
    }

    fn checkUnit(graph: *Graph, zcu: *Zcu, unit: AnalUnit, used: []const InternPool.Index) Allocator.Error!void {
        const direct: []const AnalUnit = if (graph.dependees.get(unit)) |list| list.items else &.{};
        used: for (used) |ty| {
            switch (graph.ip.indexToKey(ty)) {
                .struct_type, .union_type, .enum_type => {},
                else => continue, // `anyerror`, whose names the linker generates lazily
            }
            const layout: AnalUnit = .wrap(.{ .type_layout = ty });
            for (direct) |dependee| if (dependee == layout) continue :used;
            for (direct) |dependee| if ((try graph.reachableFrom(dependee)).contains(layout)) continue :used;
            if (graph.isLangType(ty)) for (direct) |dependee| {
                for ((try graph.reachableFrom(dependee)).keys()) |reached| switch (reached.unwrap()) {
                    .memoized_state => continue :used,
                    else => {},
                };
            };
            std.debug.panic("{f} uses the layout of '{f}' without a dependency on it", .{
                zcu.fmtAnalUnit(unit), Type.fromInterned(ty).fmt(zcu),
            });
        }
    }
    /// Whether `ty` is from `std.lang`. Such types are looked up as `Zcu.BuiltinDecl`.
    fn isLangType(graph: *const Graph, ty: InternPool.Index) bool {
        const ip = graph.ip;
        const fqn = switch (ip.indexToKey(ty)) {
            .struct_type => ip.loadStructTypeUnrecorded(ty).fqn,
            .union_type => ip.loadUnionTypeUnrecorded(ty).fqn,
            .enum_type => ip.loadEnumTypeUnrecorded(ty).fqn,
            else => return false,
        }.toSlice(ip);
        return std.mem.startsWith(u8, fqn, "lang.") or std.mem.startsWith(u8, fqn, "@typeInfo(lang.");
    }
};
