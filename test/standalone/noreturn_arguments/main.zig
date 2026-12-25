const std = @import("std");

const Record = struct { a: u64, b: [3]u32, c: u8, d: ?u16 };
const Done = *const fn (*const Record, *const u64, []const u16, u64) noreturn;

/// Which call of `run` does not return. Every one continues with the next.
var step: u64 = 0;
var expected: struct { record: Record, number: u64, items: [5]u16, len: usize, copy: u64 } = undefined;
var done_functions: [2]Done = .{ first, second };

fn check(record: *const Record, number: *const u64, items: []const u16, copy: u64) noreturn {
    if (!std.meta.eql(record.*, expected.record)) fail("record");
    if (number.* != expected.number) fail("number");
    if (!std.mem.eql(u16, items, expected.items[0..expected.len])) fail("items");
    if (copy != expected.copy) fail("copy");
    step += 1;
    run(done_functions[step & 1]);
    // The last step is not one of them.
    if (step != 24) fail("step");
    std.process.exit(0);
}

fn fail(what: []const u8) noreturn {
    std.debug.print("step {d}: wrong {s}\n", .{ step, what });
    std.process.exit(1);
}

noinline fn first(record: *const Record, number: *const u64, items: []const u16, copy: u64) noreturn {
    check(record, number, items, copy);
}

noinline fn second(record: *const Record, number: *const u64, items: []const u16, copy: u64) noreturn {
    check(record, number, items, copy -% 1);
}

fn expect(record: Record, number: u64, items: [5]u16, len: usize, copy: u64) void {
    expected = .{ .record = record, .number = number, .items = items, .len = len, .copy = copy };
}

/// The code of the calls comes one after the other, and each of them reads the locals through their address.
noinline fn run(done: Done) void {
    const which = step;
    var a: u64 = 0x0123456789abcdef +% which;
    var b: u64 = a ^ 0x5555;
    for (0..8) |i| {
        var record: Record = .{
            .a = a,
            .b = .{ @truncate(a), @truncate(b >> 9), @truncate(b) },
            .c = @truncate(a >> 3),
            .d = if (i & 1 == 0) null else @truncate(b),
        };
        var items: [5]u16 = @splat(@truncate(a));
        items[i % 5] = @truncate(b);
        const copy = a;
        if (which == i * 3) {
            expect(record, a, items, i % 5 + 1, if (which & 1 == 0) copy else copy -% 1);
            done(&record, &a, items[0 .. i % 5 + 1], copy);
        }
        a = a *% 0x9e3779b97f4a7c15 +% i;
        record.a = a;
        record.b[i % 3] +%= 7;
        if (which == i * 3 + 1) {
            expect(record, b, items, 5, b +% copy);
            first(&record, &b, &items, b +% copy);
        }
        b +%= a >> 7;
        record.c +%= 1;
        record.d = @truncate(copy);
        items[4] = record.c;
        if (which == i * 3 + 2) {
            expect(record, b, items, 5, a -% 1);
            second(&record, &b, &items, a);
        }
    }
}

pub fn main() void {
    run(first);
}
