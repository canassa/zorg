//! Follows which slots have the same bytes as other slots, for `Slots.reuse`.
//!
//! Values with several parts, like error unions, go through several slots on their way. A load from a copy reads
//! the first slot instead, as long as neither of them was written after the copy. The copy is not needed any more
//! if this happens to all of its loads. Only slots without an address can be here, so calls and other memory
//! accesses do not write them.

const SlotCopies = @This();

pairs: [max]Pair = undefined,
len: u8 = 0,

const max = 12;

pub const Range = struct {
    frame: u32,
    off: i32,
    /// All of the slot if this is 0.
    size: u32,

    fn end(range: Range) i64 {
        return @as(i64, range.off) + range.size;
    }

    fn overlaps(a: Range, b: Range) bool {
        return a.frame == b.frame and (a.size == 0 or b.size == 0 or a.off < b.end() and b.off < a.end());
    }

    fn contains(a: Range, b: Range) bool {
        return a.frame == b.frame and a.off <= b.off and a.end() >= b.end();
    }
};

/// The bytes at `copy` are the same as those at `source`. Both have the same size.
const Pair = struct {
    copy: Range,
    source: Range,
};

/// Where the bytes came from, if they are a copy.
pub fn sourceOf(copies: *const SlotCopies, read: Range) ?Range {
    if (read.size == 0) return null;
    for (copies.pairs[0..copies.len]) |pair| {
        if (pair.copy.contains(read)) return .{ .frame = pair.source.frame, .off = pair.source.off + (read.off - pair.copy.off), .size = read.size };
    }
    return null;
}

pub fn write(copies: *SlotCopies, written: Range) void {
    var i: usize = 0;
    while (i < copies.len) {
        const pair = copies.pairs[i];
        if (pair.copy.overlaps(written) or pair.source.overlaps(written)) copies.remove(i) else i += 1;
    }
}

/// `write` has to run for `copy` first.
pub fn add(copies: *SlotCopies, copy: Range, source: Range) void {
    const first = copies.sourceOf(source) orelse source;
    if (first.overlaps(copy)) return;
    // The oldest one goes away if there are too many.
    if (copies.len == max) copies.remove(0);
    copies.pairs[copies.len] = .{ .copy = copy, .source = first };
    copies.len += 1;
}

/// Keeps what is so on both paths.
pub fn merge(copies: *SlotCopies, other: *const SlotCopies) void {
    var i: usize = 0;
    while (i < copies.len) {
        const pair = copies.pairs[i];
        const source = other.sourceOf(pair.copy);
        if (source == null or !std.meta.eql(source.?, pair.source)) copies.remove(i) else i += 1;
    }
}

/// The others stay in order.
fn remove(copies: *SlotCopies, index: usize) void {
    copies.len -= 1;
    for (index..copies.len) |i| copies.pairs[i] = copies.pairs[i + 1];
}

const std = @import("std");
