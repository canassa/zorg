//! Checks what `Relax` did to a function, without using anything that it calculated.
//!
//! Goes through the instructions of the old and the new code side by side. Each one has to have the same
//! bytes, except for the offset of a jump, whose target has to be the same instruction as before. Between
//! two instructions there can only be padding. This gives the new place of every instruction, and so
//! also that of everything that refers to one.

/// The code before the change, and where its instructions start, in order. Several instructions can count as one if
/// nothing refers to the later ones and none of them has a field.
old: []const u8,
starts: []const u32,
/// The final code.
new: []const u8,
/// The offsets between instructions of the function, in the order of the code.
fields: []const Field,
places: []const Place,

/// Offsets are those before the change if nothing else is said.
pub const Field = struct {
    /// Of the instruction.
    offset: u32,
    /// Bytes of the instruction in front of the field.
    before: u8,
    /// What the field has to point to, relative to the end of the instruction.
    target: u32,
    addend: i32 = 0,
};

/// Something outside of the code that refers to it.
pub const Place = struct {
    kind: Kind,
    old: u32,
    new: u32,

    pub const Kind = enum { relocation, debug_info, table_entry, table_address };
};

pub const Error = error{RelaxCheckFailed} || Allocator.Error;

pub fn run(check: RelaxCheck, gpa: Allocator) Error!void {
    // Where each instruction starts now. One more for the end.
    const moved = try gpa.alloc(u32, check.starts.len + 1);
    defer gpa.free(moved);

    var pos: u32 = 0;
    var field: usize = 0;
    for (check.starts, 0..) |start, index| {
        const end = check.endOf(index);
        const has_field = field < check.fields.len and check.fields[field].offset == start;
        const is_jump = has_field and isLongJump(check.old[start..end]);
        if (!check.isAt(pos, start, end, is_jump, has_field, field)) {
            while (paddingAt(check.new[pos..])) |len| pos += len;
            if (!check.isAt(pos, start, end, is_jump, has_field, field)) return failed("another instruction than at", start, pos);
        }
        moved[index] = pos;
        pos += if (is_jump) jumpLength(check.new[pos..]).? else end - start;
        while (field < check.fields.len and check.fields[field].offset == start) field += 1;
    }
    moved[check.starts.len] = pos;
    if (pos != check.new.len) return failed("more code than before", @intCast(check.old.len), pos);
    if (field != check.fields.len) return failed("an offset that is in no instruction, at", check.fields[field].offset, pos);

    for (check.fields) |f| {
        const index = check.indexOf(f.offset);
        const old = check.old[f.offset..check.endOf(index)];
        const new = check.new[moved[index]..];
        const len: u32, const before: u32 = if (isLongJump(old)) .{
            jumpLength(new).?,
            if (jumpLength(new).? == 6) 2 else 1,
        } else .{ @intCast(old.len), f.before };
        const value: i32 = if (fieldLength(len, before) == 1)
            @as(i8, @bitCast(new[before]))
        else
            std.mem.readInt(i32, new[before..][0..4], .little);
        const target = try check.newStart(moved, f.target);
        if (@as(i64, moved[index]) + len + value != @as(i64, target) + f.addend)
            return failed("another target for the offset at", f.offset, moved[index]);
    }

    for (check.places) |place| {
        const new = switch (place.kind) {
            .debug_info, .table_entry => try check.newStart(moved, place.old),
            .relocation, .table_address => new: {
                const index = check.indexOf(place.old);
                break :new moved[index] + place.old - check.starts[index];
            },
        };
        if (new != place.new) {
            if (!@import("builtin").is_test) std.log.err("relax check: {t}", .{place.kind});
            return failed("another place for", place.old, place.new);
        }
    }
}

/// Whether the instruction from `start` to `end` is at `pos` in the new code.
fn isAt(check: RelaxCheck, pos: u32, start: u32, end: u32, is_jump: bool, has_field: bool, field: usize) bool {
    const old = check.old[start..end];
    const new = check.new[@min(pos, check.new.len)..];
    if (is_jump) {
        _ = jumpLength(new) orelse return false;
        return conditionOf(new) == conditionOf(old);
    }
    if (new.len < old.len) return false;
    if (!has_field) return std.mem.eql(u8, old, new[0..old.len]);
    // Only the value of the field is new.
    const before = check.fields[field].before;
    const after = before + fieldLength(@intCast(old.len), before);
    return std.mem.eql(u8, old[0..before], new[0..before]) and std.mem.eql(u8, old[after..], new[after..old.len]);
}

fn fieldLength(len: u32, before: u32) u32 {
    return if (len - before < 4) 1 else 4;
}

fn endOf(check: RelaxCheck, index: usize) u32 {
    return if (index + 1 < check.starts.len) check.starts[index + 1] else @intCast(check.old.len);
}

/// The instruction that contains the byte at `offset`.
fn indexOf(check: RelaxCheck, offset: u32) usize {
    return std.sort.upperBound(u32, check.starts, offset, struct {
        fn compare(a: u32, b: u32) std.math.Order {
            return std.math.order(a, b);
        }
    }.compare) - 1;
}

fn newStart(check: RelaxCheck, moved: []const u32, offset: u32) Error!u32 {
    if (offset == check.old.len) return moved[check.starts.len];
    const index = check.indexOf(offset);
    if (check.starts[index] != offset) return failed("not the start of an instruction", offset, moved[index]);
    return moved[index];
}

fn isLongJump(bytes: []const u8) bool {
    return bytes.len == 5 and bytes[0] == 0xe9 or bytes.len == 6 and bytes[0] == 0x0f and bytes[1] & 0xf0 == 0x80;
}

/// The length of the jump that `bytes` start with, or null if it is something else.
fn jumpLength(bytes: []const u8) ?u32 {
    if (bytes.len < 2) return null;
    return switch (bytes[0]) {
        0xeb, 0x70...0x7f => 2,
        0xe9 => if (bytes.len < 5) null else 5,
        0x0f => if (bytes.len < 6 or bytes[1] & 0xf0 != 0x80) null else 6,
        else => null,
    };
}

/// The condition of a jump, or 16 for one without.
fn conditionOf(bytes: []const u8) u8 {
    return switch (bytes[0]) {
        0xeb, 0xe9 => 16,
        0x0f => bytes[1] & 0xf,
        else => bytes[0] & 0xf,
    };
}

/// The length of the `nop` that `bytes` start with.
fn paddingAt(bytes: []const u8) ?u32 {
    const forms = [_][]const u8{
        "\x90",                         "\x66\x90",                         "\x0f\x1f\x00",                         "\x0f\x1f\x40\x00", "\x0f\x1f\x44\x00\x00", "\x66\x0f\x1f\x44\x00\x00",
        "\x0f\x1f\x80\x00\x00\x00\x00", "\x0f\x1f\x84\x00\x00\x00\x00\x00", "\x66\x0f\x1f\x84\x00\x00\x00\x00\x00",
    };
    for (forms) |form| if (std.mem.startsWith(u8, bytes, form)) return @intCast(form.len);
    return null;
}

fn failed(what: []const u8, old: u32, new: u32) error{RelaxCheckFailed} {
    if (!@import("builtin").is_test) std.log.err("relax check: {s} 0x{x}, now 0x{x}", .{ what, old, new });
    return error.RelaxCheckFailed;
}

const RelaxCheck = @This();

const Allocator = std.mem.Allocator;
const std = @import("std");
