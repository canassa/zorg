//! `--debug-registers=` makes a backend that uses `register_manager.zig` run out of registers early and
//! take them in a random order. This finds wrong code that otherwise needs a function with many values.
//!
//! The registers an instruction asks for by name are not limited, and one that needs more than the limit
//! gets them. So all code still compiles, and it must do the same.

const Options = @This();

/// How many general purpose and vector registers a function may use. 0 is no limit.
gp: u8 = 0,
vector: u8 = 0,
/// Which registers these are, and the order in which free registers and victims are taken.
/// With 0, they are the first ones in the usual order.
seed: u64 = 0,
/// Only for functions with this hash of the name, to find the one that breaks.
first: u16 = 0,
last: u16 = std.math.maxInt(u16),

/// The format is `gp,vector[,seed[,first-last]]`, with a hexadecimal range.
pub fn parse(arg: []const u8) ?Options {
    var options: Options = .{};
    var it = std.mem.splitScalar(u8, arg, ',');
    options.gp = std.fmt.parseInt(u8, it.first(), 10) catch return null;
    options.vector = std.fmt.parseInt(u8, it.next() orelse return null, 10) catch return null;
    if (it.next()) |seed| options.seed = std.fmt.parseInt(u64, seed, 10) catch return null;
    if (it.next()) |range| {
        const dash = std.mem.findScalar(u8, range, '-') orelse return null;
        options.first = std.fmt.parseInt(u16, range[0..dash], 16) catch return null;
        options.last = std.fmt.parseInt(u16, range[dash + 1 ..], 16) catch return null;
    }
    return if (it.next() == null) options else null;
}

pub fn cacheKey(options: ?Options) [5]u64 {
    const o = options orelse return @splat(std.math.maxInt(u64));
    return .{ o.gp, o.vector, o.seed, o.first, o.last };
}

/// The choices for one function.
pub fn Function(comptime RegisterBitSet: type) type {
    return struct {
        /// All general purpose and vector registers. The x87 registers are a stack, so their order is fixed.
        classes: RegisterBitSet,
        /// The registers to use.
        allowed: RegisterBitSet,
        random: ?std.Random.SplitMix64,

        const Self = @This();

        /// `null` if the function is not in the range. `reserved` are not for
        /// the allocator. The same function always gets the same registers.
        pub fn init(options: Options, name: []const u8, gp: RegisterBitSet, vector: RegisterBitSet, reserved: RegisterBitSet) ?Self {
            const hash = std.hash.Wyhash.hash(0, name);
            const part: u16 = @truncate(hash);
            if (part < options.first or part > options.last) return null;
            if (options.last - options.first < std.math.maxInt(u16))
                std.debug.print("--debug-registers: {x:0>4} {s}\n", .{ part, name });
            var self: Self = .{
                .classes = gp.unionWith(vector),
                .allowed = gp.unionWith(vector),
                .random = if (options.seed == 0) null else .init(hash ^ (options.seed *% 0x9e3779b97f4a7c15)),
            };
            for ([_]u8{ options.gp, options.vector }, [_]RegisterBitSet{ gp, vector }) |limit, class| {
                if (limit == 0) continue;
                self.allowed = self.allowed.differenceWith(class);
                self.allowed.setUnion(self.some(class.differenceWith(reserved), limit));
            }
            return self;
        }

        /// `count` of the free registers, or `null` if there are not enough within the limit.
        pub fn chooseFree(self: *Self, free: RegisterBitSet, count: usize) ?RegisterBitSet {
            const usable = free.intersectWith(self.allowed);
            return if (usable.count() < count) null else self.some(usable, count);
        }

        /// `count` of `usable`, most of all allowed ones, then free ones. Fewer if there are not enough.
        pub fn chooseVictims(self: *Self, usable: RegisterBitSet, free: RegisterBitSet, count: usize) RegisterBitSet {
            var result: RegisterBitSet = .empty;
            for ([_]RegisterBitSet{ self.allowed, free, .full }) |preferred| {
                const rest = usable.intersectWith(preferred).differenceWith(result);
                result.setUnion(self.some(rest, count - result.count()));
            }
            return result;
        }

        /// The order matters too, for example for the two halves of a slice.
        pub fn shuffle(self: *Self, regs: anytype) void {
            var i: usize = regs.len;
            while (i > 1) : (i -= 1) std.mem.swap(@TypeOf(regs[0]), &regs[i - 1], &regs[self.below(i) orelse return]);
        }

        fn some(self: *Self, set: RegisterBitSet, count: usize) RegisterBitSet {
            var rest = set;
            var result: RegisterBitSet = .empty;
            for (0..@min(count, set.count())) |_| {
                var it = rest.iterator(.{});
                for (0..self.below(rest.count()) orelse 0) |_| _ = it.next();
                const index = it.next().?;
                rest.unset(index);
                result.set(index);
            }
            return result;
        }

        fn below(self: *Self, limit: usize) ?usize {
            const random = if (self.random) |*random| random else return null;
            return @intCast(random.next() % limit);
        }
    };
}

const std = @import("std");

test "limits and random choices" {
    const Set = std.bit_set.Static(30);
    const testing = std.testing;
    var gp: Set = .empty;
    gp.setRangeValue(.{ .start = 0, .end = 14 }, true);
    var vector: Set = .empty;
    vector.setRangeValue(.{ .start = 14, .end = 30 }, true);

    const options = parse("4,3,7").?;
    try testing.expectEqual(null, parse("4"));
    try testing.expectEqual(null, parse("4,3,7,12"));
    var function = Function(Set).init(options, "f", gp, vector, .empty).?;
    try testing.expectEqual(4, function.allowed.intersectWith(gp).count());
    try testing.expectEqual(3, function.allowed.intersectWith(vector).count());
    try testing.expectEqual(null, function.chooseFree(gp, 5));
    try testing.expectEqual(4, function.chooseFree(gp, 4).?.count());
    // An instruction that needs more gets more, and free registers first.
    var free = gp;
    free.setRangeValue(.{ .start = 0, .end = 8 }, false);
    const victims = function.chooseVictims(gp, free, 6);
    try testing.expectEqual(6, victims.count());
    try testing.expect(victims.supersetOf(function.allowed.intersectWith(gp)));
    try testing.expect(free.supersetOf(victims.differenceWith(function.allowed)));
    try testing.expectEqual(null, Function(Set).init(parse("4,3,7,0-0").?, "f", gp, vector, .empty));
}
