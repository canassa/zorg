//! Moves code which is not expected to run, such as the panic calls of safety checks, behind the
//! end of the function, so that the code around it runs without a taken jump and lies closer together.

pub const Path = struct {
    start: Mir.Inst.Index,
    end: Mir.Inst.Index,
    /// The last instruction does not return.
    diverges: bool,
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
) Allocator.Error!void {
    // Outer paths come first here, and take the ones inside them along.
    var first = paths.len;
    var index = paths.len;
    while (index > 0) {
        index -= 1;
        const path = paths[index];
        if (first < paths.len and path.start >= paths[first].start) continue;
        if (!detach(insts.slice(), path, if (first < paths.len) paths[first].start else null)) continue;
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
    try new.ensureUnusedCapacity(gpa, old.len + 1);

    var hot: Mir.Inst.Index = 0;
    for (moved) |path| {
        copy(&new, old, map, hot, path.start);
        hot = path.end;
    }
    copy(&new, old, map, hot, @intCast(old.len));
    new.appendAssumeCapacity(cold_start);

    var calls: std.array_hash_map.Auto(bits.NavOffset, Mir.Inst.Index) = .empty;
    defer calls.deinit(gpa);
    for (moved) |path| {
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

/// Replaces a dead instruction.
fn setJump(insts: Slice, index: Mir.Inst.Index, target: Mir.Inst.Index) void {
    var mutable = insts;
    mutable.set(index, .{
        .tag = .j,
        .ops = .inst,
        .data = .{ .inst = .{ .fixes = ._mp, .inst = target } },
    });
}

/// The last instruction in `floor..end` which emits code.
fn lastBefore(insts: Slice, end: Mir.Inst.Index, floor: Mir.Inst.Index) ?Mir.Inst.Index {
    var index = end;
    while (index > floor) {
        index -= 1;
        if (insts.items(.ops)[index] != .pseudo_dead_none) return index;
    }
    return null;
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

const isUnconditional = Jumps.isUnconditional;
const Slice = std.MultiArrayList(Mir.Inst).Slice;

const Allocator = std.mem.Allocator;
const bits = @import("bits.zig");
const DeadMoves = @import("DeadMoves.zig");
const Jumps = @import("Jumps.zig");
const Mir = @import("Mir.zig");
const std = @import("std");
