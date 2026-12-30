//! A way around a fault of LLVM's x86 backend (seen in LLVM 21 and 22).
//!
//! If an integer of `len` bits is reinterpreted as `<len x i1>` and that is extended to elements of 8 to 64 bits, or
//! decides a `select` of such elements, `combineToExtendBoolVectorInReg` repeats the integer in a vector register and
//! picks one part of it for each element. For an integer that is longer than an element this is right only if it is as long
//! as a whole number of elements and that number divides the bits of an element. If not, elements follow the bit of
//! another element, or LLVM stops with "Unexpected integer scale".
//!
//! Which elements the bits decide about is not known where the vector is made, so the length alone counts: of the lengths
//! over 8, only 16, 32 and 64 are right for all elements. With AVX-512, LLVM has registers for such vectors and does not
//! get there.
//!
//! For the other lengths the vector comes from a comparison, which this code of LLVM does not look at: every element gets
//! the byte that has its bit, the other bits are cleared, and the rest is compared with zero.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Builder = std.zig.llvm.Builder;

const FuncGen = @import("FuncGen.zig");

/// `ty` is `<len x i1>` with a length for which LLVM can go wrong.
fn isAffected(fg: *const FuncGen, ty: Builder.Type) bool {
    const o = fg.object;
    const cpu = &o.zcu.getTarget().cpu;
    if (!cpu.arch.isX86() or cpu.has(.x86, .avx512f)) return false;
    if (!ty.isVector(&o.builder) or ty.scalarType(&o.builder) != .i1) return false;
    return switch (ty.vectorLen(&o.builder)) {
        0...8, 16, 32, 64 => false,
        else => true,
    };
}

fn byteCount(len: u32) u32 {
    return std.math.divCeil(u32, len, 8) catch unreachable;
}

/// Reinterprets the bits of `operand` as `ty`, or returns null if a normal `bitcast` is right.
pub fn fromBits(fg: *FuncGen, operand: Builder.Value, ty: Builder.Type) Allocator.Error!?Builder.Value {
    if (!isAffected(fg, ty) or operand.typeOfWip(&fg.wip) == ty) return null;
    const b = &fg.object.builder;
    const len = ty.vectorLen(b);
    const bits = try fg.wip.cast(.bitcast, operand, try b.intType(@intCast(len)), "");
    const extended = try fg.wip.cast(.zext, bits, try b.intType(@intCast(8 * byteCount(len))), "");
    const bytes = try fg.wip.cast(.bitcast, extended, try b.vectorType(.normal, byteCount(len), .i8), "");
    return try fromBytes(fg, bytes, ty);
}

/// Loads a `ty`, or returns null if a normal load is right. LLVM can turn a load of `<len x i1>` into a `bitcast` of an
/// integer that was stored there before, which is how a call passes such a vector.
pub fn load(
    fg: *FuncGen,
    access_kind: Builder.MemoryAccessKind,
    ty: Builder.Type,
    ptr: Builder.Value,
    ptr_align: Builder.Alignment,
) Allocator.Error!?Builder.Value {
    if (!isAffected(fg, ty)) return null;
    const b = &fg.object.builder;
    const bytes_ty = try b.vectorType(.normal, byteCount(ty.vectorLen(b)), .i8);
    return try fromBytes(fg, try fg.wip.load(access_kind, bytes_ty, ptr, ptr_align, ""), ty);
}

fn fromBytes(fg: *FuncGen, bytes: Builder.Value, ty: Builder.Type) Allocator.Error!Builder.Value {
    const b = &fg.object.builder;
    const gpa = fg.object.gpa;
    const len = ty.vectorLen(b);

    const vals = try gpa.alloc(Builder.Constant, len);
    defer gpa.free(vals);

    for (vals, 0..) |*val, i| val.* = try b.intConst(.i32, i / 8);
    const indices = try b.vectorConst(try b.vectorType(.normal, len, .i32), vals);
    for (vals, 0..) |*val, i| val.* = try b.intConst(.i8, @as(i8, @bitCast(@as(u8, 1) << @intCast(i % 8))));
    const elems_ty = try b.vectorType(.normal, len, .i8);
    const single_bits = try b.vectorConst(elems_ty, vals);

    const poison = try b.poisonValue(bytes.typeOfWip(&fg.wip));
    const elems = try fg.wip.shuffleVector(bytes, poison, indices.toValue(), "");
    const masked = try fg.wip.bin(.@"and", elems, single_bits.toValue(), "");
    return fg.wip.icmp(.ne, masked, try b.zeroInitValue(elems_ty), "");
}
