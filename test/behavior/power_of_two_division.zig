const std = @import("std");
const expectEqual = std.testing.expectEqual;

fn divide(comptime T: type) !void {
    const S = struct {
        noinline fn div(x: T, comptime d: T) T {
            return x / d;
        }
        noinline fn rem(x: T, comptime d: T) T {
            return x % d;
        }
        noinline fn both(x: T, comptime d: T) T {
            return @divFloor(x, d) ^ @mod(x, d) ^ x;
        }
        noinline fn reference(x: T, d: T) [2]T {
            return .{ x / d, x % d };
        }
    };
    const max = std.math.maxInt(T);
    inline for (0..@bitSizeOf(T)) |shift| {
        const d: T = 1 << shift;
        for ([_]T{ 0, 1, max / 3, max / 2, max - max / 5, max - 1, max, d, d - 1 }) |x| {
            const quotient, const remainder = S.reference(x, d);
            try expectEqual(quotient, S.div(x, d));
            try expectEqual(remainder, S.rem(x, d));
            try expectEqual(quotient ^ remainder ^ x, S.both(x, d));
        }
    }
}

test "unsigned division by powers of two" {
    inline for (.{ u1, u7, u8, u13, u16, u31, u32, u33, u63, u64, usize, u128 }) |T| try divide(T);
}
