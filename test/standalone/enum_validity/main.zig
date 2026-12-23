//! Checks for which values a cast to an enum, `@tagName` and `switch` panic: exactly those which no
//! tag has. Each is tried in a process of its own.

const std = @import("std");
const linux = std.os.linux;

pub const panic = std.debug.FullPanic(struct {
    fn panic(_: []const u8, _: ?usize) noreturn {
        linux.exit_group(panicked);
    }
}.panic);

const panicked = 42;
const wrong_name = 43;

fn isValid(comptime E: type, value: i128) bool {
    inline for (@typeInfo(E).@"enum".field_values) |field_value| if (field_value == value) return true;
    return false;
}

fn expectedName(comptime E: type, value: i128) []const u8 {
    const info = @typeInfo(E).@"enum";
    inline for (info.field_names, info.field_values) |name, field_value| if (field_value == value) return name;
    unreachable;
}

const Operation = enum { cast, tag_name, switch_else };

noinline fn tryValue(comptime E: type, operation: Operation, value: i128) noreturn {
    @setRuntimeSafety(true);
    const Int = @typeInfo(E).@"enum".tag_type;
    var int: Int = @intCast(value);
    _ = &int;
    switch (operation) {
        .cast => {
            const e: E = @fromBackingInt(int);
            if (@backingInt(e) != int) linux.exit_group(wrong_name);
        },
        .tag_name => {
            const e: *const E = @ptrCast(&int);
            if (!std.mem.eql(u8, @tagName(e.*), expectedName(E, value))) linux.exit_group(wrong_name);
        },
        .switch_else => if (@typeInfo(E).@"enum".field_values.len > 1) {
            const e: *const E = @ptrCast(&int);
            const first: E = @fromBackingInt(@typeInfo(E).@"enum".field_values[0]);
            const is_first = switch (e.*) {
                first => true,
                else => false,
            };
            if (is_first != (@backingInt(first) == int)) linux.exit_group(wrong_name);
        },
    }
    linux.exit_group(0);
}

fn check(comptime E: type) !void {
    const info = @typeInfo(E).@"enum";
    const min = std.math.minInt(info.tag_type);
    const max = std.math.maxInt(info.tag_type);
    var bases: [info.field_values.len + 3]i128 = undefined;
    inline for (info.field_values, 0..) |value, i| bases[i] = value;
    bases[info.field_values.len..].* = .{ min, max, 0 };
    for (bases) |base| {
        var offset: i128 = -5;
        while (offset <= 5) : (offset += 1) {
            const value = base + offset;
            if (value < min or value > max) continue;
            for ([_]Operation{ .cast, .tag_name, .switch_else }) |operation| {
                // With one tag there would be no `else` prong.
                if (info.field_values.len == 1 and operation == .switch_else) continue;
                const pid: linux.pid_t = @intCast(linux.fork());
                if (pid == 0) tryValue(E, operation, value);
                var status: i32 = 0;
                if (linux.wait4(pid, &status, 0, null) != @as(usize, @intCast(pid))) return error.Wait;
                const expected: u32 = if (isValid(E, value)) 0 else panicked;
                if (!linux.W.IFEXITED(@bitCast(status)) or linux.W.EXITSTATUS(@bitCast(status)) != expected) {
                    std.debug.print("{t} of {d} to {s}: expected exit code {d}, got status {x}\n", .{
                        operation, value, @typeName(E), expected, status,
                    });
                    return error.WrongResult;
                }
            }
        }
    }
}

pub fn main() !void {
    try check(enum { a, b, c });
    try check(enum { a, b, c, d, e, f, g });
    try check(enum(u2) { a, b, c });
    try check(enum(u8) { a = 200, b, c, d, e = 255 });
    try check(enum(u8) { a = 7 });
    try check(enum(u8) { a = 251, b, c, d, e });
    try check(enum(u5) { a = 5, b = 7, c = 9, d = 10, e = 20 });
    try check(enum(i3) { a = -4, b, c, d });
    try check(enum(i4) { a = -2, b = -1, c = 0, d = 1, e = 3 });
    try check(enum(i8) { a = -128, b, c, d, e });
    try check(enum(i8) { a = 0, b, c, d, e });
    try check(enum(i16) { a = 32763, b, c, d, e });
    try check(enum(u16) { a = 10, b = 400, c = 401, d = 402, e = 60000 });
    try check(enum(u32) { a = 0xffff_fff0, b, c, d, e });
    try check(enum(i33) { a = -3, b, c, d, e });
    try check(enum(u64) { a = std.math.maxInt(u64) - 4, b, c, d, e });
    try check(enum(u64) { a = 1 << 63, b, c = (1 << 63) + 3, d, e });
    try check(enum(i64) { a = std.math.minInt(i64), b, c, d, e = std.math.minInt(i64) + 6 });
    try check(enum(u65) { a = 1 << 64, b, c, d });
    try check(enum(i100) { a = -50, b, c, d, e = 4 });
}
