//! How to split the copy of a value so that each load reads what one store wrote.
//!
//! A value of more than 8 bytes is usually written one field at a time, and
//! its tag last. A load that spans several of those stores cannot take its data
//! from the store buffer: it waits until all of them are in the cache, which
//! costs more than 10 cycles. Loads of whole fields never wait, no matter how
//! large the store was. The history of a value is often in another function,
//! so the split depends only on its type.
//!
//! A part that fits in a general purpose register is one piece, because values
//! of its type are moved through such a register, whatever they contain.
//!
//! The pieces cover the whole value. Zig does not say what padding holds, but
//! programs hash and compare the bytes of zeroed memory that has typed values in
//! it. Without the padding, a copy on the stack picks up what was there before.
//! Padding is a piece of its own: a load of a field and the padding behind it
//! would wait for the store of the field.

pieces: [2 * max_pieces + 1]Piece,
len: u8,
/// Whether the type does not say how the value was written: there is a block or a union in it.
is_guess: bool = false,

pub const Piece = struct {
    off: u32,
    /// Not always a size that one instruction can copy.
    size: u32,
};

/// Without the padding. Beyond this many pieces, waiting is not slower than all the copies.
const max_pieces = 8;
/// Larger parts are blocks. They are copied with the widest moves.
const max_split_size = 8 * max_pieces;

/// Returns `null` when nothing is gained over copying all the bytes at once.
pub fn init(ty: Type, zcu: *Zcu) ?CopyLayout {
    var layout: CopyLayout = .{ .pieces = undefined, .len = 0 };
    layout.add(ty, 0, zcu) catch |err| switch (err) {
        error.TooManyPieces => return null,
    };
    if (layout.len <= 1) return null;
    layout.addPadding(@intCast(ty.abiSize(zcu)));
    return layout;
}

pub fn slice(layout: *const CopyLayout) []const Piece {
    return layout.pieces[0..layout.len];
}

const Error = error{TooManyPieces};

fn add(layout: *CopyLayout, ty: Type, off: u64, zcu: *Zcu) Error!void {
    const size = ty.abiSize(zcu);
    if (size == 0) return;
    if (size <= 8 and std.math.isPowerOfTwo(size)) return layout.append(off, size);
    switch (ty.zigTypeTag(zcu)) {
        .int, .@"enum", .pointer => try layout.addWords(off, size),
        .optional => {
            const payload_ty = ty.optionalChild(zcu);
            if (ty.optionalReprIsPayload(zcu)) return layout.add(payload_ty, off, zcu);
            try layout.addTagged(payload_ty, off, off + payload_ty.abiSize(zcu), 1, zcu);
        },
        .error_union => {
            const payload_ty = ty.errorUnionPayload(zcu);
            try layout.addTagged(
                payload_ty,
                off + codegen.errUnionPayloadOffset(payload_ty, zcu),
                off + codegen.errUnionErrorOffset(payload_ty, zcu),
                Type.anyerror.abiSize(zcu),
                zcu,
            );
        },
        .@"union" => switch (ty.containerLayout(zcu)) {
            .auto => {
                // Any field can be active, so there is no better guess than words.
                layout.is_guess = true;
                const union_layout = ty.unionGetLayout(zcu);
                if (union_layout.tag_size > 0)
                    try layout.append(off + union_layout.tagOffset(), union_layout.tag_size);
                try layout.addWords(off + union_layout.payloadOffset(), union_layout.payload_size);
            },
            .@"extern", .@"packed" => try layout.addWords(off, size),
        },
        .@"struct" => switch (ty.containerLayout(zcu)) {
            .auto, .@"extern" => {
                if (size > max_split_size) return error.TooManyPieces;
                for (0..ty.structFieldCount(zcu)) |field_index| {
                    if (ty.structFieldIsComptime(field_index, zcu)) continue;
                    try layout.add(
                        ty.fieldType(field_index, zcu),
                        off + ty.structFieldOffset(field_index, zcu),
                        zcu,
                    );
                }
            },
            .@"packed" => try layout.addWords(off, size),
        },
        .array => {
            const elem_ty = ty.childType(zcu);
            const elem_size = elem_ty.abiSize(zcu);
            // Arrays of small elements are mostly written by larger copies.
            if (elem_size < 4) return layout.append(off, size);
            if (size > max_split_size) return error.TooManyPieces;
            for (0..@intCast(ty.arrayLenIncludingSentinel(zcu))) |elem_index|
                try layout.add(elem_ty, off + elem_index * elem_size, zcu);
        },
        else => try layout.append(off, size),
    }
}

/// The tag is a piece of its own even when the payload is a block.
fn addTagged(
    layout: *CopyLayout,
    payload_ty: Type,
    payload_off: u64,
    tag_off: u64,
    tag_size: u64,
    zcu: *Zcu,
) Error!void {
    try layout.append(tag_off, tag_size);
    const payload_start = layout.len;
    layout.add(payload_ty, payload_off, zcu) catch |err| switch (err) {
        error.TooManyPieces => {
            layout.len = payload_start;
            try layout.append(payload_off, payload_ty.abiSize(zcu));
        },
    };
}

fn addWords(layout: *CopyLayout, off: u64, size: u64) Error!void {
    if (size > max_split_size) return layout.append(off, size);
    var word_off: u64 = 0;
    while (word_off < size) : (word_off += 8) try layout.append(off + word_off, @min(size - word_off, 8));
}

fn append(layout: *CopyLayout, off: u64, size: u64) Error!void {
    if (size == 0) return;
    if (layout.len == max_pieces) return error.TooManyPieces;
    if (size > 8) layout.is_guess = true;
    layout.pieces[layout.len] = .{ .off = @intCast(off), .size = @intCast(size) };
    layout.len += 1;
}

/// Sorts the pieces and fills the gaps between them.
fn addPadding(layout: *CopyLayout, size: u32) void {
    const parts = layout.*;
    var sorted = parts.pieces;
    std.mem.sortUnstable(Piece, sorted[0..parts.len], {}, struct {
        fn lessThan(_: void, lhs: Piece, rhs: Piece) bool {
            return lhs.off < rhs.off;
        }
    }.lessThan);
    layout.len = 0;
    var end: u32 = 0;
    for (sorted[0..parts.len]) |piece| {
        layout.appendGap(end, piece.off);
        layout.pieces[layout.len] = piece;
        layout.len += 1;
        end = piece.off + piece.size;
    }
    layout.appendGap(end, size);
}

fn appendGap(layout: *CopyLayout, start: u32, end: u32) void {
    assert(start <= end); // the parts of a value do not overlap
    if (start == end) return;
    layout.pieces[layout.len] = .{ .off = start, .size = end - start };
    layout.len += 1;
}

const codegen = @import("../../codegen.zig");
const std = @import("std");
const assert = std.debug.assert;
const Type = @import("../../Type.zig");
const Zcu = @import("../../Zcu.zig");

const CopyLayout = @This();
