//! Finds the innermost loops of finished MIR, so that `Emit` can align where they start.
//!
//! The processor fetches code in blocks of 32 bytes, and caches it, decoded, by lines of 64. How many
//! of them a short loop touches depends on its address, which any change to the code before it moves.

/// Start of a loop, and so also of the function which has one.
pub const alignment: InternPool.Alignment = .@"64";
/// The most bytes that aligning one loop adds.
pub const max_padding = alignment.toByteUnits().? - 1;

/// The instructions to align, in order. Owned by the caller.
pub fn find(gpa: Allocator, insts: Slice) Allocator.Error![]const Mir.Inst.Index {
    const tags = insts.items(.tag);
    const ops = insts.items(.ops);
    const datas = insts.items(.data);

    // `ColdPaths` puts cold code after the last return. A jump from there goes back to where the
    // cold code came from, which is not a loop.
    const last_ret = std.mem.lastIndexOfScalar(Mir.Inst.Tag, tags, .ret) orelse 0;

    var loops: std.ArrayList(Loop) = .empty;
    defer loops.deinit(gpa);
    for (tags, ops, datas, 0..) |tag, op, data, index| {
        if (!isJump(tag, op)) continue;
        const target = data.inst.inst;
        if (target > index or (index > last_ret and target < last_ret)) continue;
        try loops.append(gpa, .{ .head = target, .end = @intCast(index) });
    }
    std.mem.sortUnstable(Loop, loops.items, {}, Loop.lessThan);

    var heads: std.ArrayList(Mir.Inst.Index) = .empty;
    defer heads.deinit(gpa);
    for (loops.items, 1..) |loop, next| {
        // The last jump to a head comes last. If the next head is in the loop, there is one inside.
        if (next < loops.items.len and loops.items[next].head <= loop.end) continue;
        const start = startOfLine(insts, loop.head);
        // The jumps to a head that end before another one starts.
        if (heads.items.len > 0 and heads.items[heads.items.len - 1] == start) continue;
        try heads.append(gpa, start);
    }
    return heads.toOwnedSlice(gpa);
}

const Loop = struct {
    head: Mir.Inst.Index,
    end: Mir.Inst.Index,

    fn lessThan(_: void, a: Loop, b: Loop) bool {
        return if (a.head == b.head) a.end < b.end else a.head < b.head;
    }
};

/// The first of the instructions without code in front of `head`. With the padding after a line
/// number, a breakpoint on that line would be in the padding, which only runs before the loop.
fn startOfLine(insts: Slice, head: Mir.Inst.Index) Mir.Inst.Index {
    var start = head;
    while (start > 0 and JumpDistance.isEmpty(insts.items(.ops)[start - 1])) start -= 1;
    return start;
}

const Slice = std.MultiArrayList(Mir.Inst).Slice;

const Allocator = std.mem.Allocator;
const InternPool = @import("../../InternPool.zig");
const isJump = @import("Jumps.zig").isJump;
const JumpDistance = @import("JumpDistance.zig");
const Mir = @import("Mir.zig");
const std = @import("std");
