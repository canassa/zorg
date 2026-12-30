//! Tests the condition of a loop at its end, in finished MIR.
//!
//! `while (a) b;` is `head: test a; jz exit; b; jmp head; exit:`, which takes two jumps for each iteration. This writes
//! the header again instead of the last `jmp head`, with the last condition the other way around:
//! `head: test a; jz exit; body: b; test a; jnz body; exit:`. The old header only runs when the loop starts and after
//! a `continue`, which still jumps to it.
//!
//! The copy runs the same instructions with the same registers as the jump to the header would, so nothing has to be
//! known about them. LLVM does the same (`LoopRotationUtils.cpp`), but on its IR, where it has to find new names for
//! the values.

/// The most instructions of a header with those that emit nothing.
const max_distance = 64;
/// How far behind an instruction its line number can be.
const max_line_distance = 64;

/// Changes the loops with up to `max_len` instructions in the header. `jumps` are all jumps, before and after.
/// The function must not have inline assembly, whose labels this does not know.
pub fn rotate(
    gpa: Allocator,
    insts: *std.MultiArrayList(Mir.Inst),
    jumps: *std.ArrayList(Jumps.Jump),
    table: []Mir.Inst.Index,
    max_len: u32,
    has_lines: bool,
) Allocator.Error!void {
    var loops: std.ArrayList(Loop) = .empty;
    defer loops.deinit(gpa);
    const added = try find(gpa, insts.slice(), jumps.items, table, max_len, has_lines, &loops);
    if (loops.items.len == 0) return;

    const old = insts.slice();
    var new: std.MultiArrayList(Mir.Inst) = .empty;
    errdefer new.deinit(gpa);
    try new.ensureUnusedCapacity(gpa, old.len + added);
    // The targets stay old ones until all code is there.
    var new_jumps: std.ArrayList(Jumps.Jump) = .empty;
    errdefer new_jumps.deinit(gpa);
    try new_jumps.ensureUnusedCapacity(gpa, jumps.items.len + added);

    var next: Mir.Inst.Index = 0;
    var next_jump: usize = 0;
    for (loops.items) |*loop| {
        copy(&new, old, next, loop.jump);
        while (jumps.items[next_jump].from < loop.jump) : (next_jump += 1) new_jumps.appendAssumeCapacity(.{
            .from = @intCast(jumps.items[next_jump].from + new.len - loop.jump),
            .to = jumps.items[next_jump].to,
        });
        next_jump += 1;
        next = loop.jump + 1;

        const exit = loop.end - 1;
        if (loop.head_line) |line| new.appendAssumeCapacity(old.get(line));
        // What moved away from the header is still there only once.
        for (loop.head..exit) |index| if (old.items(.ops)[index] != .pseudo_dead_none and old.items(.ops)[index] != .pseudo_dbg_moved_from_i) {
            if (isJump(old.items(.tag)[index], old.items(.ops)[index]))
                new_jumps.appendAssumeCapacity(.{ .from = @intCast(new.len), .to = old.items(.data)[index].inst.inst });
            new.appendAssumeCapacity(old.get(index));
        };
        const target = old.items(.data)[exit].inst.inst;
        new_jumps.appendAssumeCapacity(.{ .from = @intCast(new.len), .to = loop.end });
        new.appendAssumeCapacity(old.get(exit));
        Jumps.negate(new.slice(), @intCast(new.len - 1));
        if (!runsInto(old, next, target)) {
            new_jumps.appendAssumeCapacity(.{ .from = @intCast(new.len), .to = target });
            new.appendAssumeCapacity(.{
                .tag = .j,
                .ops = .inst,
                .data = .{ .inst = .{ .fixes = ._mp, .inst = undefined } },
            });
        }
        // What is behind the loop does not have to start with a line number of its own.
        if (loop.jump_line) |line| {
            var inst = old.get(line);
            inst.ops = .pseudo_dbg_line_line_column;
            new.appendAssumeCapacity(inst);
        }
        loop.moved = @intCast(new.len - next);
    }
    copy(&new, old, next, @intCast(old.len));
    for (jumps.items[next_jump..]) |jump| new_jumps.appendAssumeCapacity(.{
        .from = @intCast(jump.from + new.len - old.len),
        .to = jump.to,
    });

    const datas = new.items(.data);
    for (new_jumps.items) |*jump| {
        jump.to = moved(loops.items, jump.to);
        datas[jump.from].inst.inst = jump.to;
    }
    for (table) |*entry| entry.* = moved(loops.items, entry.*);
    insts.deinit(gpa);
    insts.* = new;
    jumps.deinit(gpa);
    jumps.* = new_jumps;
}

/// The new index of an instruction. For a jump that is replaced, that is the start of the copy.
fn moved(loops: []const Loop, index: Mir.Inst.Index) Mir.Inst.Index {
    const before = std.sort.lowerBound(Loop, loops, index, Loop.compareJump);
    return if (before == 0) index else index + loops[before - 1].moved;
}

const Loop = struct {
    head: Mir.Inst.Index,
    /// The last jump to `head`.
    jump: Mir.Inst.Index,
    /// Where the header ends, behind a jump out of the loop.
    end: Mir.Inst.Index = 0,
    /// The line number of the first instruction in the header, if that is not in the header.
    head_line: ?Mir.Inst.Index = null,
    /// The line number of `jump`.
    jump_line: ?Mir.Inst.Index = null,
    is_refused: bool = false,
    /// How far the instructions behind `jump` move.
    moved: Mir.Inst.Index = undefined,

    fn lessThan(_: void, a: Loop, b: Loop) bool {
        return if (a.head == b.head) a.jump < b.jump else a.head < b.head;
    }

    fn compareHead(target: Mir.Inst.Index, loop: Loop) std.math.Order {
        return std.math.order(target, loop.head);
    }

    fn compareJump(index: Mir.Inst.Index, loop: Loop) std.math.Order {
        return std.math.order(index, loop.jump);
    }

    fn jumpsEarlier(_: void, a: Loop, b: Loop) bool {
        return a.jump < b.jump;
    }
};

/// Finds the loops to change, in the order of their last jumps. Returns how many instructions that adds at most.
fn find(
    gpa: Allocator,
    insts: Slice,
    jumps: []const Jumps.Jump,
    table: []const Mir.Inst.Index,
    max_len: u32,
    has_lines: bool,
    loops: *std.ArrayList(Loop),
) Allocator.Error!usize {
    const ops = insts.items(.ops);
    var cold: ?usize = null;
    for (jumps) |jump| {
        if (jump.to >= jump.from or !Jumps.isUnconditional(insts, jump.from)) continue;
        // `ColdPaths` puts code that is not expected to run behind the last return.
        if (cold == null) cold = std.mem.lastIndexOfScalar(Mir.Inst.Tag, insts.items(.tag), .ret) orelse insts.len;
        if (jump.from >= cold.?) break;
        var loop: Loop = .{ .head = jump.to, .jump = jump.from };
        loop.end = headerEnd(insts, loop, max_len, cold.?) orelse continue;
        if (has_lines) {
            loop.jump_line = lineOf(insts, loop.jump) orelse continue;
            const start = std.mem.findNonePos(Mir.Inst.Ops, ops, loop.head, &.{.pseudo_dead_none}).?;
            if (!isLine(ops[start])) loop.head_line = lineOf(insts, loop.head) orelse continue;
        }
        try loops.append(gpa, loop);
    }
    if (loops.items.len == 0) return 0;

    std.mem.sortUnstable(Loop, loops.items, {}, Loop.lessThan);
    const first = loops.items[0].head;
    for (jumps) |jump| {
        // Nearly all jumps go somewhere else.
        if (jump.to >= first) refuse(loops.items, jump.from, jump.to);
    }
    for (table) |entry| refuse(loops.items, null, entry);

    var added: usize = 0;
    var len: usize = 0;
    for (loops.items) |loop| if (!loop.is_refused) {
        // Both lines and a jump, instead of the old jump.
        added += loop.end - loop.head + 3;
        loops.items[len] = loop;
        len += 1;
    };
    loops.shrinkRetainingCapacity(len);
    std.mem.sortUnstable(Loop, loops.items, {}, Loop.jumpsEarlier);
    return added;
}

/// Refuses the loops that a jump gets into without the start of the header, or that have a later jump back.
fn refuse(loops: []Loop, from: ?Mir.Inst.Index, target: Mir.Inst.Index) void {
    // The loops are in the order of their heads.
    var index = std.sort.upperBound(Loop, loops, target, Loop.compareHead);
    while (index > 0) {
        index -= 1;
        const loop = &loops[index];
        if (loop.head + max_distance < target) break;
        if (if (loop.head == target) (from orelse 0) > loop.jump else target < loop.end) loop.is_refused = true;
    }
}

/// The end of the header, if it is one that can be written again.
fn headerEnd(insts: Slice, loop: Loop, max_len: u32, cold: usize) ?Mir.Inst.Index {
    var len: u32 = 0;
    for (loop.head..@min(loop.jump, loop.head + max_distance)) |index| {
        const op = insts.items(.ops)[index];
        const tag = insts.items(.tag)[index];
        if (op == .pseudo_dead_none or op == .pseudo_dbg_moved_from_i or isLine(op)) continue;
        if (len == max_len) return null;
        len += 1;
        if (isJump(tag, op)) {
            if (Jumps.isUnconditional(insts, @intCast(index))) return null;
            // `jrcxz` cannot be turned around, and does not reach far enough to be moved.
            if (!Jumps.canNegate(insts, @intCast(index))) return null;
            const target = insts.items(.data)[index].inst.inst;
            // A safety check, or a condition that is enough to go on with the loop.
            if (target > cold or target > index and target <= loop.jump) continue;
            // Only the way back to the start of the header.
            if (target == loop.head) return null;
            return @intCast(index + 1);
        }
        switch (tag) {
            .call, .ret, .ud, .j => return null,
            .pseudo => switch (op) {
                .pseudo_cmov_z_and_np_rr,
                .pseudo_cmov_nz_or_p_rr,
                .pseudo_cmov_nz_or_p_rm,
                .pseudo_set_z_and_np_r,
                .pseudo_set_z_and_np_m,
                .pseudo_set_nz_or_p_r,
                .pseudo_set_nz_or_p_m,
                => {},
                // Unwind information, scopes and variables, which cannot be there twice.
                else => return null,
            },
            else => {},
        }
    }
    return null;
}

/// Whether there is no code from `start` to `target`.
fn runsInto(insts: Slice, start: Mir.Inst.Index, target: Mir.Inst.Index) bool {
    if (target < start) return false;
    for (insts.items(.ops)[start..target]) |op| if (!JumpDistance.isEmpty(op)) return false;
    return true;
}

fn isLine(op: Mir.Inst.Ops) bool {
    return op == .pseudo_dbg_line_stmt_line_column or op == .pseudo_dbg_line_line_column;
}

/// The last line number in front of an instruction.
fn lineOf(insts: Slice, index: Mir.Inst.Index) ?Mir.Inst.Index {
    const first = index -| max_line_distance;
    var line = index;
    while (line > first) {
        line -= 1;
        if (isLine(insts.items(.ops)[line])) return line;
    }
    return null;
}

fn copy(new: *std.MultiArrayList(Mir.Inst), old: Slice, start: Mir.Inst.Index, end: Mir.Inst.Index) void {
    const first = new.len;
    new.len += end - start;
    inline for (.{ .tag, .ops, .data }) |field| @memcpy(new.items(field)[first..], old.items(field)[start..end]);
}

const isJump = Jumps.isJump;
const Slice = std.MultiArrayList(Mir.Inst).Slice;

const Allocator = std.mem.Allocator;
const Jumps = @import("Jumps.zig");
const JumpDistance = @import("JumpDistance.zig");
const Mir = @import("Mir.zig");
const std = @import("std");

/// Runs code without knowing what its instructions do.
const Test = struct {
    const gpa = std.testing.allocator;
    const max_len = 7;

    const Line = union(enum) {
        /// An instruction with this number.
        do: u32,
        /// Goes to this line if a flag is set, or always.
        jump: struct { Mir.Inst.Fixes, Mir.Inst.Index },
        call,
        /// A jump to an address from a table.
        computed,
        line: u32,
        scope,
        dead,
        ret,
    };

    fn init(lines: []const Line) !std.MultiArrayList(Mir.Inst) {
        var insts: std.MultiArrayList(Mir.Inst) = .empty;
        errdefer insts.deinit(gpa);
        for (lines) |line| try insts.append(gpa, switch (line) {
            .do => |number| .{ .tag = .mov, .ops = .ri_u, .data = .{ .ri = .{ .r1 = .eax, .i = number } } },
            .jump => |x| .{ .tag = .j, .ops = .inst, .data = .{ .inst = .{ .fixes = x[0], .inst = x[1] } } },
            .call => .{ .tag = .call, .ops = .r, .data = .{ .r = .{ .r1 = .r12 } } },
            .computed => .{ .tag = .j, .ops = .r, .data = .{ .r = .{ .fixes = ._mp, .r1 = .r12 } } },
            .line => |number| .{ .tag = .pseudo, .ops = .pseudo_dbg_line_stmt_line_column, .data = .{ .line_column = .{ .line = number, .column = 0 } } },
            .scope => .{ .tag = .pseudo, .ops = .pseudo_dbg_enter_block_none, .data = .{ .none = .{} } },
            .dead => .{ .tag = .pseudo, .ops = .pseudo_dead_none, .data = .{ .none = .{} } },
            .ret => .{ .tag = .ret, .ops = .none, .data = .{ .none = .{} } },
        });
        return insts;
    }

    const Trace = struct {
        /// The instructions in the order in which they run, with the line of each.
        done: std.ArrayList([2]u32) = .empty,
        jumps: usize = 0,
    };

    /// Runs `insts` from `start`. The flags after each instruction only depend on `seed` and on how many ran before.
    fn run(insts: Slice, seed: u64, start: Mir.Inst.Index) !Trace {
        var trace: Trace = .{};
        errdefer trace.done.deinit(gpa);
        const lines = try gpa.alloc(u32, insts.len);
        defer gpa.free(lines);
        var line: u32 = 0;
        for (insts.items(.ops), insts.items(.data), lines) |op, data, *entry| {
            if (isLine(op)) line = data.line_column.line;
            entry.* = line;
        }
        var index = start;
        // Jumps change no flags, so many of them without an instruction in between never end.
        var stuck: usize = 0;
        while (index < insts.len and trace.done.items.len < 200) {
            const inst = insts.get(index);
            index += 1;
            const number: u32 = switch (inst.tag) {
                .mov => inst.data.ri.i,
                .call => 1000,
                .pseudo => continue,
                .ret => break,
                .j => {
                    if (inst.ops != .inst) break;
                    var random: std.Random.DefaultPrng = .init(seed +% trace.done.items.len);
                    const zero = random.random().boolean();
                    const is_taken = switch (inst.data.inst.fixes) {
                        ._mp => true,
                        ._z, ._rcxz => zero,
                        ._nz => !zero,
                        else => unreachable,
                    };
                    if (!is_taken) continue;
                    trace.jumps += 1;
                    stuck += 1;
                    if (stuck > insts.len) break;
                    index = inst.data.inst.inst;
                    continue;
                },
                else => unreachable,
            };
            stuck = 0;
            try trace.done.append(gpa, .{ number, lines[index - 1] });
        }
        return trace;
    }

    /// Returns how many instructions the change added, and how many taken jumps it saved in all runs.
    fn check(lines: []const Line, has_lines: bool, has_table: bool) !struct { usize, isize } {
        var old = try init(lines);
        defer old.deinit(gpa);
        var new = try init(lines);
        defer new.deinit(gpa);
        // The jump table of a `switch` also has places where the code goes on.
        const middle: Mir.Inst.Index = @intCast(lines.len / 2);
        var table = [_]Mir.Inst.Index{middle};
        var jumps: std.ArrayList(Jumps.Jump) = .empty;
        defer jumps.deinit(gpa);
        try Jumps.list(gpa, new.slice(), &jumps);
        try rotate(gpa, &new, &jumps, if (has_table) &table else &.{}, max_len, has_lines);
        var expected: std.ArrayList(Jumps.Jump) = .empty;
        defer expected.deinit(gpa);
        try Jumps.list(gpa, new.slice(), &expected);
        try std.testing.expectEqualSlices(Jumps.Jump, expected.items, jumps.items);
        var saved: isize = 0;
        for (0..100) |seed| {
            if (has_table) {
                var before = try run(old.slice(), seed, middle);
                defer before.done.deinit(gpa);
                var after = try run(new.slice(), seed, table[0]);
                defer after.done.deinit(gpa);
                try std.testing.expectEqualSlices([2]u32, before.done.items, after.done.items);
            }
            var before = try run(old.slice(), seed, 0);
            defer before.done.deinit(gpa);
            var after = try run(new.slice(), seed, 0);
            defer after.done.deinit(gpa);
            try std.testing.expectEqualSlices([2]u32, before.done.items, after.done.items);
            saved += @as(isize, @intCast(before.jumps)) - @as(isize, @intCast(after.jumps));
        }
        return .{ new.len - old.len, saved };
    }
};

test "the header of a loop is written again" {
    const do = struct {
        fn do(number: u32) Test.Line {
            return .{ .do = number };
        }
    }.do;
    const Case = struct { []const u8, usize, []const Test.Line };
    for ([_]Case{
        .{ "a loop", 1, &.{ do(1), do(2), .{ .jump = .{ ._z, 5 } }, do(3), .{ .jump = .{ ._mp, 1 } }, do(4), .ret } },
        .{ "a loop whose end is somewhere else", 2, &.{ do(1), do(2), .{ .jump = .{ ._z, 7 } }, do(3), .{ .jump = .{ ._mp, 1 } }, do(4), .ret, do(5), .ret } },
        .{ "a loop with an exit in front of it", 2, &.{ .{ .jump = .{ ._mp, 3 } }, do(1), .ret, do(2), .{ .jump = .{ ._z, 1 } }, do(3), .{ .jump = .{ ._mp, 3 } }, .ret } },
        .{ "no body", 1, &.{ do(1), do(2), .{ .jump = .{ ._z, 4 } }, .{ .jump = .{ ._mp, 1 } }, do(4), .ret } },
        .{ "a check", 3, &.{ do(1), do(2), .{ .jump = .{ ._z, 9 } }, do(3), .{ .jump = .{ ._nz, 7 } }, do(4), .{ .jump = .{ ._mp, 1 } }, do(5), .ret, do(6) } },
        .{ "one of two conditions", 3, &.{ do(1), do(2), .{ .jump = .{ ._z, 5 } }, do(3), .{ .jump = .{ ._nz, 7 } }, do(4), .{ .jump = .{ ._mp, 1 } }, do(5), .ret } },
        .{ "a jump back to the header", 1, &.{ do(1), do(2), .{ .jump = .{ ._z, 7 } }, do(3), .{ .jump = .{ ._z, 1 } }, do(4), .{ .jump = .{ ._mp, 1 } }, do(5), .ret } },
        .{ "a jump to the last jump", 1, &.{ do(1), do(2), .{ .jump = .{ ._z, 7 } }, do(3), .{ .jump = .{ ._z, 6 } }, do(4), .{ .jump = .{ ._mp, 1 } }, do(5), .ret } },
        .{ "a loop that starts another one", 2, &.{ do(1), do(2), .{ .jump = .{ ._z, 9 } }, do(3), .{ .jump = .{ ._z, 7 } }, do(4), .{ .jump = .{ ._mp, 3 } }, do(5), .{ .jump = .{ ._mp, 1 } }, do(6), .ret } },
        .{ "dead instructions", 1, &.{ do(1), .dead, do(2), .dead, .{ .jump = .{ ._z, 7 } }, do(3), .{ .jump = .{ ._mp, 1 } }, do(4), .ret } },
        .{ "the longest header", Test.max_len - 1, &.{ do(1), do(2), do(3), do(4), do(5), do(6), do(7), .{ .jump = .{ ._z, 10 } }, do(8), .{ .jump = .{ ._mp, 1 } }, do(9), .ret } },
    }) |case| {
        const name, const added, const lines = case;
        errdefer std.debug.print("{s}\n", .{name});
        const result = try Test.check(lines, false, false);
        try std.testing.expect(result[1] > 0);
        try std.testing.expect(result[0] >= added);
    }
}

test "loops that stay as they are" {
    const do = struct {
        fn do(number: u32) Test.Line {
            return .{ .do = number };
        }
    }.do;
    const Case = struct { []const u8, []const Test.Line };
    for ([_]Case{
        .{ "a condition at the end", &.{ do(1), do(2), .{ .jump = .{ ._z, 1 } }, do(3), .ret } },
        .{ "a condition at the end, behind a jump back", &.{ do(1), do(2), .{ .jump = .{ ._z, 7 } }, do(3), .{ .jump = .{ ._mp, 1 } }, do(4), .{ .jump = .{ ._z, 1 } }, do(5), .ret } },
        .{ "a call in the header", &.{ do(1), .call, do(2), .{ .jump = .{ ._z, 6 } }, do(3), .{ .jump = .{ ._mp, 1 } }, do(4), .ret } },
        .{ "an exit without an opposite", &.{ do(1), do(2), .{ .jump = .{ ._rcxz, 5 } }, do(3), .{ .jump = .{ ._mp, 1 } }, do(4), .ret } },
        .{ "a check without an opposite", &.{ do(1), do(2), .{ .jump = .{ ._rcxz, 5 } }, .{ .jump = .{ ._z, 7 } }, do(3), do(5), .{ .jump = .{ ._mp, 1 } }, do(4), .ret } },
        .{ "a jump that has no known target", &.{ do(1), do(2), .{ .jump = .{ ._z, 4 } }, .computed, do(3), .ret } },
        .{ "a header that ends with a jump that has no known target", &.{ do(1), do(2), .computed, do(3), .{ .jump = .{ ._mp, 1 } }, .ret } },
        .{ "a scope in the header", &.{ do(1), .scope, do(2), .{ .jump = .{ ._z, 6 } }, do(3), .{ .jump = .{ ._mp, 1 } }, do(4), .ret } },
        .{ "a jump into the header", &.{ do(1), .{ .jump = .{ ._z, 3 } }, do(2), do(3), .{ .jump = .{ ._z, 7 } }, do(4), .{ .jump = .{ ._mp, 2 } }, do(5), .ret } },
        .{ "no exit in the header", &.{ do(1), do(2), .{ .jump = .{ ._z, 4 } }, do(3), do(4), .{ .jump = .{ ._z, 7 } }, .{ .jump = .{ ._mp, 1 } }, do(5), .ret } },
        .{ "a long header", &.{ do(1), do(2), do(3), do(4), do(5), do(6), do(7), do(8), .{ .jump = .{ ._z, 11 } }, do(9), .{ .jump = .{ ._mp, 1 } }, do(10), .ret } },
        .{ "a loop that only a check leaves", &.{ do(1), do(2), .{ .jump = .{ ._z, 6 } }, do(3), .{ .jump = .{ ._mp, 1 } }, .ret, do(4) } },
        .{ "a condition that starts again", &.{ do(1), do(2), .{ .jump = .{ ._z, 1 } }, do(3), .{ .jump = .{ ._z, 6 } }, .{ .jump = .{ ._mp, 1 } }, do(4), .ret } },
        .{ "a loop that is not expected to run", &.{ do(1), .{ .jump = .{ ._z, 3 } }, .ret, do(2), .{ .jump = .{ ._z, 7 } }, do(3), .{ .jump = .{ ._mp, 3 } }, do(4) } },
    }) |case| {
        const name, const lines = case;
        errdefer std.debug.print("{s}\n", .{name});
        const result = try Test.check(lines, false, false);
        try std.testing.expectEqual(0, result[0]);
        try std.testing.expectEqual(0, result[1]);
    }
}

test "the lines of a loop" {
    const lines = [_]Test.Line{
        .{ .line = 1 }, .{ .do = 1 }, .{ .line = 2 },            .{ .do = 2 }, .{ .jump = .{ ._z, 10 } },
        .{ .line = 3 }, .{ .do = 3 }, .{ .jump = .{ ._mp, 2 } }, .{ .do = 9 }, .ret,
        .{ .do = 4 },   .ret,
    };
    const result = try Test.check(&lines, true, false);
    try std.testing.expect(result[1] > 0);
    // The jump goes behind the number of the line in which the loop starts.
    var without = lines;
    without[7] = .{ .jump = .{ ._mp, 3 } };
    try std.testing.expect((try Test.check(&without, true, false))[1] > 0);
}

test "random code does the same with the headers written again" {
    var random_state: std.Random.DefaultPrng = .init(1);
    const random = random_state.random();
    var changed: usize = 0;
    for (0..3000) |_| {
        var lines: [24]Test.Line = undefined;
        const has_lines = random.boolean();
        for (&lines, 0..) |*line, index| line.* = switch (random.uintLessThan(u8, 20)) {
            0...9 => .{ .do = @intCast(index) },
            10...12 => .{ .jump = .{ ._z, random.uintLessThan(u32, lines.len) } },
            13...14 => .{ .jump = .{ ._nz, random.uintLessThan(u32, lines.len) } },
            15...16 => .{ .jump = .{ ._mp, random.uintLessThan(u32, lines.len) } },
            17 => .dead,
            19 => if (random.boolean()) .computed else .ret,
            18 => if (has_lines) .{ .line = @intCast(index) } else .dead,
            else => .ret,
        };
        if (has_lines) lines[0] = .{ .line = 0 };
        errdefer for (lines, 0..) |line, index| std.debug.print("{d}: {any}\n", .{ index, line });
        changed += @intFromBool((try Test.check(&lines, has_lines, random.boolean()))[0] > 0);
    }
    try std.testing.expect(changed > 100);
}
