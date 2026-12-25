//! Reads sections with a custom name as arrays, from `__start_name` to `__stop_name`.
const std = @import("std");
const Entry = extern struct { id: u64, check: u64 };
const Triple = extern struct { id: u64, check: u64, zero: u64 = 0 };

export var mixed_a: Entry linksection("mixed") = .{ .id = 100, .check = ~@as(u64, 100) };
export var mixed_b: Entry linksection("mixed") = .{ .id = 200, .check = ~@as(u64, 200) };

export var byte_a: u8 linksection("bytes") = 1;
export var byte_b: u8 linksection("bytes") = 2;
export var byte_c: u8 linksection("bytes") = 3;

export var word_a: u64 linksection("words") = 1;
export var word_b: u64 linksection("words") = 2;
export var word_c: u64 linksection("words") = 3;

export const triple_a: Triple linksection("triples") = .{ .id = 1, .check = ~@as(u64, 1) };
export const triple_b: Triple linksection("triples") = .{ .id = 2, .check = ~@as(u64, 2) };
export const triple_c: Triple linksection("triples") = .{ .id = 3, .check = ~@as(u64, 3) };

// The alignment needs a gap here, whatever the order is.
export var gap_a: u8 linksection("gaps") = 0xff;
export var gap_b: u64 align(64) linksection("gaps") = 0xff;
export var gap_c: u8 linksection("gaps") = 0xff;
export var gap_d: u64 align(64) linksection("gaps") = 0xff;

export threadlocal var tls_a: u8 linksection("tls") = 0xff;
export threadlocal var tls_b: u64 align(64) linksection("tls") = 0xff;
export threadlocal var tls_c: u8 linksection("tls") = 0xff;
export threadlocal var tls_d: u64 align(64) linksection("tls") = 0xff;
threadlocal var tls_normal: u32 = 5;

fn Section(comptime name: []const u8, comptime T: type) type {
    return struct {
        const start = @extern([*]const T, .{ .name = "__start_" ++ name });
        const stop = @extern([*]const T, .{ .name = "__stop_" ++ name });
        fn entries() []const T {
            const size = @intFromPtr(stop) - @intFromPtr(start);
            if (size % @sizeOf(T) != 0) std.debug.panic("{s}: {d} bytes", .{ name, size });
            return start[0 .. size / @sizeOf(T)];
        }
    };
}

fn check(name: []const u8, entries: anytype, sum: u64, count: usize) void {
    var actual_sum: u64 = 0;
    for (entries) |entry| switch (@TypeOf(entry)) {
        u8, u64 => actual_sum += entry,
        else => {
            if (entry.check != ~entry.id) std.debug.panic("{s}: wrong entry {any}", .{ name, entry });
            actual_sum += entry.id;
        },
    };
    if (actual_sum != sum or entries.len != count)
        std.debug.panic("{s}: {d} entries, sum {d}", .{ name, entries.len, actual_sum });
}

pub fn main() void {
    // C objects have the entries 1, 10, 2 and 20.
    check("mixed", Section("mixed", Entry).entries(), 333, 6);
    check("bytes", Section("bytes", u8).entries(), 6, 3);
    check("words", Section("words", u64).entries(), 6, 3);
    check("triples", Section("triples", Triple).entries(), 6, 3);

    checkGaps("gaps");
    // The section contains the initial values for each thread.
    checkGaps("tls");
    checkThread();
    const thread = std.Thread.spawn(.{}, checkThread, .{}) catch |err| std.debug.panic("{t}", .{err});
    thread.join();
}

fn checkGaps(comptime name: []const u8) void {
    const bytes = Section(name, u8).entries();
    var used: usize = 0;
    for (bytes) |byte| switch (byte) {
        0 => {},
        0xff => used += 1,
        else => std.debug.panic("{s}: byte {x}", .{ name, byte }),
    };
    if (used != 4 or bytes.len > 4 * 64) std.debug.panic("{s}: {d} bytes, {d} used", .{ name, bytes.len, used });
}

fn checkThread() void {
    if (tls_a != 0xff or tls_b != 0xff or tls_c != 0xff or tls_d != 0xff or tls_normal != 5)
        std.debug.panic("wrong thread-local variable", .{});
    tls_a = 1;
    tls_d = 2;
    tls_normal = 3;
}
