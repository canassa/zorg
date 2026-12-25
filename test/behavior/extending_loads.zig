const builtin = @import("builtin");
const std = @import("std");
const expectEqual = std.testing.expectEqual;

/// Loads a small integer and converts it, with the pointer and the value in many places.
fn Loads(comptime Small: type, comptime Large: type) type {
    return struct {
        const Item = struct { before: Small, value: Small, after: Small };

        noinline fn direct(ptr: *const Small) Large {
            return ptr.*;
        }

        noinline fn field(item: *const Item) Large {
            return item.value;
        }

        noinline fn element(items: []const Small, index: usize) Large {
            return items[index];
        }

        noinline fn usedTwice(ptr: *const Small, small: *Small) Large {
            const value = ptr.*;
            const large: Large = value;
            small.* = value;
            return large;
        }

        noinline fn overwritten(ptr: *Small, new: Small) Large {
            const value = ptr.*;
            ptr.* = new;
            return value;
        }

        noinline fn sum(items: []const Small) Large {
            var result: Large = 0;
            for (items) |item| result +%= item;
            return result;
        }

        noinline fn largest(items: []const Small) struct { Small, Large } {
            var small: Small = items[0];
            var large: Large = items[0];
            for (items) |item| {
                if (item > small) small = item;
                large = @max(large, item);
            }
            return .{ small, large };
        }

        noinline fn choose(a: *const Small, b: *const Small, first: bool) Large {
            const value = if (first) a.* else b.*;
            return value;
        }

        /// Nothing else than the low bytes of `large` may change.
        noinline fn insert(large: *align(1) Large, ptr: *const Small) void {
            const bytes: *[@sizeOf(Large)]u8 = @ptrCast(large);
            bytes[0..@sizeOf(Small)].* = @bitCast(ptr.*);
        }

        fn check(values: [4]Small) !void {
            var expected_sum: Large = 0;
            var expected_largest: Small = values[0];
            for (&values, 0..) |*value, i| {
                const large: Large = @intCast(@as(i128, value.*));
                expected_sum +%= large;
                expected_largest = @max(expected_largest, value.*);
                try expectEqual(large, direct(value));
                try expectEqual(large, field(&.{ .before = values[0], .value = value.*, .after = values[3] }));
                try expectEqual(large, element(&values, i));
                var small: Small = undefined;
                try expectEqual(large, usedTwice(value, &small));
                try expectEqual(value.*, small);
                small = value.*;
                try expectEqual(large, overwritten(&small, values[3 - i]));
                try expectEqual(values[3 - i], small);
                try expectEqual(large, choose(value, &values[3 - i], true));
                try expectEqual(@as(Large, values[3 - i]), choose(value, &values[3 - i], false));
                if (builtin.cpu.arch.endian() == .little and @sizeOf(Small) * 8 == @bitSizeOf(Small)) {
                    const Unsigned = @Int(.unsigned, @bitSizeOf(Large));
                    var other: Large = @bitCast(~@as(Unsigned, 0) / 3);
                    insert(&other, value);
                    const mask: Unsigned = std.math.maxInt(@Int(.unsigned, @bitSizeOf(Small)));
                    const low: @Int(.unsigned, @bitSizeOf(Small)) = @bitCast(value.*);
                    try expectEqual(~@as(Unsigned, 0) / 3 & ~mask | low, @as(Unsigned, @bitCast(other)));
                }
            }
            try expectEqual(expected_sum, sum(&values));
            const small, const large = largest(&values);
            try expectEqual(expected_largest, small);
            try expectEqual(@as(Large, expected_largest), large);
        }
    };
}

test "load a small integer and make it larger" {
    inline for (.{ u32, i32, u64, i64 }) |Large| inline for (.{ u8, i8, u16, i16, u32, i32, u7, i7, u13, i13, u31, i31 }) |Small| {
        const small = @typeInfo(Small).int;
        const large = @typeInfo(Large).int;
        if (small.bits >= large.bits or small.signedness == .signed and large.signedness == .unsigned) continue;
        const max = std.math.maxInt(Small);
        const min = std.math.minInt(Small);
        try Loads(Small, Large).check(.{ max, min, 1, max - 1 });
        try Loads(Small, Large).check(.{ 0, min + 1, max / 2, max / 2 + 1 });
    };
}

noinline fn boolToInt(ptr: *const bool) u64 {
    return @intFromBool(ptr.*);
}

test "load a bool and make it an integer" {
    try expectEqual(1, boolToInt(&true));
    try expectEqual(0, boolToInt(&false));
}
