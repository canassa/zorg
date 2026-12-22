//! Keeps line numbers right during incremental updates.
//!
//! When an edit only moves a declaration to another line, nothing is analyzed or generated again,
//! but every line number in its debug info changes. Standard debug info has only absolute lines, so
//! this remembers where they are, and rewrites them when the update is flushed.

/// The declarations and types that moved since the last `apply`, with their new zero-based line.
moved: std.array_hash_map.Auto(InternPool.TrackedInst.Index, u32),

pub const empty: LineRefs = .{ .moved = .empty };

/// A line number in the debug info of a function, with a size that does not depend on its value.
pub const Ref = struct {
    /// In the function's `debug_info_ni` or `debug_line_ni`.
    offset: u32,
    kind: enum {
        /// The `DW_AT_call_line` of an inlined call: `addend` lines after the start of `decl`.
        call_line,
        /// The operand of a `DW_LNS_advance_line` from the start of `from` (or from line one, which
        /// is where a sequence starts) to the start of `decl`.
        advance_line,
    },
    decl: Pos,
    from: ?Pos,
    addend: u32,

    pub const Pos = struct { inst: InternPool.TrackedInst.Index, line: u32 };

    pub const call_line_size = 4;
    pub const advance_line_size = 5;

    pub fn write(ref: Ref, bytes: []u8, endian: std.lang.Endian) void {
        switch (ref.kind) {
            .call_line => std.mem.writeInt(
                u32,
                bytes[ref.offset..][0..call_line_size],
                ref.decl.line + 1 + ref.addend,
                endian,
            ),
            .advance_line => std.leb.writeSignedFixed(
                advance_line_size,
                bytes[ref.offset..][0..advance_line_size],
                @as(i35, ref.decl.line) - if (ref.from) |from| from.line else 0,
            ),
        }
    }
};

pub fn deinit(line_refs: *LineRefs, gpa: std.mem.Allocator) void {
    line_refs.moved.deinit(gpa);
    line_refs.* = undefined;
}

/// Must run after everything else in the update, so that the lines of a declaration which moved and
/// was also generated again are not taken for old ones.
pub fn apply(line_refs: *LineRefs, dwarf: *Dwarf, mf: *link.MappedFile) void {
    if (line_refs.moved.count() == 0) return;
    const zcu = dwarf.lf.comp.zcu.?;
    const ip = &zcu.intern_pool;
    for (dwarf.funcs.keys(), dwarf.funcs.values()) |nav, *func| {
        if (line_refs.moved.get(ip.getNav(nav).srcInst(ip))) |line|
            writeDeclLine(dwarf, mf, func.debug_info_ni, line);
        for (func.line_refs.items) |*ref| {
            var changed = false;
            if (line_refs.moved.get(ref.decl.inst)) |line| {
                ref.decl.line = line;
                changed = true;
            }
            if (ref.from) |*from| if (line_refs.moved.get(from.inst)) |line| {
                from.line = line;
                changed = true;
            };
            if (changed) ref.write(switch (ref.kind) {
                .call_line => func.debug_info_ni,
                .advance_line => func.debug_line_ni,
            }.unwrap().?.slice(mf), dwarf.endian);
        }
    }
    for (dwarf.globals.keys(), dwarf.globals.values()) |nav, *global| {
        if (line_refs.moved.get(ip.getNav(nav).srcInst(ip))) |line|
            writeDeclLine(dwarf, mf, global.debug_info_ni, line);
    }
    for (dwarf.decls.keys(), dwarf.decls.values()) |inst, *decl| {
        if (line_refs.moved.get(inst)) |line| writeDeclLine(dwarf, mf, decl.debug_info_ni, line);
    }
    for (dwarf.const_pool.values.keys(), dwarf.consts.items) |val, *@"const"| {
        // A type with a name shares the node of the global it is named after.
        const inst = switch (ip.indexToKey(val)) {
            .struct_type => inst: {
                const loaded = ip.loadStructType(val);
                break :inst if (loaded.name_nav == .none) loaded.zir_index else continue;
            },
            .union_type => inst: {
                const loaded = ip.loadUnionType(val);
                break :inst if (loaded.name_nav == .none) loaded.zir_index else continue;
            },
            .enum_type => inst: {
                const loaded = ip.loadEnumType(val);
                break :inst if (loaded.name_nav == .none) loaded.zir_index.unwrap() orelse continue else continue;
            },
            .opaque_type => inst: {
                const loaded = ip.loadOpaqueType(val);
                break :inst if (loaded.name_nav == .none) loaded.zir_index else continue;
            },
            else => continue,
        };
        if (line_refs.moved.get(inst)) |line| writeDeclLine(dwarf, mf, @"const".debug_info_ni, line);
    }
    line_refs.moved.clearRetainingCapacity();
}

/// Overwrites the `DW_AT_decl_line` of the DIE at the start of `ni`, if it has one.
fn writeDeclLine(dwarf: *Dwarf, mf: *link.MappedFile, ni: link.MappedFile.Node.Index.Optional, line: u32) void {
    const bytes = (ni.unwrap() orelse return).slice(mf);
    var r: std.Io.Reader = .fixed(bytes);
    const code = r.takeLeb128(u16) catch return;
    if (!Dwarf.AbbrevCode.hasDeclLine(code)) return;
    const offset = r.seek + dwarf.secOffsetSize();
    std.mem.writeInt(u32, bytes[offset..][0..4], line + 1, dwarf.endian);
}

const Dwarf = @import("../Dwarf2.zig");
const InternPool = @import("../../InternPool.zig");
const LineRefs = @This();
const link = @import("../../link.zig");
const std = @import("std");
