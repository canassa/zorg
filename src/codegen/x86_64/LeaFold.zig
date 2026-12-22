//! Folds the `lea` of a pointer into the memory accesses through it.
//!
//! Loads and stores of a pointer which dies there call `find` before they are generated and `fold`
//! after. An access keeps its width and count, only its address changes, so this is fine for
//! volatile memory.

/// Returns the `lea` which computed the pointer in `ptr_reg`, if it is the last instruction.
/// `last_label` is the last target of a forward jump: behind it, the pointer may come from elsewhere.
pub fn find(insts: Slice, last_label: Mir.Inst.Index, ptr_reg: Register) ?Mir.Inst.Index {
    if (last_label >= insts.len) return null;
    const lea: Mir.Inst.Index = @intCast(insts.len - 1);
    if (insts.items(.tag)[lea] != .lea or insts.items(.ops)[lea] != .rm) return null;
    const rx = insts.items(.data)[lea].rx;
    return if (rx.fixes == ._ and isSame(rx.r1, ptr_reg)) lea else null;
}

/// Replaces `lea` if nothing but moves follow it, where only their addresses use its result.
pub fn fold(insts: Slice, extra: []u32, lea: Mir.Inst.Index) void {
    const lea_rx = insts.items(.data)[lea].rx;
    const ptr_reg = lea_rx.r1;
    const lea_mem = memory(extra, lea_rx.payload);
    if (lea_mem.info.mod != .rm) return;
    const base_reg: Register = switch (lea_mem.info.base) {
        .reg => @fromBackingInt(@intCast(lea_mem.base)),
        .frame => .none,
        else => return,
    };

    var payloads_buf: [2]u32 = undefined;
    var payloads: std.ArrayList(u32) = .initBuffer(&payloads_buf);
    var clobbered = false;
    for (
        insts.items(.tag)[lea + 1 ..],
        insts.items(.ops)[lea + 1 ..],
        insts.items(.data)[lea + 1 ..],
    ) |tag, op, data| {
        switch (tag) {
            .mov, .movzx, .mova, .movu => {},
            else => return,
        }
        const payload = switch (op) {
            .rm, .mr => data.rx.payload,
            .mi_s, .mi_u => data.x.payload + 1,
            else => return,
        };
        const mem = memory(extra, payload);
        if (mem.info.mod != .rm or isSame(mem.info.index, ptr_reg)) return;
        if (mem.info.base == .reg and isSame(@fromBackingInt(@intCast(mem.base)), ptr_reg)) {
            if (clobbered or mem.info.index != .none) return;
            _ = std.math.add(i32, @bitCast(mem.off), @bitCast(lea_mem.off)) catch return;
            payloads.appendBounded(payload) catch return;
        }
        switch (op) {
            .rm => for ([_]Register{ ptr_reg, base_reg, lea_mem.info.index }) |reg| {
                if (isSame(reg, data.rx.r1)) clobbered = true;
            },
            // Storing the pointer itself.
            .mr => if (isSame(data.rx.r1, ptr_reg)) return,
            else => {},
        }
    }
    if (payloads.items.len == 0) return;

    for (payloads.items) |payload| {
        var mem = memory(extra, payload);
        mem.info.base = lea_mem.info.base;
        mem.info.index = lea_mem.info.index;
        mem.info.scale = lea_mem.info.scale;
        mem.base = lea_mem.base;
        mem.off = @bitCast(@as(i32, @bitCast(mem.off)) + @as(i32, @bitCast(lea_mem.off)));
        extra[payload..][0..3].* = .{ @bitCast(mem.info), mem.base, mem.off };
    }
    insts.items(.tag)[lea] = .pseudo;
    insts.items(.ops)[lea] = .pseudo_dead_none;
}

fn isSame(a: Register, b: Register) bool {
    return a != .none and b != .none and a.id() == b.id();
}

/// The fields of `Mir.Memory` in order, see `CodeGen.addExtra`.
fn memory(extra: []const u32, payload: u32) Mir.Memory {
    const info, const base, const off, const rest = extra[payload..][0..4].*;
    return .{ .info = @bitCast(info), .base = base, .off = off, .extra = rest };
}

const Slice = std.MultiArrayList(Mir.Inst).Slice;

const Mir = @import("Mir.zig");
const Register = @import("bits.zig").Register;
const std = @import("std");
