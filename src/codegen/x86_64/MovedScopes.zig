//! Debug info of a function whose cold code `ColdPaths` moved behind the end.
//!
//! A moved path is still in the scopes and inlined calls of the place it is from. So these are in more than one piece,
//! and in debug info each has to come with all of its pieces. Lines are in the order of the code, but scopes and what
//! is in them in the order of the source.
//!
//! So `Emit` goes through the records of `LateOffsets` twice, once in each order.

scopes: std.ArrayList(Scope) = .empty,
pieces: std.ArrayList(Piece) = .empty,
paths: std.ArrayList(Path) = .empty,
/// The scope that starts at each record, `none` for others.
scope_of: std.ArrayList(u32) = .empty,
/// The innermost scope of the current record in the first pass.
current: u32 = none,
/// The function itself.
root: InternPool.Index = .none,

/// The records of the second pass, null before it.
order: ?[]const u32 = null,
next: usize = 0,
/// For the `link.DebugScope` of the current scope.
buffer: std.ArrayList(link.DebugScope.Piece) = .empty,

const none = std.math.maxInt(u32);

const Scope = struct {
    parent: u32,
    start: u32,
    end: u32,
    /// `none` for a block.
    func: InternPool.Index,
    /// Of the call.
    line: u32,
    column: u32,
    /// The moved ones, in the order of their code.
    first_piece: u32 = none,
    last_piece: u32 = none,
};

const Piece = struct {
    range: link.DebugScope.Piece,
    next: u32 = none,
};

const Path = struct {
    /// The innermost scope of the place it is from.
    parent: u32,
    /// The line there.
    loc: Emit.Loc,
    start: u32,
    first_record: u32,
    end_record: u32,
};

pub fn deinit(moved: *MovedScopes, gpa: Allocator) void {
    moved.scopes.deinit(gpa);
    moved.pieces.deinit(gpa);
    moved.paths.deinit(gpa);
    moved.scope_of.deinit(gpa);
    if (moved.order) |order| gpa.free(order);
    moved.buffer.deinit(gpa);
    moved.* = undefined;
}

/// Goes through a record of debug info. Returns whether nothing is left to do for it in this pass.
/// `record` is its index, and `emit.debug_offset` the final offset.
pub fn handle(moved: *MovedScopes, emit: *Emit, record: usize, inst: Mir.Inst) Emit.Error!bool {
    switch (emit.debug_output) {
        inline .dwarf, .dwarf2 => |dwarf| return if (moved.order == null)
            moved.firstPass(emit, dwarf, record, inst)
        else
            moved.secondPass(emit, dwarf, record, inst),
        .eh_frame, .none => unreachable,
    }
}

/// Writes lines, and finds out where the scopes are.
fn firstPass(moved: *MovedScopes, emit: *Emit, dwarf: anytype, record: usize, inst: Mir.Inst) Emit.Error!bool {
    const gpa = emit.bin_file.comp.gpa;
    const offset: u32 = @intCast(emit.debug_offset);
    if (moved.root == .none) moved.root = dwarf.currentFunc();
    while (moved.scope_of.items.len <= record) try moved.scope_of.append(gpa, none);
    switch (inst.ops) {
        .pseudo_dbg_enter_block_none, .pseudo_dbg_enter_inline_func => {
            const is_call = inst.ops == .pseudo_dbg_enter_inline_func;
            const scope: u32 = @intCast(moved.scopes.items.len);
            try moved.scopes.append(gpa, .{
                .parent = moved.current,
                .start = offset,
                .end = undefined,
                .func = if (is_call) inst.data.ip_index else .none,
                .line = emit.prev_di_loc.line,
                .column = emit.prev_di_loc.column,
            });
            moved.scope_of.items[record] = scope;
            moved.current = scope;
            if (is_call) try dwarf.setInlineFunc(inst.data.ip_index);
        },
        .pseudo_dbg_leave_block_none, .pseudo_dbg_leave_inline_func => {
            const scope = &moved.scopes.items[moved.current];
            scope.end = offset;
            moved.current = scope.parent;
            if (inst.ops == .pseudo_dbg_leave_inline_func) try dwarf.setInlineFunc(inst.data.ip_index);
        },
        .pseudo_dbg_moved_from_i => {
            assert(inst.data.i.i == moved.paths.items.len);
            try moved.paths.append(gpa, .{
                .parent = moved.current,
                .loc = emit.prev_di_loc,
                .start = undefined,
                .first_record = undefined,
                .end_record = undefined,
            });
        },
        .pseudo_dbg_moved_start_i => {
            const path = &moved.paths.items[inst.data.i.i];
            path.start = offset;
            path.first_record = @intCast(record + 1);
            moved.current = path.parent;
            try dwarf.setInlineFunc(moved.funcOf(path.parent));
            // The line goes on here, but it does not start.
            var loc = path.loc;
            loc.is_stmt = false;
            try emit.dbgAdvanceLineAndPc(loc);
        },
        .pseudo_dbg_moved_end_i => {
            const path = &moved.paths.items[inst.data.i.i];
            path.end_record = @intCast(record);
            assert(moved.current == path.parent);
            var index = path.parent;
            while (index != none) {
                const scope = &moved.scopes.items[index];
                const piece: u32 = @intCast(moved.pieces.items.len);
                try moved.pieces.append(gpa, .{ .range = .{ .start = path.start, .end = offset } });
                if (scope.last_piece == none) scope.first_piece = piece else moved.pieces.items[scope.last_piece].next = piece;
                scope.last_piece = piece;
                index = scope.parent;
            }
        },
        // Lines.
        .pseudo_dbg_prologue_end_none,
        .pseudo_dbg_line_stmt_line_column,
        .pseudo_dbg_line_line_column,
        .pseudo_dbg_epilogue_begin_line_column,
        => return false,
        .pseudo_dbg_end_none => {
            // The last moved path can be from an inlined call.
            try dwarf.setInlineFunc(moved.root);
            return false;
        },
        // Variables.
        else => {},
    }
    return true;
}

/// The next instruction of the second pass.
pub fn nextInst(moved: *MovedScopes, emit: *Emit, records: []const LateOffsets.Record) Allocator.Error!?Mir.Inst.Index {
    if (moved.order == null) moved.order = try moved.sort(emit, records);
    const order = moved.order.?;
    if (moved.next == order.len) return null;
    moved.next += 1;
    return records[order[moved.next - 1]].inst;
}

/// The index of the record that `nextInst` returned.
pub fn currentRecord(moved: *const MovedScopes) usize {
    return moved.order.?[moved.next - 1];
}

/// Puts scopes, variables and arguments in the order of the source.
fn sort(moved: *const MovedScopes, emit: *const Emit, records: []const LateOffsets.Record) Allocator.Error![]const u32 {
    const gpa = emit.bin_file.comp.gpa;
    const insts = emit.lower.mir.instructions;
    var order: std.ArrayList(u32) = .empty;
    errdefer order.deinit(gpa);
    try order.ensureTotalCapacity(gpa, records.len);
    const end = if (moved.paths.items.len > 0) moved.paths.items[0].first_record - 1 else records.len;
    for (records[0..end], 0..) |record, index| {
        const inst = insts.get(record.inst);
        if (inst.ops != .pseudo_dbg_moved_from_i) {
            if (in_scope.contains(inst.ops)) order.appendAssumeCapacity(@intCast(index));
            continue;
        }
        const path = moved.paths.items[inst.data.i.i];
        for (path.first_record..path.end_record) |path_index| {
            if (in_scope.contains(insts.items(.ops)[records[path_index].inst])) order.appendAssumeCapacity(@intCast(path_index));
        }
    }
    return order.toOwnedSlice(gpa);
}

/// Debug info that belongs to the scope it is in: scopes, variables and arguments.
const in_scope: std.EnumSet(Mir.Inst.Ops) = set: {
    @setEvalBranchQuota(100_000);
    var set: std.EnumSet(Mir.Inst.Ops) = .empty;
    for (std.enums.values(Mir.Inst.Ops)) |op| switch (op) {
        .pseudo_dbg_prologue_end_none,
        .pseudo_dbg_line_stmt_line_column,
        .pseudo_dbg_line_line_column,
        .pseudo_dbg_epilogue_begin_line_column,
        .pseudo_dbg_end_none,
        .pseudo_dbg_moved_from_i,
        .pseudo_dbg_moved_start_i,
        .pseudo_dbg_moved_end_i,
        => {},
        else => if (std.mem.startsWith(u8, @tagName(op), "pseudo_dbg_")) set.insert(op),
    };
    break :set set;
};

fn secondPass(moved: *MovedScopes, emit: *Emit, dwarf: anytype, record: usize, inst: Mir.Inst) Emit.Error!bool {
    switch (inst.ops) {
        .pseudo_dbg_enter_block_none, .pseudo_dbg_enter_inline_func => {
            const scope = &moved.scopes.items[moved.scope_of.items[record]];
            try moved.collectPieces(emit.bin_file.comp.gpa, scope);
            try dwarf.enterScope(.{
                .pieces = moved.buffer.items,
                .call = if (scope.func == .none) null else .{
                    .func = scope.func,
                    .caller = moved.funcOf(scope.parent),
                    .line = scope.line,
                    .column = scope.column,
                },
            });
        },
        .pseudo_dbg_leave_block_none, .pseudo_dbg_leave_inline_func => try dwarf.leaveScope(),
        else => return false,
    }
    return true;
}

/// Sets `buffer` to the pieces of `scope`, at least one.
fn collectPieces(moved: *MovedScopes, gpa: Allocator, scope: *const Scope) Allocator.Error!void {
    moved.buffer.clearRetainingCapacity();
    if (scope.start < scope.end) try moved.buffer.append(gpa, .{ .start = scope.start, .end = scope.end });
    var index = scope.first_piece;
    while (index != none) {
        const piece = moved.pieces.items[index];
        index = piece.next;
        if (piece.range.start == piece.range.end) continue;
        if (moved.buffer.items.len > 0) {
            const last = &moved.buffer.items[moved.buffer.items.len - 1];
            if (last.end == piece.range.start) {
                last.end = piece.range.end;
                continue;
            }
        }
        try moved.buffer.append(gpa, piece.range);
    }
    if (moved.buffer.items.len == 0) try moved.buffer.append(gpa, .{ .start = scope.start, .end = scope.start });
}

/// The function whose source `scope` is in.
fn funcOf(moved: *const MovedScopes, scope: u32) InternPool.Index {
    var index = scope;
    while (index != none) {
        const func = moved.scopes.items[index].func;
        if (func != .none) return func;
        index = moved.scopes.items[index].parent;
    }
    return moved.root;
}

const MovedScopes = @This();

const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Emit = @import("Emit.zig");
const InternPool = @import("../../InternPool.zig");
const LateOffsets = @import("LateOffsets.zig");
const link = @import("../../link.zig");
const Mir = @import("Mir.zig");
const std = @import("std");
