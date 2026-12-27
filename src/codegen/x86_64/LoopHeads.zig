//! Finds the innermost loops of finished MIR, so that `Emit` or `Relax` can align them.
//!
//! The processor fetches code in blocks of 32 bytes, and caches it, decoded, by lines of 64. How many
//! of them a short loop touches depends on its address, which any change to the code before it moves.

/// Start of a loop, and so also of the function which has one: `Relax` only knows offsets in the function.
pub const alignment: InternPool.Alignment = .@"64";
/// The most bytes that aligning one loop adds.
pub const max_padding = alignment.toByteUnits().? - 1;

/// Instructions of a loop that run one after the other. It is entered at the first one, or a jump leaves
/// it before the end.
pub const Block = struct {
    start: Mir.Inst.Index,
    /// The first instruction behind it.
    end: Mir.Inst.Index,
    is_head: bool,
};

/// The blocks to align, in order: only those at the start of a loop, or also those in a loop behind a jump
/// that is always taken, where padding costs no time. `jumps` are all jumps. Owned by the caller.
pub fn find(gpa: Allocator, insts: Slice, jumps: []const Jumps.Jump, which: enum { heads, all }) Allocator.Error![]const Block {
    const tags = insts.items(.tag);
    const ops = insts.items(.ops);
    const datas = insts.items(.data);

    // `ColdPaths` puts cold code after the last return. A jump from there goes back to where the
    // cold code came from, which is not a loop.
    const last_ret = std.mem.lastIndexOfScalar(Mir.Inst.Tag, tags, .ret) orelse 0;

    var loops: std.ArrayList(Loop) = .empty;
    defer loops.deinit(gpa);
    for (jumps) |x| {
        if (x.to > x.from or (x.from > last_ret and x.to < last_ret)) continue;
        try loops.append(gpa, .{ .head = x.to, .end = x.from });
    }
    std.mem.sortUnstable(Loop, loops.items, {}, Loop.lessThan);

    var blocks: std.ArrayList(Block) = .empty;
    defer blocks.deinit(gpa);
    var last_start: ?Mir.Inst.Index = null;
    for (loops.items, 1..) |loop, next| {
        // The last jump to a head comes last. If the next head is in the loop, there is one inside.
        if (next < loops.items.len and loops.items[next].head <= loop.end) continue;
        const start = startOfLine(insts, loop.head);
        // The jumps to a head that end before another one starts.
        if (last_start == start) continue;
        last_start = start;
        // These loops do not overlap, so this is linear.
        var block: ?Block = .{ .start = start, .end = undefined, .is_head = true };
        for (loop.head..loop.end + 1) |i| {
            const index: Mir.Inst.Index = @intCast(i);
            const is_last = endsCode(insts, index);
            const repeats = isJump(tags[index], ops[index]) and datas[index].inst.inst == loop.head;
            if (!is_last and !repeats) continue;
            if (block) |*b| {
                b.end = index + 1;
                try blocks.append(gpa, b.*);
                block = null;
            }
            if (which == .heads) break;
            if (is_last and index < loop.end) block = .{ .start = index + 1, .end = undefined, .is_head = false };
        }
    }
    return blocks.toOwnedSlice(gpa);
}

/// Whether the next instruction can only be reached with a jump.
fn endsCode(insts: Slice, index: Mir.Inst.Index) bool {
    return switch (insts.items(.tag)[index]) {
        .ret, .ud => true,
        .j => insts.items(.ops)[index] != .inst or isUnconditional(insts, index),
        else => false,
    };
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

test find {
    const gpa = std.testing.allocator;
    var insts: std.MultiArrayList(Mir.Inst) = .empty;
    defer insts.deinit(gpa);
    const code: Mir.Inst = .{ .tag = .nop, .ops = .none, .data = undefined };
    const ret: Mir.Inst = .{ .tag = .ret, .ops = .none, .data = undefined };
    const empty: Mir.Inst = .{ .tag = .pseudo, .ops = .pseudo_dead_none, .data = undefined };
    for ([_]Mir.Inst{
        code,
        // 1: a loop with two loops in it
        code,
        empty,
        // 3: the first one, with a jump back in the middle and another block
        code,
        jump(._z, 3),
        code,
        jump(._mp, 9),
        code,
        jump(._z, 9),
        // 9
        code,
        jump(._mp, 3),
        // 11: the second one
        code,
        jump(._nz, 11),
        jump(._nz, 1),
        ret,
        // 15: cold code
        code,
        jump(._mp, 5),
    }) |inst| try insts.append(gpa, inst);

    var jumps: std.ArrayList(Jumps.Jump) = .empty;
    defer jumps.deinit(gpa);
    try Jumps.list(gpa, insts.slice(), &jumps);
    const all = try find(gpa, insts.slice(), jumps.items, .all);
    defer gpa.free(all);
    try std.testing.expectEqualSlices(Block, &.{
        .{ .start = 2, .end = 5, .is_head = true },
        .{ .start = 7, .end = 11, .is_head = false },
        .{ .start = 11, .end = 13, .is_head = true },
    }, all);
    const heads = try find(gpa, insts.slice(), jumps.items, .heads);
    defer gpa.free(heads);
    try std.testing.expectEqualSlices(Block, &.{ all[0], all[2] }, heads);
}

test "a loop that tests its condition again at the end" {
    const gpa = std.testing.allocator;
    var insts: std.MultiArrayList(Mir.Inst) = .empty;
    defer insts.deinit(gpa);
    const code: Mir.Inst = .{ .tag = .nop, .ops = .none, .data = undefined };
    for ([_]Mir.Inst{
        // The old header, which `continue` still jumps to.
        code,
        jump(._z, 9),
        // 2: the body
        code,
        jump(._z, 6),
        code,
        jump(._mp, 0),
        // 6
        code,
        code,
        jump(._nz, 2),
        // 9
        .{ .tag = .ret, .ops = .none, .data = undefined },
    }) |inst| try insts.append(gpa, inst);
    var jumps: std.ArrayList(Jumps.Jump) = .empty;
    defer jumps.deinit(gpa);
    try Jumps.list(gpa, insts.slice(), &jumps);
    const blocks = try find(gpa, insts.slice(), jumps.items, .all);
    defer gpa.free(blocks);
    try std.testing.expectEqualSlices(Block, &.{
        .{ .start = 2, .end = 6, .is_head = true },
        .{ .start = 6, .end = 9, .is_head = false },
    }, blocks);
}

fn jump(fixes: Mir.Inst.Fixes, target: Mir.Inst.Index) Mir.Inst {
    return .{ .tag = .j, .ops = .inst, .data = .{ .inst = .{ .fixes = fixes, .inst = target } } };
}

const Slice = std.MultiArrayList(Mir.Inst).Slice;

const Allocator = std.mem.Allocator;
const InternPool = @import("../../InternPool.zig");
const isJump = Jumps.isJump;
const isUnconditional = Jumps.isUnconditional;
const JumpDistance = @import("JumpDistance.zig");
const Jumps = @import("Jumps.zig");
const Mir = @import("Mir.zig");
const std = @import("std");
