//! Moves code which is not expected to run, such as the panic calls of safety checks, behind the
//! end of the function, so that the code around it runs without a taken jump and lies closer together.
//!
//! With debug info, `moved_from` stays at the old place of a path and `moved_start` and `moved_end` are around the new
//! one. `Emit` needs them for the lines there, and for the scopes that are in more than one piece then.

pub const Path = struct {
    start: Mir.Inst.Index,
    end: Mir.Inst.Index,
    /// The last instruction does not return.
    diverges: bool,
    /// Code in front of the path, or in its end, needs a jump to where the path or the code behind it is now.
    /// Only with debug info. Without it, there is a dead instruction to replace.
    needs_jump_in: bool = false,
    needs_jump_out: bool = false,
};

/// Moves the `paths` which nothing runs into or out of. A path comes after
/// the paths inside it. Calls without arguments to the same function are kept once.
/// The function must not have inline assembly, whose labels this does not know.
pub fn move(
    gpa: Allocator,
    insts: *std.MultiArrayList(Mir.Inst),
    table: []Mir.Inst.Index,
    paths: []Path,
    known_calls: []DeadMoves.Call,
    /// Restores the unwind information after the epilogue changed it.
    cold_start: Mir.Inst,
    has_debug_info: bool,
) Allocator.Error!void {
    if (paths.len == 0) return;
    // Which instructions jumps go to.
    var targets: std.bit_set.Dynamic = try .initEmpty(gpa, if (has_debug_info) insts.len + 1 else 0);
    defer targets.deinit(gpa);
    if (has_debug_info) {
        for (insts.items(.tag), insts.items(.ops), insts.items(.data)) |tag, op, data|
            if (hasTarget(tag, op)) targets.set(data.inst.inst);
        for (table) |entry| targets.set(entry);
    }

    // Outer paths come first here, and take the ones inside them along.
    var first = paths.len;
    var index = paths.len;
    while (index > 0) {
        index -= 1;
        var path = paths[index];
        if (first < paths.len and path.start >= paths[first].start) continue;
        const next_moved = if (first < paths.len) paths[first].start else null;
        if (!(if (has_debug_info)
            detachWithDebugInfo(insts.slice(), &path, next_moved, &targets)
        else
            detach(insts.slice(), path, next_moved))) continue;
        first -= 1;
        paths[first] = path;
    }
    const moved = paths[first..];
    if (moved.len == 0) return;

    const old = insts.slice();
    // The new index of each instruction, and of the end.
    const map = try gpa.alloc(Mir.Inst.Index, old.len + 1);
    defer gpa.free(map);
    var new: std.MultiArrayList(Mir.Inst) = .empty;
    errdefer new.deinit(gpa);
    const added_max = 5;
    try new.ensureUnusedCapacity(gpa, old.len + 1 + if (has_debug_info) added_max * moved.len else 0);

    // The end of the last line has to stay behind all code.
    const old_end: Mir.Inst.Index = @intCast(old.len - @intFromBool(old.items(.ops)[old.len - 1] == .pseudo_dbg_end_none));
    var hot: Mir.Inst.Index = 0;
    for (moved, 0..) |path, number| {
        copy(&new, old, map, hot, path.start);
        if (path.needs_jump_in) new.appendAssumeCapacity(jumpTo(path.start));
        if (has_debug_info) new.appendAssumeCapacity(marker(.pseudo_dbg_moved_from_i, number));
        hot = path.end;
    }
    copy(&new, old, map, hot, old_end);
    new.appendAssumeCapacity(cold_start);

    var calls: std.array_hash_map.Auto(bits.NavOffset, Mir.Inst.Index) = .empty;
    defer calls.deinit(gpa);
    for (moved, 0..) |path, number| {
        if (has_debug_info) {
            // Calls stay apart, a trace has the line of each.
            new.appendAssumeCapacity(marker(.pseudo_dbg_moved_start_i, number));
            copy(&new, old, map, path.start, path.end);
            if (path.needs_jump_out) new.appendAssumeCapacity(jumpTo(path.end));
            new.appendAssumeCapacity(marker(.pseudo_dbg_moved_end_i, number));
            continue;
        }
        if (onlyCall(old, path)) |callee| {
            const gop = try calls.getOrPut(gpa, callee);
            if (gop.found_existing) {
                @memset(map[path.start..path.end], gop.value_ptr.*);
                continue;
            }
            gop.value_ptr.* = @intCast(new.len);
        }
        copy(&new, old, map, path.start, path.end);
    }
    copy(&new, old, map, old_end, @intCast(old.len));
    map[old.len] = @intCast(new.len);

    for (new.items(.tag), new.items(.ops), new.items(.data)) |tag, op, *data| if (hasTarget(tag, op)) {
        data.inst.inst = map[data.inst.inst];
    };
    for (table) |*entry| entry.* = map[entry.*];
    for (known_calls) |*call| call.inst = map[call.inst];
    insts.deinit(gpa);
    insts.* = new;
}

/// Makes sure that `path` is only reached by jumps and that nothing runs from its end into the
/// code behind it. Returns whether that is so. `next_moved` is where the next path that moves starts.
///
/// Dead instructions around the path can be the targets of jumps, and run into what is behind them.
fn detach(insts: Slice, path: Path, next_moved: ?Mir.Inst.Index) bool {
    const last = lastBefore(insts, path.end, path.start) orelse return false;
    const ends = switch (insts.items(.tag)[last]) {
        .call, .ud => path.diverges,
        else => last == path.end - 1 and isUnconditional(insts, last),
    };
    if (!ends and last == path.end - 1) return false;

    const previous = lastBefore(insts, path.start, 0) orelse return false;
    if (isUnconditional(insts, previous)) {
        if (previous != path.start - 1) setJump(insts, path.start - 1, path.start);
    } else {
        // `jcc end; path; end:` becomes `jncc path; end:`.
        if (previous != path.start - 1 or !isJump(insts, previous)) return false;
        const target = &insts.items(.data)[previous].inst.inst;
        if (target.* < path.end or lastBefore(insts, target.*, path.end) != null) return false;
        // The jump would now run into `end`, which must stay. It does not if a path without a
        // condition of its own starts there, such as that of a `try` of a known error.
        if (next_moved) |next| if (lastBefore(insts, next, path.end) == null) return false;
        Jumps.negate(insts, previous);
        target.* = path.start;
    }
    if (!ends) setJump(insts, path.end - 1, path.end);
    return true;
}

/// Like `detach`, but instructions that say something about the scopes, lines and variables can be anywhere.
/// They have no code, stay where they are and can be the targets of jumps.
fn detachWithDebugInfo(
    insts: Slice,
    path: *Path,
    next_moved: ?Mir.Inst.Index,
    targets: *const std.bit_set.Dynamic,
) bool {
    if (!isWhole(insts, path.*)) return false;
    const last = lastBefore(insts, path.end, path.start) orelse return false;
    // If this jump goes around the next path, it was negated and goes to that path now. Behind the path here, a jump to
    // its end would get there too.
    if (isJump(insts, last) and !isUnconditional(insts, last))
        if (next_moved) |next| if (lastBefore(insts, next, path.end) == null) return false;
    path.needs_jump_out = switch (insts.items(.tag)[last]) {
        .call, .ud => !path.diverges,
        else => !isUnconditional(insts, last) or isTarget(targets, last + 1, path.end),
    };

    const previous = lastBefore(insts, path.start, 0) orelse return false;
    const jumps_in_between = isTarget(targets, previous + 1, path.start);
    if (isUnconditional(insts, previous)) {
        path.needs_jump_in = jumps_in_between;
        return true;
    }
    if (jumps_in_between or !isJump(insts, previous)) return false;
    const target = &insts.items(.data)[previous].inst.inst;
    if (target.* < path.end or lastBefore(insts, target.*, path.end) != null) return false;
    if (next_moved) |next| if (lastBefore(insts, next, path.end) == null) return false;
    Jumps.negate(insts, previous);
    target.* = path.start;
    return true;
}

fn isTarget(targets: *const std.bit_set.Dynamic, start: Mir.Inst.Index, end: Mir.Inst.Index) bool {
    for (start..end) |index| if (targets.isSet(index)) return true;
    return false;
}

/// Whether each scope that starts in `path` ends there, and the other way around.
fn isWhole(insts: Slice, path: Path) bool {
    var depth: u32 = 0;
    for (insts.items(.ops)[path.start..path.end]) |op| switch (op) {
        .pseudo_dbg_enter_block_none, .pseudo_dbg_enter_inline_func => depth += 1,
        .pseudo_dbg_leave_block_none, .pseudo_dbg_leave_inline_func => {
            if (depth == 0) return false;
            depth -= 1;
        },
        .pseudo_dbg_prologue_end_none, .pseudo_dbg_epilogue_begin_line_column, .pseudo_dbg_end_none => return false,
        else => {},
    };
    return depth == 0;
}

/// Replaces a dead instruction.
fn setJump(insts: Slice, index: Mir.Inst.Index, target: Mir.Inst.Index) void {
    var mutable = insts;
    mutable.set(index, jumpTo(target));
}

fn jumpTo(target: Mir.Inst.Index) Mir.Inst {
    return .{ .tag = .j, .ops = .inst, .data = .{ .inst = .{ .fixes = ._mp, .inst = target } } };
}

fn marker(op: Mir.Inst.Ops, number: usize) Mir.Inst {
    return .{ .tag = .pseudo, .ops = op, .data = .{ .i = .{ .i = @intCast(number) } } };
}

/// The last instruction in `floor..end` which emits code.
fn lastBefore(insts: Slice, end: Mir.Inst.Index, floor: Mir.Inst.Index) ?Mir.Inst.Index {
    var index = end;
    while (index > floor) {
        index -= 1;
        if (!isEmpty(insts.items(.ops)[index])) return index;
    }
    return null;
}

fn isEmpty(op: Mir.Inst.Ops) bool {
    if (op == .pseudo_dead_none) return true;
    const debug_ops = comptime debug_ops: {
        @setEvalBranchQuota(20_000);
        var set: std.enums.EnumSet(Mir.Inst.Ops) = .empty;
        for (std.enums.values(Mir.Inst.Ops)) |debug_op|
            if (std.mem.startsWith(u8, @tagName(debug_op), "pseudo_dbg_")) set.insert(debug_op);
        break :debug_ops set;
    };
    return debug_ops.contains(op);
}

/// The callee if `path` is nothing but a call without arguments.
fn onlyCall(insts: Slice, path: Path) ?bits.NavOffset {
    const index = lastBefore(insts, path.end, path.start).?;
    if (insts.items(.tag)[index] != .call or insts.items(.ops)[index] != .nav) return null;
    if (lastBefore(insts, index, path.start) != null) return null;
    return insts.items(.data)[index].nav;
}

fn copy(
    new: *std.MultiArrayList(Mir.Inst),
    old: Slice,
    map: []Mir.Inst.Index,
    start: Mir.Inst.Index,
    end: Mir.Inst.Index,
) void {
    const new_start: Mir.Inst.Index = @intCast(new.len);
    const len = end - start;
    new.len += len;
    inline for (comptime std.enums.values(std.MultiArrayList(Mir.Inst).Field)) |field|
        @memcpy(new.items(field)[new_start..][0..len], old.items(field)[start..end]);
    for (map[start..end], new_start..) |*entry, index| entry.* = @intCast(index);
}

fn hasTarget(tag: Mir.Inst.Tag, op: Mir.Inst.Ops) bool {
    return switch (op) {
        .inst => true,
        .pseudo_j_z_and_np_inst, .pseudo_j_nz_or_p_inst => tag == .pseudo,
        else => false,
    };
}

fn isJump(insts: Slice, index: Mir.Inst.Index) bool {
    return Jumps.isJump(insts.items(.tag)[index], insts.items(.ops)[index]);
}

test "move with debug info" {
    const none: Mir.Inst.Data = .{ .none = .{} };
    const enter: Mir.Inst = .{ .tag = .pseudo, .ops = .pseudo_dbg_enter_block_none, .data = none };
    const leave: Mir.Inst = .{ .tag = .pseudo, .ops = .pseudo_dbg_leave_block_none, .data = none };
    const line: Mir.Inst = .{ .tag = .pseudo, .ops = .pseudo_dbg_line_line_column, .data = .{ .line_column = .{ .line = 1, .column = 2 } } };
    const end: Mir.Inst = .{ .tag = .pseudo, .ops = .pseudo_dbg_end_none, .data = none };
    const cfa: Mir.Inst = .{ .tag = .pseudo, .ops = .pseudo_cfi_def_cfa_ri_s, .data = .{ .ri = .{ .r1 = .rbp, .i = 16 } } };
    const call: Mir.Inst = .{ .tag = .call, .ops = .r, .data = .{ .r = .{ .r1 = .rax } } };
    const ret: Mir.Inst = .{ .tag = .ret, .ops = .none, .data = none };
    const jump = struct {
        fn jump(fixes: Mir.Inst.Fixes, target: Mir.Inst.Index) Mir.Inst {
            return .{ .tag = .j, .ops = .inst, .data = .{ .inst = .{ .fixes = fixes, .inst = target } } };
        }
    }.jump;

    // A path that comes back.
    try testMove(
        &.{ enter, jump(._z, 6), line, enter, call, leave, leave, ret, end },
        &.{.{ .start = 2, .end = 6, .diverges = false }},
        &.{
            enter,                                jump(._nz, 7), marker(.pseudo_dbg_moved_from_i, 0), leave, ret,   cfa,
            marker(.pseudo_dbg_moved_start_i, 0), line,          enter,                               call,  leave, jump(._mp, 3),
            marker(.pseudo_dbg_moved_end_i, 0),   end,
        },
    );
    // One that does not, with a jump to what is in front of it.
    try testMove(
        &.{ jump(._z, 2), jump(._mp, 5), line, line, call, ret, end },
        &.{.{ .start = 3, .end = 5, .diverges = true }},
        &.{
            jump(._z, 2), jump(._mp, 5),                        line, jump(._mp, 8), marker(.pseudo_dbg_moved_from_i, 0), ret,
            cfa,          marker(.pseudo_dbg_moved_start_i, 0), line, call,          marker(.pseudo_dbg_moved_end_i, 0),  end,
        },
    );
    // The scope goes on behind it.
    const split = [_]Mir.Inst{ jump(._z, 3), enter, call, leave, ret, end };
    try testMove(&split, &.{.{ .start = 1, .end = 3, .diverges = false }}, &split);
    // The first path ends with the jump around the second one, and stays.
    try testMove(
        &.{ jump(._z, 2), jump(._mp, 6), line, call, jump(._z, 6), call, ret, end },
        &.{ .{ .start = 2, .end = 5, .diverges = false }, .{ .start = 5, .end = 6, .diverges = true } },
        &.{
            jump(._z, 2), jump(._mp, 6), line,                                 call, jump(._nz, 9),                      marker(.pseudo_dbg_moved_from_i, 0),
            ret,          cfa,           marker(.pseudo_dbg_moved_start_i, 0), call, marker(.pseudo_dbg_moved_end_i, 0), end,
        },
    );
    // Both move if the first one ends with a jump without a condition.
    try testMove(
        &.{ jump(._z, 2), jump(._mp, 5), call, jump(._mp, 5), call, ret, end },
        &.{ .{ .start = 2, .end = 4, .diverges = false }, .{ .start = 4, .end = 5, .diverges = true } },
        &.{
            jump(._z, 7),                         jump(._mp, 4),                        marker(.pseudo_dbg_moved_from_i, 0), marker(.pseudo_dbg_moved_from_i, 1), ret,
            cfa,                                  marker(.pseudo_dbg_moved_start_i, 0), call,                                jump(._mp, 4),                       marker(.pseudo_dbg_moved_end_i, 0),
            marker(.pseudo_dbg_moved_start_i, 1), call,                                 marker(.pseudo_dbg_moved_end_i, 1),  end,
        },
    );
}

fn testMove(old: []const Mir.Inst, paths: []const Path, expected: []const Mir.Inst) !void {
    const gpa = std.testing.allocator;
    var insts: std.MultiArrayList(Mir.Inst) = .empty;
    defer insts.deinit(gpa);
    for (old) |inst| try insts.append(gpa, inst);
    const moved = try gpa.dupe(Path, paths);
    defer gpa.free(moved);
    try move(gpa, &insts, &.{}, moved, &.{}, .{
        .tag = .pseudo,
        .ops = .pseudo_cfi_def_cfa_ri_s,
        .data = .{ .ri = .{ .r1 = .rbp, .i = 16 } },
    }, true);
    try std.testing.expectEqual(expected.len, insts.len);
    for (expected, 0..) |want, index| {
        const got = insts.get(index);
        errdefer std.debug.print("instruction {d}\n", .{index});
        try std.testing.expectEqual(want.tag, got.tag);
        try std.testing.expectEqual(want.ops, got.ops);
        switch (want.ops) {
            .inst => try std.testing.expectEqual(want.data.inst, got.data.inst),
            .pseudo_dbg_moved_from_i, .pseudo_dbg_moved_start_i, .pseudo_dbg_moved_end_i => try std.testing.expectEqual(want.data.i.i, got.data.i.i),
            else => {},
        }
    }
}

const isUnconditional = Jumps.isUnconditional;
const Slice = std.MultiArrayList(Mir.Inst).Slice;

const Allocator = std.mem.Allocator;
const bits = @import("bits.zig");
const DeadMoves = @import("DeadMoves.zig");
const Jumps = @import("Jumps.zig");
const Mir = @import("Mir.zig");
const std = @import("std");
