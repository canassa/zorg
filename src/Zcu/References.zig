//! The units and types which are reachable from the analysis roots. This decides which exports are
//! alive, and which errors are reported.
//!
//! Visiting the whole graph takes a large part of a small incremental update, so after an update the
//! result is corrected instead. Every unit and type here has the reference which discovered it, and
//! those references form a tree. New references are followed as usual. When a reference in the tree is
//! gone, everything below it might still be reachable in another way, so it becomes "uncertain". This
//! gives three cases:
//! * not in `units`: certainly not reachable
//! * in `units`, but not in `uncertain_units`: certainly reachable
//! * in `uncertain_units`: only a complete visit can tell
//! Few units are ever asked for: those with exports or errors. See `Zcu.isReachable`.
//!
//! The source locations of references change without a change to the graph, and the first path to a
//! unit may be a different one. So, only a complete visit gives useful reference traces.

const References = @This();

/// Includes the units which were referenced, but not analyzed.
units: UnitMap,
types: TypeMap,
/// How many elements of `units` and `types` were visited.
units_visited: usize,
types_visited: usize,

/// Has the same length as `types_visited`. The units which the type references by itself.
implicit_ranges: std.ArrayList(Range),
implicit_units: std.ArrayList(AnalUnit),

/// Subsets of `units` and `types`, always empty after a complete visit.
uncertain_units: std.array_hash_map.Auto(AnalUnit, void),
uncertain_types: std.array_hash_map.Auto(InternPool.Index, void),

/// The references at the time of the last visit, for units where they may have changed since.
changed: std.array_hash_map.Auto(AnalUnit, struct { units: Range, types: Range }),
changed_units: std.ArrayList(AnalUnit),
changed_types: std.ArrayList(InternPool.Index),
/// Files where the implicit references of types may have changed since the last visit.
changed_files: std.array_hash_map.Auto(Zcu.File.Index, void),

/// Whether `units` has the current source locations, and the same paths as after a complete visit.
traces_valid: bool,

pub const UnitMap = std.array_hash_map.Auto(AnalUnit, ?Zcu.ResolvedReference);
const TypeMap = std.array_hash_map.Auto(InternPool.Index, ?Zcu.ResolvedReference);

const Range = struct {
    start: u32,
    len: u32,

    fn get(range: Range, comptime T: type, items: []const T) []const T {
        return items[range.start..][0..range.len];
    }
};

const empty: References = .{
    .units = .empty,
    .types = .empty,
    .units_visited = 0,
    .types_visited = 0,
    .implicit_ranges = .empty,
    .implicit_units = .empty,
    .uncertain_units = .empty,
    .uncertain_types = .empty,
    .changed = .empty,
    .changed_units = .empty,
    .changed_types = .empty,
    .changed_files = .empty,
    .traces_valid = true,
};

pub fn deinit(refs: *References, gpa: Allocator) void {
    refs.units.deinit(gpa);
    refs.types.deinit(gpa);
    refs.implicit_ranges.deinit(gpa);
    refs.implicit_units.deinit(gpa);
    refs.uncertain_units.deinit(gpa);
    refs.uncertain_types.deinit(gpa);
    refs.changed.deinit(gpa);
    refs.changed_units.deinit(gpa);
    refs.changed_types.deinit(gpa);
    refs.changed_files.deinit(gpa);
    refs.* = undefined;
}

pub fn init(zcu: *Zcu) Allocator.Error!References {
    const tracy_trace = tracy.trace(@src());
    defer tracy_trace.end();

    const gpa = zcu.gpa;
    var refs: References = .empty;
    errdefer refs.deinit(gpa);

    // This is not a sufficient size, but an approximate lower bound.
    try refs.units.ensureTotalCapacity(gpa, @intCast(zcu.reference_table.count()));
    try refs.types.ensureTotalCapacity(gpa, zcu.analysisRoots().len);
    for (zcu.analysisRoots()) |mod| {
        const root_ty = rootType(zcu, mod) orelse continue;
        refs.types.putAssumeCapacityNoClobber(root_ty, null);
    }
    try refs.visit(zcu);
    return refs;
}

fn rootType(zcu: *Zcu, mod: *Module) ?InternPool.Index {
    const file = zcu.module_roots.get(mod).?.unwrap() orelse return null;
    const root_ty = zcu.fileRootType(file);
    return if (root_ty == .none) null else root_ty;
}

pub fn isCurrent(refs: *const References, zcu: *Zcu) bool {
    return refs.changed.count() == 0 and refs.changed_files.count() == 0 and refs.sameRoots(zcu);
}

/// The analysis roots are the only types without a referencer, and are at the start.
fn sameRoots(refs: *const References, zcu: *Zcu) bool {
    var n_roots: usize = 0;
    for (zcu.analysisRoots()) |mod| {
        const root_ty = rootType(zcu, mod) orelse continue;
        if (n_roots >= refs.types.count() or refs.types.keys()[n_roots] != root_ty) return false;
        n_roots += 1;
    }
    return n_roots == refs.types.count() or refs.types.values()[n_roots] != null;
}

/// Must be called before the references of `unit` change.
pub fn unitChanges(refs: *References, zcu: *const Zcu, unit: AnalUnit) Allocator.Error!void {
    const gpa = zcu.gpa;
    if (refs.changed.contains(unit)) return;

    const units_start = refs.changed_units.items.len;
    var unit_refs: UnitIterator = .init(zcu, unit);
    while (unit_refs.next()) |ref| try refs.changed_units.append(gpa, ref.referenced);

    const types_start = refs.changed_types.items.len;
    var type_refs: TypeIterator = .init(zcu, unit);
    while (type_refs.next()) |ref| try refs.changed_types.append(gpa, ref.referenced);

    try refs.changed.putNoClobber(gpa, unit, .{
        .units = .{ .start = @intCast(units_start), .len = @intCast(refs.changed_units.items.len - units_start) },
        .types = .{ .start = @intCast(types_start), .len = @intCast(refs.changed_types.items.len - types_start) },
    });

    // The type which contains a test also references the function of the test, see `appendImplicit`.
    switch (unit.unwrap()) {
        .nav_val => |nav| if (zcu.test_functions.contains(nav)) {
            const file = zcu.intern_pool.getNav(nav).analysis.?.zir_index.resolveFile(&zcu.intern_pool);
            try refs.fileChanges(gpa, file);
        },
        else => {},
    }
}

/// Must be called when the declarations in `file` may have changed.
pub fn fileChanges(refs: *References, gpa: Allocator, file: Zcu.File.Index) Allocator.Error!void {
    try refs.changed_files.put(gpa, file, {});
}

/// Returns `false` if a complete visit is necessary. Then, and on errors, `refs` is only good for `deinit`.
/// Otherwise, some units may have become uncertain.
pub fn correct(refs: *References, zcu: *Zcu) Allocator.Error!bool {
    const tracy_trace = tracy.trace(@src());
    defer tracy_trace.end();

    const gpa = zcu.gpa;

    if (!refs.sameRoots(zcu)) return false;

    const old_units_len = refs.units.count();
    const old_types_len = refs.types.count();
    const old_uncertain_len = refs.uncertain_units.count() + refs.uncertain_types.count();

    // Look for references in the tree which are gone.
    {
        var new_units: std.array_hash_map.Auto(AnalUnit, void) = .empty;
        defer new_units.deinit(gpa);
        var new_types: std.array_hash_map.Auto(InternPool.Index, void) = .empty;
        defer new_types.deinit(gpa);

        for (refs.changed.keys(), refs.changed.values()) |unit, old| {
            if (!refs.units.contains(unit)) continue;

            new_units.clearRetainingCapacity();
            var unit_refs: UnitIterator = .init(zcu, unit);
            while (unit_refs.next()) |ref| try new_units.put(gpa, ref.referenced, {});
            for (old.units.get(AnalUnit, refs.changed_units.items)) |referenced| {
                if (new_units.contains(referenced)) continue;
                const discovered_by = refs.units.get(referenced).? orelse continue;
                if (discovered_by.referencer == unit) try refs.setUncertain(zcu, referenced);
            }

            new_types.clearRetainingCapacity();
            var type_refs: TypeIterator = .init(zcu, unit);
            while (type_refs.next()) |ref| try new_types.put(gpa, ref.referenced, {});
            for (old.types.get(InternPool.Index, refs.changed_types.items)) |referenced| {
                if (new_types.contains(referenced)) continue;
                const discovered_by = refs.types.get(referenced).? orelse continue;
                if (discovered_by.referencer == unit) try refs.setUncertainType(zcu, referenced);
            }
        }
    }

    if (refs.changed_files.count() > 0) {
        for (0..refs.types_visited) |type_index| {
            const ty: Type = .fromInterned(refs.types.keys()[type_index]);
            const namespace = zcu.namespacePtr(ty.getNamespace(zcu).unwrap().?);
            if (!refs.changed_files.contains(namespace.file_scope)) continue;

            const start = refs.implicit_units.items.len;
            try appendImplicit(zcu, ty, &refs.implicit_units);
            const old = refs.implicit_ranges.items[type_index].get(AnalUnit, refs.implicit_units.items);
            const new = refs.implicit_units.items[start..];
            if (std.mem.eql(AnalUnit, old, new)) {
                refs.implicit_units.shrinkRetainingCapacity(start);
                continue;
            }
            for (old) |unit| {
                if (std.mem.findScalar(AnalUnit, new, unit) == null) try refs.setUncertain(zcu, unit);
            }
            refs.implicit_ranges.items[type_index] = .{ .start = @intCast(start), .len = @intCast(new.len) };
            try refs.addImplicit(zcu, type_index);
        }
    }
    for (refs.changed.keys()) |unit| {
        if (refs.units.contains(unit)) try refs.addReferences(zcu, unit);
    }
    try refs.visit(zcu);

    // Everything discovered by something uncertain is also uncertain.
    const any_new = refs.uncertain_units.count() + refs.uncertain_types.count() > old_uncertain_len;
    if (refs.uncertain_units.count() > 0 or refs.uncertain_types.count() > 0) {
        const units_start = if (any_new) 0 else old_units_len;
        const types_start = if (any_new) 0 else old_types_len;
        while (true) {
            const before = refs.uncertain_units.count() + refs.uncertain_types.count();
            for (refs.units.keys()[units_start..], refs.units.values()[units_start..]) |unit, ref| {
                const referencer = (ref orelse continue).referencer;
                if (refs.uncertain_units.contains(referencer)) try refs.setUncertain(zcu, unit);
            }
            for (refs.types.keys()[types_start..], refs.types.values()[types_start..]) |ty, ref| {
                const referencer = (ref orelse continue).referencer;
                if (refs.uncertain_units.contains(referencer)) try refs.setUncertainType(zcu, ty);
            }
            if (refs.uncertain_units.count() + refs.uncertain_types.count() == before) break;
        }
    }

    refs.changed.clearRetainingCapacity();
    refs.changed_units.clearRetainingCapacity();
    refs.changed_types.clearRetainingCapacity();
    refs.changed_files.clearRetainingCapacity();
    refs.traces_valid = false;
    return true;
}

fn setUncertain(refs: *References, zcu: *const Zcu, unit: AnalUnit) Allocator.Error!void {
    const gop = try refs.uncertain_units.getOrPut(zcu.gpa, unit);
    if (gop.found_existing) return;
    // `addPaired` copies the referencer, so the other unit does not have `unit` as its referencer.
    const other = pairedUnit(zcu, unit) orelse return;
    if (sameReferencer(refs.units.get(unit).?, refs.units.get(other) orelse return)) {
        try refs.uncertain_units.put(zcu.gpa, other, {});
    }
}

fn setUncertainType(refs: *References, zcu: *const Zcu, ty: InternPool.Index) Allocator.Error!void {
    const gop = try refs.uncertain_types.getOrPut(zcu.gpa, ty);
    if (gop.found_existing) return;
    // `addImplicit` copies the referencer too.
    const type_index = refs.types.getIndex(ty).?;
    const referencer = refs.types.values()[type_index];
    for (refs.implicit_ranges.items[type_index].get(AnalUnit, refs.implicit_units.items)) |unit| {
        if (sameReferencer(referencer, refs.units.get(unit).?)) try refs.setUncertain(zcu, unit);
    }
}

fn sameReferencer(a: ?Zcu.ResolvedReference, b: ?Zcu.ResolvedReference) bool {
    const a_ref = a orelse return b == null;
    const b_ref = b orelse return false;
    return a_ref.referencer == b_ref.referencer;
}

fn visit(refs: *References, zcu: *Zcu) Allocator.Error!void {
    const gpa = zcu.gpa;
    const ip = &zcu.intern_pool;
    while (true) {
        if (refs.types_visited < refs.types.count()) {
            const type_index = refs.types_visited;
            const ty: Type = .fromInterned(refs.types.keys()[type_index]);
            refs.types_visited += 1;
            log.debug("handle type '{f}'", .{ty.containerTypeName(ip).fqn.fmt(ip)});

            const start = refs.implicit_units.items.len;
            try appendImplicit(zcu, ty, &refs.implicit_units);
            try refs.implicit_ranges.append(gpa, .{
                .start = @intCast(start),
                .len = @intCast(refs.implicit_units.items.len - start),
            });
            try refs.addImplicit(zcu, type_index);
            continue;
        }
        if (refs.units_visited < refs.units.count()) {
            const unit = refs.units.keys()[refs.units_visited];
            refs.units_visited += 1;
            try refs.addPaired(zcu, unit);
            log.debug("handle unit '{f}'", .{zcu.fmtAnalUnit(unit)});
            try refs.addReferences(zcu, unit);
            continue;
        }
        break;
    }
}

fn addImplicit(refs: *References, zcu: *const Zcu, type_index: usize) Allocator.Error!void {
    const referencer = refs.types.values()[type_index];
    const uncertain = refs.uncertain_types.contains(refs.types.keys()[type_index]);
    for (refs.implicit_ranges.items[type_index].get(AnalUnit, refs.implicit_units.items)) |unit| {
        const gop = try refs.units.getOrPut(zcu.gpa, unit);
        if (gop.found_existing) continue;
        gop.value_ptr.* = referencer;
        if (uncertain) try refs.setUncertain(zcu, unit);
    }
}

fn addPaired(refs: *References, zcu: *const Zcu, unit: AnalUnit) Allocator.Error!void {
    const other = pairedUnit(zcu, unit) orelse return;
    const referencer = refs.units.get(unit).?;
    const gop = try refs.units.getOrPut(zcu.gpa, other);
    if (gop.found_existing) return;
    gop.value_ptr.* = referencer; // same reference location
    if (refs.uncertain_units.contains(unit)) try refs.setUncertain(zcu, other);
}

/// `nav_val` and `nav_ty` reference each other *implicitly* to save memory.
/// Likewise for `type_layout` and `struct_defaults` of a struct type.
fn pairedUnit(zcu: *const Zcu, unit: AnalUnit) ?AnalUnit {
    return .wrap(switch (unit.unwrap()) {
        .nav_val => |n| .{ .nav_ty = n },
        .nav_ty => |n| .{ .nav_val = n },
        .struct_defaults => |ty| .{ .type_layout = ty },
        .type_layout => |ty| switch (zcu.intern_pool.indexToKey(ty)) {
            .struct_type => .{ .struct_defaults = ty },
            .union_type, .enum_type, .opaque_type => return null,
            else => unreachable,
        },
        .@"comptime", .func, .memoized_state => return null,
    });
}

fn addReferences(refs: *References, zcu: *const Zcu, unit: AnalUnit) Allocator.Error!void {
    const gpa = zcu.gpa;
    var unit_refs: UnitIterator = .init(zcu, unit);
    while (unit_refs.next()) |ref| {
        const gop = try refs.units.getOrPut(gpa, ref.referenced);
        if (!gop.found_existing) gop.value_ptr.* = .{
            .referencer = unit,
            .src = ref.src,
            .inline_frame = ref.inline_frame,
        };
    }
    var type_refs: TypeIterator = .init(zcu, unit);
    while (type_refs.next()) |ref| {
        const gop = try refs.types.getOrPut(gpa, ref.referenced);
        if (!gop.found_existing) gop.value_ptr.* = .{
            .referencer = unit,
            .src = ref.src,
            .inline_frame = .none,
        };
    }
}

/// Appends the units for the declarations within `ty` which are automatically analyzed.
/// Depends only on the file of the namespace, and on the values of the tests in it.
/// Keep in sync with analysis queueing logic in `Zcu.PerThread.ScanDeclIter.scanDecl`.
fn appendImplicit(zcu: *Zcu, ty: Type, units: *std.ArrayList(AnalUnit)) Allocator.Error!void {
    const gpa = zcu.gpa;
    const comp = zcu.comp;
    const ip = &zcu.intern_pool;
    const namespace = zcu.namespacePtr(ty.getNamespace(zcu).unwrap().?);

    for (namespace.comptime_decls.items) |cu| {
        // `comptime` decls are always analyzed.
        if (ip.getComptimeUnit(cu).zir_index.resolve(ip) == null) continue;
        try units.append(gpa, .wrap(.{ .@"comptime" = cu }));
    }
    for (namespace.test_decls.items) |nav_id| {
        const nav = ip.getNav(nav_id);
        // `test` declarations are analyzed depending on the test filter.
        const inst_info = nav.analysis.?.zir_index.resolveFull(ip) orelse continue;
        const file = zcu.fileByIndex(inst_info.file);
        const decl = file.zir.?.getDeclaration(inst_info.inst);

        if (!comp.config.is_test or file.mod != zcu.main_mod) continue;

        const want_analysis = switch (decl.kind) {
            .@"const", .@"var" => unreachable,
            .@"comptime" => unreachable,
            .unnamed_test => true,
            .@"test", .decltest => a: {
                if (comp.test_filters.len == 0) break :a true;
                const fqn_slice = nav.fqn.toSlice(ip);
                for (comp.test_filters) |test_filter| {
                    if (std.mem.find(u8, fqn_slice, test_filter) != null) break :a true;
                }
                break :a false;
            },
        };
        if (!want_analysis) continue;
        try units.append(gpa, .wrap(.{ .nav_val = nav_id }));
        // Non-fatal AstGen errors could mean this test decl failed
        if (nav.resolved != null and nav.resolved.?.value != .none) {
            try units.append(gpa, .wrap(.{ .func = nav.resolved.?.value }));
        }
    }
    for ([_][]const InternPool.Nav.Index{
        namespace.pub_decls.keys(),
        namespace.priv_decls.keys(),
    }) |decls| for (decls) |nav| {
        // These are named declarations. They are analyzed only if marked `export`.
        const inst_info = ip.getNav(nav).analysis.?.zir_index.resolveFull(ip) orelse continue;
        const decl = zcu.fileByIndex(inst_info.file).zir.?.getDeclaration(inst_info.inst);
        if (decl.linkage == .@"export") try units.append(gpa, .wrap(.{ .nav_val = nav }));
    };
}

/// For `--debug-check-incremental`. Panics if a complete visit contradicts `refs`.
pub fn check(refs: *const References, zcu: *Zcu) Allocator.Error!void {
    var expected: References = try .init(zcu);
    defer expected.deinit(zcu.gpa);

    var wrong: usize = 0;
    for (refs.units.keys()) |unit| if (!expected.units.contains(unit) and !refs.uncertain_units.contains(unit)) {
        std.debug.print("not reachable anymore: {f}\n", .{zcu.fmtAnalUnit(unit)});
        wrong += 1;
    };
    for (expected.units.keys()) |unit| if (!refs.units.contains(unit)) {
        std.debug.print("reachable, but not found: {f}\n", .{zcu.fmtAnalUnit(unit)});
        wrong += 1;
    };
    for (refs.types.keys()) |ty| {
        wrong += @intFromBool(!expected.types.contains(ty) and !refs.uncertain_types.contains(ty));
    }
    for (expected.types.keys()) |ty| wrong += @intFromBool(!refs.types.contains(ty));
    if (wrong > 0) std.debug.panic("incremental reference graph differs in {d} units and types", .{wrong});
}

const UnitIterator = struct {
    refs: []const Zcu.Reference,
    index: u32,

    fn init(zcu: *const Zcu, unit: AnalUnit) UnitIterator {
        return .{
            .refs = zcu.all_references.items,
            .index = zcu.reference_table.get(unit) orelse std.math.maxInt(u32),
        };
    }
    fn next(it: *UnitIterator) ?*const Zcu.Reference {
        if (it.index == std.math.maxInt(u32)) return null;
        const ref = &it.refs[it.index];
        it.index = ref.next;
        return ref;
    }
};

const TypeIterator = struct {
    refs: []const Zcu.TypeReference,
    index: u32,

    fn init(zcu: *const Zcu, unit: AnalUnit) TypeIterator {
        return .{
            .refs = zcu.all_type_references.items,
            .index = zcu.type_reference_table.get(unit) orelse std.math.maxInt(u32),
        };
    }
    fn next(it: *TypeIterator) ?*const Zcu.TypeReference {
        if (it.index == std.math.maxInt(u32)) return null;
        const ref = &it.refs[it.index];
        it.index = ref.next;
        return ref;
    }
};

const std = @import("std");
const Allocator = std.mem.Allocator;
const log = std.log.scoped(.zcu_refs);

const InternPool = @import("../InternPool.zig");
const Module = @import("../Module.zig");
const Type = @import("../Type.zig");
const Zcu = @import("../Zcu.zig");
const AnalUnit = InternPool.AnalUnit;
const tracy = @import("../tracy.zig");
