//! Keeps everything that refers to an offset in the code of a function until `Relax` has chosen the final
//! places. Only then `Emit` passes it on, in the same order as without this.
//!
//! What refers to the code of a function:
//! - Offsets between its instructions, for jumps and for the labels of inline assembly: `Emit.relocs`
//! - The places of addresses that the linker fills in: `relocs`
//! - The place of the address of a jump table: `Emit.table_relocs`
//! - The entries of a jump table: `Emit.code_offset_mapping`
//! - Lines, blocks and inlined functions for debuggers, and the rules to unwind the stack: `records`
//!
//! The addresses in error return traces come from calls at run time, so they are always right.

mode: Relax.Mode,
relocs: std.ArrayList(LateReloc) = .empty,
records: std.ArrayList(Record) = .empty,
/// Set once all code is at its place. From then on, `Emit` goes through the instructions of `records`.
is_final: bool = false,
next_record: usize = 0,
/// Set if there is debug info for code that `ColdPaths` moved.
moved: ?MovedScopes = null,
/// Null if nothing moves.
relax: ?Relax = null,
/// For `records`.
cursor: Relax.Cursor = undefined,
jumps: std.ArrayList(Relax.Jump) = .empty,
blocks: std.ArrayList(Relax.Block) = .empty,

/// Only for `RelaxCheck`.
old: []const u8 = &.{},
starts: std.ArrayList(u32) = .empty,
fields: std.ArrayList(RelaxCheck.Field) = .empty,
places: std.ArrayList(RelaxCheck.Place) = .empty,

const LateReloc = struct {
    /// Of the instruction. The address is in its last four bytes.
    end: u32,
    info: Emit.RelocInfo,
};

/// An instruction that has no code, but says something about its offset.
pub const Record = struct {
    inst: Mir.Inst.Index,
    offset: u32,

    pub const Kind = enum { unwind, debug_info };
};

pub fn init(mode: Relax.Mode, optimize_mode: std.lang.Optimize) ?LateOffsets {
    return switch (optimize_mode) {
        // Compile time is more important.
        .debug => null,
        .safe, .fast, .small => if (mode == .off) null else .{ .mode = mode },
    };
}

pub fn deinit(late: *LateOffsets, gpa: Allocator) void {
    late.relocs.deinit(gpa);
    late.records.deinit(gpa);
    if (late.moved) |*moved| moved.deinit(gpa);
    if (late.relax) |*relax| relax.deinit(gpa);
    late.jumps.deinit(gpa);
    late.blocks.deinit(gpa);
    gpa.free(late.old);
    late.starts.deinit(gpa);
    late.fields.deinit(gpa);
    late.places.deinit(gpa);
    late.* = undefined;
}

/// The final offset for the one that something had when it was emitted.
pub fn at(late: *const LateOffsets, offset: u32) u32 {
    return if (late.relax) |*relax| relax.at(offset) else offset;
}

/// The next instruction to go through a second time, after all code is emitted.
pub fn nextInst(late: *LateOffsets, emit: *Emit) Emit.Error!?Mir.Inst.Index {
    if (!late.is_final) try late.finish(emit);
    if (late.next_record == late.records.items.len)
        return if (late.moved) |*moved| try moved.nextInst(emit, late.records.items) else null;
    return late.records.items[late.next_record].inst;
}

/// See `Emit.postpone`.
pub fn postpone(late: *LateOffsets, emit: *Emit, inst: Mir.Inst.Index, kind: Record.Kind) Allocator.Error!bool {
    const gpa = emit.bin_file.comp.gpa;
    switch (emit.debug_output) {
        .none => return false,
        .eh_frame => if (kind == .debug_info) return false,
        .dwarf, .dwarf2 => {},
    }
    if (late.is_final) {
        emit.debug_offset = try late.nextOffset(gpa);
        return false;
    }
    if (emit.lower.mir.instructions.items(.ops)[inst] == .pseudo_dbg_moved_from_i and late.moved == null) late.moved = .{};
    try late.records.append(gpa, .{ .inst = inst, .offset = @intCast(emit.w.end) });
    return true;
}

/// The final offset of the next record.
fn nextOffset(late: *LateOffsets, gpa: Allocator) Allocator.Error!u32 {
    if (late.next_record == late.records.items.len) return late.records.items[late.moved.?.currentRecord()].offset;
    const record = &late.records.items[late.next_record];
    late.next_record += 1;
    const offset = if (late.relax != null) late.cursor.at(record.offset) else record.offset;
    try late.addPlace(gpa, .debug_info, record.offset, offset);
    record.offset = offset;
    return offset;
}

/// Goes through debug info that `postpone` returned false for, if the order matters. See `MovedScopes.handle`.
pub fn handleMoved(late: *LateOffsets, emit: *Emit, inst: Mir.Inst) Emit.Error!bool {
    const moved = if (late.moved) |*moved| moved else return false;
    const is_first_pass = moved.order == null;
    return moved.handle(emit, if (is_first_pass) late.next_record - 1 else moved.currentRecord(), inst);
}

/// Moves the code, and passes on what was waiting for that.
fn finish(late: *LateOffsets, emit: *Emit) Emit.Error!void {
    const gpa = emit.bin_file.comp.gpa;
    const offsets = emit.code_offset_mapping.items;
    const code = emit.w.buffered();
    try late.jumps.ensureTotalCapacityPrecise(gpa, emit.relocs.items.len);
    for (emit.relocs.items) |*reloc| {
        reloc.target_code = offsets[reloc.target];
        if (late.mode == .verify) try late.starts.appendSlice(gpa, &.{ reloc.inst_offset, reloc.inst_offset + reloc.inst_length });
        if (late.mode == .verify) try late.fields.append(gpa, .{
            .offset = reloc.inst_offset,
            .before = reloc.source_offset,
            .target = reloc.target_code,
            .addend = reloc.target_offset,
        });
        if (!isJump(code[reloc.inst_offset..][0..reloc.inst_length])) continue;
        assert(reloc.target_offset == 0);
        late.jumps.appendAssumeCapacity(.{
            .offset = reloc.inst_offset,
            .length = reloc.inst_length,
            .target = reloc.target_code,
            .stays_long = reloc.stays_long,
        });
    }
    try late.blocks.ensureTotalCapacityPrecise(gpa, emit.lower.mir.loop_blocks.len);
    for (emit.lower.mir.loop_blocks) |block| {
        const start = offsets[block.start];
        const end = offsets[block.end];
        if (start < end) late.blocks.appendAssumeCapacity(.{ .start = start, .end = end, .always = late.mode == .jumps });
    }

    if (late.jumps.items.len + late.blocks.items.len > 0) {
        late.relax = try .init(gpa, @intCast(code.len), late.jumps.items, late.blocks.items);
        const relax = &late.relax.?;
        late.old = try gpa.dupe(u8, code);
        emit.w.undo(code.len);
        try relax.write(late.old, emit.w);
        late.cursor = .{ .relax = relax };
        var cursor = late.cursor;
        var jump: usize = 0;
        for (emit.relocs.items) |*reloc| {
            if (jump < late.jumps.items.len and late.jumps.items[jump].offset == reloc.inst_offset) {
                if (!relax.is_long[jump]) {
                    reloc.inst_length = @intCast(relax.lengthOf(jump));
                    reloc.source_offset = reloc.inst_length - 1;
                    reloc.source_length = 1;
                }
                reloc.target_code = relax.targetOf(jump);
                jump += 1;
            } else reloc.target_code = relax.at(reloc.target_code);
            reloc.inst_offset = cursor.at(reloc.inst_offset);
        }
    } else if (late.mode == .verify) late.old = try gpa.dupe(u8, code);

    for (emit.table_relocs.items) |*reloc| {
        const offset = late.at(reloc.source_offset);
        try late.addPlace(gpa, .table_address, reloc.source_offset, offset);
        reloc.source_offset = offset;
    }
    var cursor = late.cursor;
    for (late.relocs.items) |*reloc| {
        // The end can also be the start of a block with padding.
        const offset = if (late.relax != null) cursor.at(reloc.end - 4) else reloc.end - 4;
        try late.addPlace(gpa, .relocation, reloc.end - 4, offset);
        try emit.addReloc(offset + 4, &reloc.info);
    }
    late.is_final = true;
}

/// Checks the final code. The addresses of the linker are not in it yet.
pub fn check(late: *LateOffsets, emit: *Emit) Emit.Error!void {
    if (late.mode != .verify) return;
    const gpa = emit.bin_file.comp.gpa;
    for (emit.lower.mir.table) |entry| {
        const offset = emit.code_offset_mapping.items[entry];
        try late.addPlace(gpa, .table_entry, offset, late.at(offset));
    }
    // Those of the instructions with an offset between instructions are already there.
    try late.starts.appendSlice(gpa, emit.code_offset_mapping.items);
    std.mem.sort(u32, late.starts.items, {}, std.sort.asc(u32));
    var starts_len: usize = 0;
    for (late.starts.items) |start| {
        if (start == late.old.len or starts_len > 0 and late.starts.items[starts_len - 1] == start) continue;
        late.starts.items[starts_len] = start;
        starts_len += 1;
    }
    const relax_check: RelaxCheck = .{
        .old = late.old,
        .starts = late.starts.items[0..starts_len],
        .new = emit.w.buffered(),
        .fields = late.fields.items,
        .places = late.places.items,
    };
    relax_check.run(gpa) catch |err| switch (err) {
        error.RelaxCheckFailed => return emit.fail("wrong code after choosing the lengths of jumps (Zig compiler bug)", .{}),
        else => |e| return e,
    };
}

/// Whether the instruction is a jump that can have an offset of four bytes or of one.
fn isJump(bytes: []const u8) bool {
    return switch (bytes[0]) {
        0xe9 => bytes.len == 5,
        0x0f => bytes.len == 6 and bytes[1] & 0xf0 == 0x80,
        else => false,
    };
}

fn addPlace(late: *LateOffsets, gpa: Allocator, kind: RelaxCheck.Place.Kind, old: u32, new: u32) Allocator.Error!void {
    if (late.mode == .verify) try late.places.append(gpa, .{ .kind = kind, .old = old, .new = new });
}

const LateOffsets = @This();

const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const Emit = @import("Emit.zig");
const Mir = @import("Mir.zig");
const MovedScopes = @import("MovedScopes.zig");
const Relax = @import("Relax.zig");
const RelaxCheck = @import("RelaxCheck.zig");
const std = @import("std");
