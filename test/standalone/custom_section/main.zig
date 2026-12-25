//! Reads sections with a custom name as arrays, from `__start_name` to `__stop_name`.
const std = @import("std");
const builtin = @import("builtin");
const elf = std.elf;
const linux = std.os.linux;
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

// Nothing except `__start_links` refers to the entries.
const Link = extern struct { id: u64, value: *const u64, call: *const fn () callconv(.c) u64 };
var link_value: u64 = 10;
fn linkCall() callconv(.c) u64 {
    return link_value + 1;
}
export var link_a: Link linksection("links") = .{ .id = 1, .value = &link_value, .call = &linkCall };
export var link_b: Link linksection("links") = .{ .id = 2, .value = &link_value, .call = &linkCall };

// Nothing refers to these. There is no `__start_name` for such names, but the system or a tool can read them.
const Pointer = *const fn () callconv(.c) u64;
export const registry_a: Pointer linksection(".registry") = &linkCall;
const registry_b: Pointer linksection(".registry") = &linkCall;
export const ctors_a: Pointer linksection(".ctors") = &linkCall;
const ctors_b: Pointer linksection(".ctors") = &linkCall;
export const fini_a: Pointer linksection(".fini_array") = &linkCall;
const fini_b: Pointer linksection(".fini_array") = &linkCall;
comptime {
    _ = &registry_b;
    _ = &ctors_b;
    _ = &fini_b;
}

var init_count: u32 = 0;
fn initCall() callconv(.c) void {
    init_count += 1;
}
export const init_a: *const fn () callconv(.c) void linksection(".init_array") = &initCall;
const init_b: *const fn () callconv(.c) void linksection(".init_array") = &initCall;
export const init_priority_a: *const fn () callconv(.c) void linksection(".init_array.5") = &initCall;
const init_priority_b: *const fn () callconv(.c) void linksection(".init_array.5") = &initCall;
comptime {
    _ = &init_b;
    _ = &init_priority_b;
}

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

    const links = Section("links", Link).entries();
    if (links.len != 2) std.debug.panic("links: {d} entries", .{links.len});
    for (links) |*link| {
        // The pointers must not be null, `volatile` keeps the check.
        const addresses: *const volatile [3]usize = @ptrCast(link);
        if (addresses[1] != @intFromPtr(&link_value) or addresses[2] != @intFromPtr(&linkCall))
            std.debug.panic("links: {any}", .{addresses.*});
        if (link.value.* != 10 or link.call() != 11) std.debug.panic("links: wrong value", .{});
    }

    checkPointers(".registry");
    checkPointers(".ctors");
    checkPointers(".fini_array");
    // LLVM removes the ones without an export.
    if (init_count != 4 and !(init_count == 2 and builtin.zig_backend == .stage2_llvm))
        std.debug.panic("{d} init functions", .{init_count});

    checkGaps("gaps");
    // The section contains the initial values for each thread.
    checkGaps("tls");
    checkThread();
    const thread = std.Thread.spawn(.{}, checkThread, .{}) catch |err| std.debug.panic("{t}", .{err});
    thread.join();
}

/// Finds the section with the section headers of the program.
fn checkPointers(name: []const u8) void {
    // The addresses in the file are not final then.
    if (builtin.position_independent_executable) return;
    var buffer: [1 << 16]u8 = undefined;
    const fd: i32 = @intCast(linux.open("/proc/self/exe", .{}, 0));
    defer _ = linux.close(fd);
    const ehdr = read(fd, elf.Elf64_Ehdr, 0);
    const names = read(fd, elf.Elf64_Shdr, ehdr.e_shoff + @as(u64, ehdr.e_shstrndx) * @sizeOf(elf.Elf64_Shdr));
    std.debug.assert(linux.pread(fd, &buffer, names.sh_size, @intCast(names.sh_offset)) == names.sh_size);
    for (0..ehdr.e_shnum) |i| {
        const shdr = read(fd, elf.Elf64_Shdr, ehdr.e_shoff + i * @sizeOf(elf.Elf64_Shdr));
        if (!std.mem.eql(u8, std.mem.sliceTo(buffer[shdr.sh_name..], 0), name)) continue;
        const count = shdr.sh_size / @sizeOf(usize);
        if (count != 2 and !(count == 1 and builtin.zig_backend == .stage2_llvm))
            std.debug.panic("{s}: {d} entries", .{ name, count });
        for (0..count) |entry| {
            const address = read(fd, usize, shdr.sh_offset + entry * @sizeOf(usize));
            if (address != @intFromPtr(&linkCall)) std.debug.panic("{s}: entry {d} is {x}", .{ name, entry, address });
        }
        return;
    }
    std.debug.panic("no section {s}", .{name});
}

fn read(fd: i32, comptime T: type, offset: u64) T {
    var value: T = undefined;
    std.debug.assert(linux.pread(fd, std.mem.asBytes(&value).ptr, @sizeOf(T), @intCast(offset)) == @sizeOf(T));
    return value;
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
