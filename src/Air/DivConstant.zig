//! Divisions of integers by a constant as multiplications and shifts, for `Legalize`. A division takes the CPU three to
//! ten times as long.
//!
//! `x / d` is `x * m >> k` if `m` is a bit larger than `2^k / d`, as LLVM does it in `TargetLowering::BuildUDIV` and
//! `BuildSDIV` (Granlund and Montgomery, "Division by Invariant Integers using Multiplication").

pub const Replacement = union(enum) { shr: Air.Inst.Data, bit_and: Air.Inst.Data, block: Air.Inst.Data };

/// What to replace a division or remainder of integers of at most 64 bits with. Returns `null` if it stays as it is.
pub fn replacement(l: *Legalize, orig_inst: Air.Inst.Index) Legalize.Error!?Replacement {
    const pt = l.pt;
    const zcu = pt.zcu;
    const bin_op = l.air_instructions.items(.data)[@backingInt(orig_inst)].bin_op;
    const ty = l.typeOf(bin_op.lhs);
    if (ty.zigTypeTag(zcu) != .int) return null;
    const info = ty.intInfo(zcu);
    if (info.bits == 0 or info.bits > 64) return null;
    const divisor_val: Value = .fromInterned(bin_op.rhs.toInterned() orelse return null);
    if (divisor_val.isUndef(zcu)) return null;
    // Dead code of an inlined function may divide by zero.
    const divisor: i128 = switch (info.signedness) {
        .unsigned => divisor_val.toUnsignedInt(zcu),
        .signed => divisor_val.toSignedInt(zcu),
    };
    const operation: Operation = switch (l.air_instructions.items(.tag)[@backingInt(orig_inst)]) {
        else => unreachable,
        .div_trunc, .div_exact => .{ .is_floor = false, .is_remainder = false },
        .div_floor => .{ .is_floor = true, .is_remainder = false },
        .rem => .{ .is_floor = false, .is_remainder = true },
        .mod => .{ .is_floor = true, .is_remainder = true },
    };
    if (divisor == 0 or divisor == -1 or operation.is_floor and divisor < 0) return null;

    var inst_buf: [16]Air.Inst.Index = undefined;
    try l.air_instructions.ensureUnusedCapacity(zcu.gpa, inst_buf.len);
    var block: Legalize.Block = .init(&inst_buf);
    var b: Builder = .{ .l = l, .block = &block, .ty = ty, .bits = info.bits };
    // These are one instruction, without a block that the backend has to save and restore its state for.
    if (info.signedness == .unsigned and divisor != 1 and std.math.isPowerOfTwo(@as(u64, @intCast(divisor)))) return if (operation.is_remainder)
        .{ .bit_and = .{ .bin_op = .{ .lhs = bin_op.lhs, .rhs = try b.int(ty, divisor - 1) } } }
    else
        .{ .shr = .{ .bin_op = .{ .lhs = bin_op.lhs, .rhs = try b.shiftAmount(ty, @ctz(divisor)) } } };
    const result = if (divisor == 1)
        if (operation.is_remainder) try b.int(ty, 0) else bin_op.lhs
    else if (info.signedness == .unsigned)
        try b.unsigned(bin_op.lhs, @intCast(divisor), operation)
    else
        try b.signed(bin_op.lhs, @intCast(divisor), operation);
    block.addBr(l, orig_inst, result);
    _ = block.stealRemainingCapacity();
    return .{ .block = .{ .ty_pl = .{ .ty = ty, .payload = try l.addBlockBody(block.body()) } } };
}

const Operation = struct { is_floor: bool, is_remainder: bool };

const Builder = struct {
    l: *Legalize,
    block: *Legalize.Block,
    ty: Type,
    bits: u16,

    fn unsigned(b: *Builder, x: Ref, divisor: u64, operation: Operation) Legalize.Error!Ref {
        // The largest divisors fit once at most.
        if (divisor > @as(u64, std.math.maxInt(u64)) >> @intCast(65 - b.bits)) {
            const fits = b.binary(.cmp_gte, x, try b.int(b.ty, divisor));
            const quotient = b.cast(.int_cast, b.ty, b.block.addBitCast(b.l, .u1, fits));
            return if (operation.is_remainder) b.remainder(x, quotient, divisor) else quotient;
        }
        const magic: Magic = .init(divisor, b.bits);
        const quotient = if (magic.factor <= std.math.maxInt(u64))
            try b.product(x, magic, .unsigned)
        else if (divisor & 1 == 0) even: {
            // The factor of the odd part is small enough for what is left of `x`.
            const zeros: u6 = @intCast(@ctz(divisor));
            break :even try b.product(try b.shr(b.ty, x, zeros), .init(divisor >> zeros, b.bits - zeros), .unsigned);
        } else large: {
            // `x * factor` would have 65 upper bits: `high + x`, but the sum may overflow.
            assert(b.bits == 64);
            const high = try b.product(x, .{ .factor = magic.factor - (1 << 64), .shift = 64 }, .unsigned);
            const half = try b.shr(b.ty, b.binary(.sub_wrap, x, high), 1);
            break :large try b.shr(b.ty, b.binary(.add_wrap, half, high), magic.shift - 65);
        };
        return if (operation.is_remainder) b.remainder(x, quotient, divisor) else quotient;
    }

    fn signed(b: *Builder, x: Ref, divisor: i64, operation: Operation) Legalize.Error!Ref {
        const magnitude = @abs(divisor);
        // -1 if `x` is negative, or else 0.
        const sign = try b.shr(b.ty, x, b.bits - 1);
        if (std.math.isPowerOfTwo(magnitude)) {
            // A shift rounds down.
            const rounded = if (operation.is_floor) x else b.binary(.add_wrap, x, b.binary(.bit_and, sign, try b.int(b.ty, magnitude - 1)));
            if (operation.is_remainder) return if (operation.is_floor)
                b.binary(.bit_and, x, try b.int(b.ty, magnitude - 1))
            else
                b.binary(.sub_wrap, x, b.binary(.bit_and, rounded, try b.int(b.ty, -@as(i128, magnitude))));
            const quotient = try b.shr(b.ty, rounded, std.math.log2_int(u64, magnitude));
            return if (divisor < 0) b.binary(.sub_wrap, try b.int(b.ty, 0), quotient) else quotient;
        }
        const magic: Magic = .init(magnitude, b.bits - 1);
        if (operation.is_floor) {
            // `x` or `-1 - x`, whichever is not negative, and the same back.
            const quotient = b.binary(.xor, try b.product(b.binary(.xor, x, sign), magic, .signed), sign);
            return if (operation.is_remainder) b.remainder(x, quotient, divisor) else quotient;
        }
        // Rounded down, so one too little for negative numbers.
        const product_down = try b.product(x, magic, .signed);
        const quotient = if (divisor < 0) b.binary(.sub_wrap, sign, product_down) else b.binary(.sub_wrap, product_down, sign);
        return if (operation.is_remainder) b.remainder(x, quotient, divisor) else quotient;
    }

    /// `x * magic.factor >> magic.shift`, rounded down.
    fn product(b: *Builder, x: Ref, magic: Magic, signedness: std.lang.Signedness) Legalize.Error!Ref {
        const pt = b.l.pt;
        const x_bits = b.bits;
        if (x_bits <= 32 and magic.factor < @as(u128, 1) << @intCast(64 - x_bits)) {
            const wide_ty = try pt.intType(signedness, 64);
            const wide = b.binary(.mul_wrap, b.cast(.int_cast, wide_ty, x), try b.int(wide_ty, magic.factor));
            return b.cast(.trunc, b.ty, try b.shr(wide_ty, wide, magic.shift));
        }
        // Only the upper limb of the product, so it has to have the whole quotient.
        const missing = 64 -| magic.shift;
        const factor = magic.factor << @intCast(missing);
        const rest = magic.shift + missing - 64;
        const wide_ty = try pt.intType(signedness, 128);
        const limb_ty = try pt.intType(signedness, 64);
        // An `i64` can not have the largest factors: `x * (factor - 2^64)` is less by `x` in the upper limb.
        const is_large = signedness == .signed and factor > std.math.maxInt(i64);
        const constant = @as(i128, @intCast(factor)) - if (is_large) @as(i128, 1) << 64 else 0;
        const wide = b.binary(.mul_wrap, b.cast(.int_cast, wide_ty, x), try b.int(wide_ty, constant));
        var high = b.cast(.trunc, limb_ty, try b.shr(wide_ty, wide, 64));
        if (is_large) high = b.binary(.add_wrap, high, if (x_bits == 64) x else b.cast(.int_cast, limb_ty, x));
        if (rest > 0) high = try b.shr(limb_ty, high, rest);
        return if (x_bits == 64) high else b.cast(.trunc, b.ty, high);
    }

    fn remainder(b: *Builder, x: Ref, quotient: Ref, divisor: i128) Legalize.Error!Ref {
        return b.binary(.sub_wrap, x, b.binary(.mul_wrap, quotient, try b.int(b.ty, divisor)));
    }

    fn binary(b: *Builder, tag: Air.Inst.Tag, lhs: Ref, rhs: Ref) Ref {
        return b.block.addBinOp(b.l, tag, lhs, rhs).toRef();
    }

    fn cast(b: *Builder, tag: Air.Inst.Tag, ty: Type, operand: Ref) Ref {
        return b.block.addTyOp(b.l, tag, ty, operand).toRef();
    }

    fn shr(b: *Builder, ty: Type, x: Ref, amount: u16) Legalize.Error!Ref {
        return b.binary(.shr, x, try b.shiftAmount(ty, amount));
    }

    fn shiftAmount(b: *Builder, ty: Type, amount: u16) Legalize.Error!Ref {
        const pt = b.l.pt;
        return b.int(try pt.intType(.unsigned, Type.smallestUnsignedBits(ty.intInfo(pt.zcu).bits - 1)), amount);
    }

    fn int(b: *Builder, ty: Type, value: anytype) Legalize.Error!Ref {
        return Air.internedToRef((try b.l.pt.intValue(ty, value)).toIntern());
    }
};

/// `x / d` is `x * factor >> shift` for every `x` from 0 up to `2^bits`, without that. For the negative ones down to
/// `-2^bits` it is one less, as a shift rounds down.
const Magic = struct {
    factor: u128,
    shift: u8,

    /// The smallest `shift` from `bits` up. The factor has one bit more than `x` at most. A `divisor` of
    /// more than 2^63 could need a larger shift.
    ///
    /// With `error = factor * d - 2^shift`, the product is `x / d + x * error / (d * 2^shift)`. The second part must
    /// not reach the next multiple of `1 / d`, so `x * error <= 2^shift`.
    fn init(divisor: u64, bits: u16) Magic {
        assert(!std.math.isPowerOfTwo(divisor) and divisor < 1 << 63);
        for (0..64) |extra| {
            const shift: u8 = @intCast(bits + extra);
            const power = @as(u128, 1) << @intCast(shift);
            const factor = power / divisor + 1;
            if (factor * divisor - power <= @as(u128, 1) << @intCast(extra)) return .{ .factor = factor, .shift = shift };
        }
        unreachable;
    }
};

test Magic {
    const divisors: []const u64 = &.{ 3, 5, 6, 7, 9, 10, 11, 12, 13, 25, 100, 127, 625, 641, 1000, 6700417, std.math.maxInt(u32), (1 << 32) + 1, std.math.maxInt(u63), (1 << 63) + 1, std.math.maxInt(u64) - 1, std.math.maxInt(u64) };
    for (divisors) |divisor| for (2..65) |bits| {
        const max = @as(u64, std.math.maxInt(u64)) >> @intCast(64 - bits);
        if (divisor > max or divisor > 1 << 63) continue;
        const magic: Magic = .init(divisor, @intCast(bits));
        try std.testing.expect(magic.factor <= @as(u128, 1) << @intCast(bits + 1));
        // The largest numbers with every remainder that matters.
        const last = max - max % divisor;
        for ([_]u64{ 0, 1, divisor - 1, divisor, last - 1, last, max - 1, max, max / 2 }) |x| {
            try std.testing.expectEqual(x / divisor, @as(u64, @intCast(@as(u256, x) * magic.factor >> magic.shift)));
        }
    };
}

const std = @import("std");
const assert = std.debug.assert;

const Air = @import("../Air.zig");
const Legalize = @import("Legalize.zig");
const Type = @import("../Type.zig");
const Value = @import("../Value.zig");
const Ref = Air.Inst.Ref;
