//! Finds the values that can be built in the memory that the caller has for the result.
//!
//! `return S{ .a = x, .b = f() }` makes a struct and then returns it. If the result goes to memory, the struct was built
//! in a slot and then copied. Such a value now gets the place where the copy would go, and so does a part of it that is
//! made in the same way: the struct in `?S`, or a struct in a field.
//!
//! What makes this right:
//! - The function itself never reads that memory. The only use of such a value is the instruction that puts it into the
//!   value around it, or the return, and neither has anything left to do.
//! - Nobody else can see it before the return. A call always gets a new slot for its result (`CodeGen.genCall`), and the
//!   C conventions ask the same of every caller.
//! - Only one result at a time is in it. While a part of one is there, a part of another one gets a slot, and it is
//!   copied as before (`isFree`). A function that already has the address of the result (`ret_ptr`) is left alone.

/// By instruction.
places: std.array_hash_map.Auto(Air.Inst.Index, Place) = .empty,
/// Whether all of `places` are parts of the same value. They never get in the way of each other then.
has_single_ret: bool = true,

const ResultPlaces = @This();

pub const Place = struct {
    /// From the start of the result.
    off: u31,
    /// The instruction that returns the value which this is a part of.
    ret: Air.Inst.Index,
    /// The only use: `ret` or the instruction that makes the value around this one.
    user: Air.Inst.Index,
    /// It was built there. `inst_tracking` has no place for it then, so that a use of it which is not known here fails.
    is_built: bool = false,

    /// A frame is smaller than 2 GiB, and so is a result.
    fn at(place: Place, off: u64) Place {
        var part = place;
        part.off += @intCast(off);
        return part;
    }
};

/// Smaller values can be in registers until they are returned.
const min_size = 17;

/// `isFree` goes through all places for each value that is made, unless there is only one return.
const max_places = 512;

pub fn deinit(results: *ResultPlaces, gpa: Allocator) void {
    results.places.deinit(gpa);
}

pub fn analyze(results: *ResultPlaces, cg: *const CodeGen) Allocator.Error!void {
    // In Debug, the debugger looks for the slots.
    if (cg.ret_mcv.long != .indirect or cg.mod.optimize_mode == .debug) return;
    const tags = cg.air.instructions.items(.tag);
    const datas = cg.air.instructions.items(.data);
    for (tags, 0..) |tag, index| switch (tag) {
        .ret_ptr => return results.places.clearRetainingCapacity(),
        .ret, .ret_safe => {
            const ret: Air.Inst.Index = @fromBackingInt(@intCast(index));
            try results.add(cg, datas[index].un_op, .{ .off = 0, .ret = ret, .user = ret });
        },
        else => {},
    };
    // The list grows while this goes through it.
    var next: usize = 0;
    while (next < results.places.count()) : (next += 1) {
        const inst = results.places.keys()[next];
        const place = results.places.values()[next];
        try results.addParts(cg, inst, place);
    }
    if (results.places.count() == 0) return;
    try results.removeShared(cg);
    const places = results.places.values();
    results.has_single_ret = for (places) |place| {
        if (place.ret != places[0].ret) break false;
    } else true;
    if (!results.has_single_ret and places.len > max_places) results.places.clearRetainingCapacity();
}

fn add(results: *ResultPlaces, cg: *const CodeGen, ref: Air.Inst.Ref, place: Place) Allocator.Error!void {
    const zcu = cg.pt.zcu;
    const inst = ref.toIndexAllowNone() orelse return;
    // `Sema` can leave an undefined instruction outside of all bodies, which could look like a return.
    if (@backingInt(inst) >= cg.air.instructions.len) return;
    switch (cg.air.instructions.items(.tag)[@backingInt(inst)]) {
        .aggregate_init, .union_init, .wrap_optional, .wrap_errunion_payload => {},
        else => return,
    }
    const ty = cg.air.typeOfIndex(inst, &zcu.intern_pool);
    if (ty.isVector(zcu) or ty.abiSize(zcu) < min_size) return;
    // With more than one use, `removeShared` takes it out again.
    const entry = try results.places.getOrPut(cg.gpa, inst);
    if (!entry.found_existing) entry.value_ptr.* = place;
}

fn addParts(results: *ResultPlaces, cg: *const CodeGen, inst: Air.Inst.Index, place: Place) Allocator.Error!void {
    const zcu = cg.pt.zcu;
    const ip = &zcu.intern_pool;
    const data = cg.air.instructions.items(.data)[@backingInt(inst)];
    const part: Place = .{ .off = place.off, .ret = place.ret, .user = inst };
    switch (cg.air.instructions.items(.tag)[@backingInt(inst)]) {
        .wrap_optional => try results.add(cg, data.ty_op.operand, part),
        .wrap_errunion_payload => try results.add(
            cg,
            data.ty_op.operand,
            part.at(codegen.errUnionPayloadOffset(cg.air.typeOf(data.ty_op.operand, ip), zcu)),
        ),
        .union_init => {
            const init = cg.air.extraData(Air.UnionInit, data.ty_pl.payload).data.init;
            try results.add(cg, init, part.at(data.ty_pl.ty.unionGetLayout(zcu).payloadOffset()));
        },
        .aggregate_init => {
            const ty = data.ty_pl.ty;
            switch (ip.indexToKey(ty.toIntern())) {
                .array_type => |array| {
                    const size = Type.fromInterned(array.child).abiSize(zcu);
                    if (size < min_size) return;
                    const elems: []const Air.Inst.Ref = @ptrCast(cg.air.extra.items[data.ty_pl.payload..][0..@intCast(array.len)]);
                    for (elems, 0..) |elem, index| try results.add(cg, elem, part.at(index * size));
                },
                .struct_type => {
                    const loaded = ip.loadStructType(ty.toIntern());
                    if (loaded.layout == .@"packed") return;
                    const elems: []const Air.Inst.Ref = @ptrCast(cg.air.extra.items[data.ty_pl.payload..][0..loaded.field_types.len]);
                    for (elems, 0..) |elem, index| {
                        if (loaded.field_is_comptime_bits.get(ip, index)) continue;
                        try results.add(cg, elem, part.at(loaded.field_offsets.get(ip)[index]));
                    }
                },
                else => {},
            }
        },
        else => unreachable,
    }
}

/// Keeps only the values with a single use, which is the one that `add` came from.
/// Any defined word that looks like a reference counts as a use. If it is none, the value is copied as before.
/// Only the words that the tag defines count. The others are undefined: they can hold references from a function
/// before this one, so the output would depend on the history of that memory. An index from `InternPool` with the
/// thread in its upper bits can look like a reference too, and then the output would depend on the thread.
fn removeShared(results: *ResultPlaces, cg: *const CodeGen) Allocator.Error!void {
    const gpa = cg.gpa;
    const insts = cg.air.instructions;
    var candidates: std.bit_set.Dynamic = try .initEmpty(gpa, insts.len);
    defer candidates.deinit(gpa);
    for (results.places.keys()) |inst| candidates.set(@backingInt(inst));
    // A value stays in here after its first use.
    var unused = try candidates.clone(gpa);
    defer unused.deinit(gpa);

    for (cg.air.extra.items) |word| count(&candidates, &unused, word);
    for (insts.items(.tag), insts.items(.data)) |tag, *data| switch (tag) {
        // `genLocalDebugInfo` says that these have no place.
        .dbg_var_val, .dbg_arg_inline => {},
        // No operand. The index in `runtime_nav_ptr` has the thread in its upper bits.
        .alloc,
        .ret_ptr,
        .inferred_alloc,
        .inferred_alloc_comptime,
        .ret_addr,
        .frame_addr,
        .err_return_trace,
        .c_va_start,
        .trap,
        .breakpoint,
        .unreach,
        .dbg_empty_stmt,
        .repeat,
        .runtime_nav_ptr,
        .legalize_compiler_rt_call,
        => {},
        .sqrt,
        .sin,
        .cos,
        .tan,
        .exp,
        .exp2,
        .log,
        .log2,
        .log10,
        .floor,
        .ceil,
        .round,
        .trunc_float,
        .neg,
        .neg_optimized,
        .is_null,
        .is_non_null,
        .is_null_ptr,
        .is_non_null_ptr,
        .is_err,
        .is_non_err,
        .is_err_ptr,
        .is_non_err_ptr,
        .ret,
        .ret_safe,
        .ret_load,
        .is_named_enum_value,
        .tag_name,
        .error_name,
        .cmp_lte_errors_len,
        .set_err_return_trace,
        .c_va_end,
        => count(&candidates, &unused, @backingInt(data.un_op)),
        .atomic_load => count(&candidates, &unused, @backingInt(data.atomic_load.ptr)),
        .prefetch => count(&candidates, &unused, @backingInt(data.prefetch.ptr)),
        .reduce, .reduce_optimized => count(&candidates, &unused, @backingInt(data.reduce.operand)),
        // The others define both words.
        else => for (@as(*const [2]u32, @ptrCast(data))) |word| count(&candidates, &unused, word),
    };
    // The value around a part comes first in the list.
    for (results.places.keys(), results.places.values()) |inst, place| {
        if (place.user != place.ret and !candidates.isSet(@backingInt(place.user))) candidates.unset(@backingInt(inst));
    }
    var index = results.places.count();
    while (index > 0) {
        index -= 1;
        if (!candidates.isSet(@backingInt(results.places.keys()[index]))) results.places.swapRemoveAt(index);
    }
}

fn count(candidates: *std.bit_set.Dynamic, unused: *std.bit_set.Dynamic, word: u32) void {
    const ref: Air.Inst.Ref = @fromBackingInt(word);
    const index = @backingInt(ref.toIndexAllowNone() orelse return);
    if (index >= candidates.capacity() or !candidates.isSet(index)) return;
    if (unused.isSet(index)) unused.unset(index) else candidates.unset(index);
}

/// Where in the result to build `inst` now, or `null` if it gets a slot.
pub fn build(results: *ResultPlaces, cg: *CodeGen, inst: Air.Inst.Index) ?u31 {
    if (results.places.count() == 0) return null;
    const place = results.places.getPtr(inst) orelse return null;
    // No body is generated twice. A second try starts with a new `CodeGen`.
    assert(!place.is_built);
    if (!results.isFree(cg, place.ret)) return null;
    place.is_built = true;
    return place.off;
}

/// Whether nothing is in the memory of the result but parts of the value that `ret` returns.
fn isFree(results: *const ResultPlaces, cg: *CodeGen, ret: Air.Inst.Index) bool {
    if (results.has_single_ret) return true;
    for (results.places.keys(), results.places.values()) |inst, place| {
        if (!place.is_built or place.ret == ret) continue;
        // It is not there either if this code is in another branch.
        const tracking = cg.inst_tracking.getPtr(inst) orelse continue;
        if (tracking.short != .dead) return false;
    }
    return true;
}

pub fn isBuilt(results: *const ResultPlaces, ref: Air.Inst.Ref) bool {
    if (results.places.count() == 0) return false;
    const place = results.places.get(ref.toIndexAllowNone() orelse return false) orelse return false;
    return place.is_built;
}

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const Air = @import("../../Air.zig");
const CodeGen = @import("CodeGen.zig");
const Type = @import("../../Type.zig");
const codegen = @import("../../codegen.zig");
