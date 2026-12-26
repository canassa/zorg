//! Chooses the length of the jumps of a function and the padding of its loops when all of its code is
//! known, and then moves the code.
//!
//! `Emit` writes every jump with an offset of four bytes. Here, each of them starts with an offset of
//! one byte, and gets the long one back if it does not reach its target, which can push others out of
//! reach, until nothing changes anymore. LLVM does the same in `MCAssembler::layout`.
//!
//! A block of an innermost loop gets padding in front only if it would otherwise lie on more lines of
//! 64 bytes than it has to. The processor caches decoded instructions by these lines, and reads at
//! most one of them at a time.

/// In the order of the code.
jumps: []const Jump,
blocks: []const Block,
/// For each jump, how many bytes all jumps in front of it save. One more at the end.
saved: []u32,
/// For each block, the padding in front of all blocks before it. One more at the end.
added: []u32,
/// Whether a jump keeps its offset of four bytes.
is_long: []bool,
/// For each jump, how many jumps and blocks change where its target is, and how many blocks where it is itself.
/// These stay the same in all rounds.
ends: []Ends,
/// What `saved` and `added` are a part of.
memory: []u32,
/// The size of the code before the change.
old_size: u32,

/// All offsets are those before the change.
pub const Jump = struct {
    offset: u32,
    /// With an offset of four bytes.
    length: u8,
    target: u32,
    /// Do not try the short form.
    stays_long: bool = false,

    /// The length with an offset of one byte. `0f 84` becomes `74`, and `e9` becomes `eb`.
    fn shortLength(jump: Jump) u8 {
        return if (jump.length == 5) 2 else jump.length - 4;
    }
};

const Ends = struct { target_jumps: u32, target_blocks: u32, blocks: u32 };

/// A part of an innermost loop whose instructions run one after the other.
pub const Block = struct {
    start: u32,
    end: u32,
    /// Always start at a new line.
    always: bool = false,
};

pub const line = 64;

/// `--debug-relax`
pub const Mode = enum {
    on,
    /// Decide when the jump is emitted, and start each innermost loop at a new line. Always so in Debug.
    off,
    /// Only change the lengths of jumps. Each innermost loop starts at a new line.
    jumps,
    /// Only choose the padding. Jumps are short if that is clear when they are emitted.
    loops,
    /// Like `on`, and check the result.
    verify,
};

/// After so many rounds, a jump is only short if it would be with all other jumps long.
const max_rounds = 8;

pub fn init(gpa: Allocator, old_size: u32, jumps: []const Jump, blocks: []const Block) Allocator.Error!Relax {
    const memory = try gpa.alloc(u32, jumps.len + 1 + blocks.len + 1);
    errdefer gpa.free(memory);
    const is_long = try gpa.alloc(bool, jumps.len);
    errdefer gpa.free(is_long);
    const ends = try gpa.alloc(Ends, jumps.len);
    var blocks_before: usize = 0;
    for (jumps, is_long, ends) |jump, *long, *end| {
        while (blocks_before < blocks.len and blocks[blocks_before].start <= jump.offset) blocks_before += 1;
        long.* = jump.stays_long;
        end.* = .{
            .target_jumps = @intCast(jumpsBefore(jumps, jump.target)),
            .target_blocks = @intCast(blocksUpTo(blocks, jump.target)),
            .blocks = @intCast(blocks_before),
        };
    }
    var relax: Relax = .{
        .jumps = jumps,
        .blocks = blocks,
        .saved = memory[0 .. jumps.len + 1],
        .added = memory[jumps.len + 1 ..],
        .is_long = is_long,
        .memory = memory,
        .ends = ends,
        .old_size = old_size,
    };
    var round: u32 = 0;
    while (true) : (round += 1) {
        if (round == max_rounds) relax.settle();
        relax.place();
        // Jumps only get longer. When none does, the places for which all of them reach are final.
        if (!relax.lengthen()) break;
        assert(round < max_rounds);
    }
    return relax;
}

pub fn deinit(relax: *Relax, gpa: Allocator) void {
    gpa.free(relax.memory);
    gpa.free(relax.is_long);
    gpa.free(relax.ends);
    relax.* = undefined;
}

/// Where the instruction, or the byte in it, that was at `offset` is now. In front of a block with
/// padding, that is behind the padding.
pub fn at(relax: *const Relax, offset: u32) u32 {
    return offset - relax.saved[jumpsBefore(relax.jumps, offset)] + relax.added[blocksUpTo(relax.blocks, offset)];
}

/// The length of a jump now.
pub fn lengthOf(relax: *const Relax, index: usize) u8 {
    return if (relax.is_long[index]) relax.jumps[index].length else relax.jumps[index].shortLength();
}

/// The same as `at` for many offsets that only get bigger.
pub const Cursor = struct {
    relax: *const Relax,
    jump: usize = 0,
    block: usize = 0,

    pub fn at(cursor: *Cursor, offset: u32) u32 {
        const jumps = cursor.relax.jumps;
        const blocks = cursor.relax.blocks;
        while (cursor.jump < jumps.len and jumps[cursor.jump].offset < offset) cursor.jump += 1;
        while (cursor.block < blocks.len and blocks[cursor.block].start <= offset) cursor.block += 1;
        return offset - cursor.relax.saved[cursor.jump] + cursor.relax.added[cursor.block];
    }
};

/// Where a jump is now.
pub fn startOf(relax: *const Relax, index: usize) u32 {
    return relax.jumps[index].offset - relax.saved[index] + relax.added[relax.ends[index].blocks];
}

/// Where the target of a jump is now.
pub fn targetOf(relax: *const Relax, index: usize) u32 {
    const ends = relax.ends[index];
    return relax.jumps[index].target - relax.saved[ends.target_jumps] + relax.added[ends.target_blocks];
}

/// Writes the code to its new places. The offsets in the jumps stay undefined.
pub fn write(relax: *const Relax, old: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
    assert(old.len == relax.old_size);
    var from: u32 = 0;
    var block: usize = 0;
    for (relax.jumps, relax.is_long) |jump, long| {
        try relax.writeBlocks(old, &from, &block, jump.offset, w);
        if (long) continue;
        try w.writeAll(old[from..jump.offset]);
        const bytes = old[jump.offset..][0..jump.length];
        try w.writeAll(&.{ if (bytes[0] == 0xe9) 0xeb else bytes[1] - 0x10, 0 });
        from = jump.offset + jump.length;
    }
    try relax.writeBlocks(old, &from, &block, relax.old_size, w);
    try w.writeAll(old[from..]);
}

fn writeBlocks(relax: *const Relax, old: []const u8, from: *u32, block: *usize, until: u32, w: *std.Io.Writer) std.Io.Writer.Error!void {
    while (block.* < relax.blocks.len and relax.blocks[block.*].start <= until) : (block.* += 1) {
        const start = relax.blocks[block.*].start;
        try w.writeAll(old[from.*..start]);
        from.* = start;
        try writePadding(w, relax.added[block.* + 1] - relax.added[block.*]);
    }
}

pub fn writePadding(w: *std.Io.Writer, len: usize) std.Io.Writer.Error!void {
    var padding = len;
    while (padding > 0) {
        const nop = nops[@min(padding, nops.len) - 1];
        try w.writeAll(nop);
        padding -= nop.len;
    }
}

/// One long instruction takes less time than many short ones.
pub const nops: [9][]const u8 = .{
    "\x90",
    "\x66\x90",
    "\x0f\x1f\x00",
    "\x0f\x1f\x40\x00",
    "\x0f\x1f\x44\x00\x00",
    "\x66\x0f\x1f\x44\x00\x00",
    "\x0f\x1f\x80\x00\x00\x00\x00",
    "\x0f\x1f\x84\x00\x00\x00\x00\x00",
    "\x66\x0f\x1f\x84\x00\x00\x00\x00\x00",
};

/// Finds the places of all code for the current lengths of the jumps.
fn place(relax: *Relax) void {
    var saved: u32 = 0;
    var added: u32 = 0;
    var next: usize = 0;
    for (relax.blocks, 0..) |block, index| {
        while (next < relax.jumps.len and relax.jumps[next].offset < block.start) : (next += 1) relax.save(next, &saved);
        relax.added[index] = added;
        const start = block.start - saved + added;
        const saved_before = saved;
        while (next < relax.jumps.len and relax.jumps[next].offset < block.end) : (next += 1) relax.save(next, &saved);
        added += paddingFor(start, block.end - block.start - (saved - saved_before), block.always);
    }
    while (next < relax.jumps.len) : (next += 1) relax.save(next, &saved);
    relax.saved[relax.jumps.len] = saved;
    relax.added[relax.blocks.len] = added;
}

fn save(relax: *Relax, index: usize, saved: *u32) void {
    relax.saved[index] = saved.*;
    saved.* += relax.jumps[index].length - relax.lengthOf(index);
}

/// What a block at `start` needs in front to be on as few lines as possible.
fn paddingFor(start: u32, size: u32, always: bool) u32 {
    if (size == 0) return 0;
    const in_line = start % line;
    const last = (size - 1) % line;
    return if (in_line > 0 and (always or in_line + last >= line)) line - in_line else 0;
}

/// Gives the jumps that do not reach their targets the long form. Returns whether there are any.
fn lengthen(relax: *Relax) bool {
    var changed = false;
    for (relax.jumps, relax.is_long, 0..) |jump, *long, index| {
        if (long.* or reaches(@as(i64, relax.targetOf(index)) - relax.startOf(index) - jump.shortLength())) continue;
        long.* = true;
        changed = true;
    }
    return changed;
}

/// Keeps only those jumps short that reach whatever happens to the others.
fn settle(relax: *Relax) void {
    for (relax.jumps, relax.is_long) |jump, *long| {
        const first, const last = .{ @min(jump.offset, jump.target), @max(jump.offset, jump.target) };
        const blocks: i64 = @intCast(blocksUpTo(relax.blocks, last) - blocksUpTo(relax.blocks, first));
        const most = @as(i64, last - first) + blocks * (line - 1);
        if (!reaches(if (jump.target > jump.offset) most - jump.length else -most - jump.shortLength())) long.* = true;
    }
}

fn reaches(distance: i64) bool {
    return std.math.cast(i8, distance) != null;
}

fn jumpsBefore(jumps: []const Jump, offset: u32) usize {
    return std.sort.partitionPoint(Jump, jumps, offset, struct {
        fn isBefore(o: u32, jump: Jump) bool {
            return jump.offset < o;
        }
    }.isBefore);
}

fn blocksUpTo(blocks: []const Block, offset: u32) usize {
    return std.sort.partitionPoint(Block, blocks, offset, struct {
        fn isUpTo(o: u32, block: Block) bool {
            return block.start <= o;
        }
    }.isUpTo);
}

/// A piece of code for the tests.
const Item = union(enum) {
    /// So many instructions of one byte.
    code: u32,
    jmp: u8,
    je: u8,
    label: u8,
    /// The next block starts or ends.
    start,
    start_always,
    end,
};

const Test = struct {
    gpa: Allocator,
    code: std.ArrayList(u8) = .empty,
    starts: std.ArrayList(u32) = .empty,
    jumps: std.ArrayList(Jump) = .empty,
    blocks: std.ArrayList(Block) = .empty,

    fn init(gpa: Allocator, items: []const Item) !Test {
        var t: Test = .{ .gpa = gpa };
        errdefer t.deinit();
        var labels: [256]u32 = undefined;
        for (items) |item| {
            const offset: u32 = @intCast(t.code.items.len);
            switch (item) {
                .code => |len| for (0..len) |index| {
                    try t.starts.append(gpa, offset + @as(u32, @intCast(index)));
                    // `push` of different registers, so that no other instruction looks the same.
                    try t.code.append(gpa, 0x50 + @as(u8, @intCast((offset + index) % 8)));
                },
                .jmp, .je => |label| {
                    const bytes: []const u8 = if (item == .jmp) "\xe9\x00\x00\x00\x00" else "\x0f\x84\x00\x00\x00\x00";
                    try t.starts.append(gpa, offset);
                    try t.code.appendSlice(gpa, bytes);
                    try t.jumps.append(gpa, .{ .offset = offset, .length = @intCast(bytes.len), .target = label });
                },
                .label => |label| labels[label] = offset,
                .start, .start_always => try t.blocks.append(gpa, .{ .start = offset, .end = undefined, .always = item == .start_always }),
                .end => t.blocks.items[t.blocks.items.len - 1].end = offset,
            }
        }
        for (t.jumps.items) |*jump| jump.target = labels[jump.target];
        return t;
    }

    fn deinit(t: *Test) void {
        t.code.deinit(t.gpa);
        t.starts.deinit(t.gpa);
        t.jumps.deinit(t.gpa);
        t.blocks.deinit(t.gpa);
    }

    /// Does what `Emit` does.
    fn finish(t: *const Test, relax: *const Relax) ![]u8 {
        var w: std.Io.Writer.Allocating = .init(t.gpa);
        errdefer w.deinit();
        try relax.write(t.code.items, &w.writer);
        for (t.jumps.items, 0..) |jump, index| {
            const len = relax.lengthOf(index);
            const end = relax.startOf(index) + len;
            try std.testing.expectEqual(relax.at(jump.offset), relax.startOf(index));
            try std.testing.expectEqual(relax.at(jump.target), relax.targetOf(index));
            const distance = @as(i64, relax.targetOf(index)) - end;
            if (relax.is_long[index])
                std.mem.writeInt(i32, w.written()[end - 4 ..][0..4], @intCast(distance), .little)
            else
                w.written()[end - 1] = @bitCast(@as(i8, @intCast(distance)));
        }
        return w.toOwnedSlice();
    }

    fn check(t: *const Test, relax: *const Relax, new: []const u8) !void {
        const fields = try t.gpa.alloc(RelaxCheck.Field, t.jumps.items.len);
        defer t.gpa.free(fields);
        for (fields, t.jumps.items) |*field, jump| field.* = .{ .offset = jump.offset, .before = jump.length - 4, .target = jump.target };
        const places = try t.gpa.alloc(RelaxCheck.Place, t.starts.items.len);
        defer t.gpa.free(places);
        var cursor: Cursor = .{ .relax = relax };
        for (places, t.starts.items, 0..) |*ref, start, index| ref.* = .{
            .kind = if (index % 2 == 0) .debug_info else .relocation,
            .old = start,
            .new = cursor.at(start),
        };
        for (places) |ref| try std.testing.expectEqual(ref.new, relax.at(ref.old));
        try (RelaxCheck{ .old = t.code.items, .starts = t.starts.items, .new = new, .fields = fields, .places = places }).run(t.gpa);
        for (t.blocks.items) |block| {
            const start = relax.at(block.start);
            // The padding of a block that comes right behind is not a part of this one.
            if (block.start == block.end) continue;
            const size = block.end - block.start - (relax.saved[jumpsBefore(relax.jumps, block.end)] - relax.saved[jumpsBefore(relax.jumps, block.start)]);
            const lines = (start + size - 1) / line - start / line;
            if (block.always) try expect(start % line == 0) else try expect(lines == (size - 1) / line);
        }
    }
};

/// `lengths` are those of the jumps, `paddings` those of the blocks.
fn expectRelax(items: []const Item, lengths: []const u8, paddings: []const u32) !void {
    const gpa = std.testing.allocator;
    var t: Test = try .init(gpa, items);
    defer t.deinit();
    var relax: Relax = try .init(gpa, @intCast(t.code.items.len), t.jumps.items, t.blocks.items);
    defer relax.deinit(gpa);
    for (lengths, 0..) |length, index| try std.testing.expectEqual(length, relax.lengthOf(index));
    for (paddings, 0..) |len, index| try std.testing.expectEqual(len, relax.added[index + 1] - relax.added[index]);
    const new = try t.finish(&relax);
    defer gpa.free(new);
    try t.check(&relax, new);
}

test "how far a short jump reaches" {
    try expectRelax(&.{ .{ .jmp = 0 }, .{ .code = 127 }, .{ .label = 0 }, .{ .code = 1 } }, &.{2}, &.{});
    try expectRelax(&.{ .{ .jmp = 0 }, .{ .code = 128 }, .{ .label = 0 }, .{ .code = 1 } }, &.{5}, &.{});
    try expectRelax(&.{ .{ .label = 0 }, .{ .code = 126 }, .{ .je = 0 } }, &.{2}, &.{});
    try expectRelax(&.{ .{ .label = 0 }, .{ .code = 127 }, .{ .je = 0 } }, &.{6}, &.{});
    // To the end of the function, and to itself.
    try expectRelax(&.{ .{ .je = 0 }, .{ .code = 127 }, .{ .label = 0 } }, &.{2}, &.{});
    try expectRelax(&.{ .{ .label = 0 }, .{ .jmp = 0 } }, &.{2}, &.{});
}

test "a jump that gets longer makes others longer" {
    // The last one does not reach its target, which pushes the target of the second one away, and so on.
    try expectRelax(&.{
        .{ .je = 0 },   .{ .code = 123 }, .{ .je = 1 },     .{ .code = 2 },  .{ .label = 0 }, .{ .code = 119 }, .{ .je = 2 },
        .{ .code = 4 }, .{ .label = 1 },  .{ .code = 124 }, .{ .label = 2 }, .{ .code = 1 },
    }, &.{ 6, 6, 6 }, &.{});
    try expectRelax(&.{
        .{ .je = 0 },   .{ .code = 123 }, .{ .je = 1 },     .{ .code = 2 },  .{ .label = 0 }, .{ .code = 119 }, .{ .je = 2 },
        .{ .code = 4 }, .{ .label = 1 },  .{ .code = 123 }, .{ .label = 2 }, .{ .code = 1 },
    }, &.{ 2, 2, 2 }, &.{});
}

test "padding only where it saves a line" {
    // Fits as it is.
    try expectRelax(&.{ .{ .code = 40 }, .start, .{ .label = 0 }, .{ .code = 22 }, .{ .je = 0 }, .end }, &.{2}, &.{0});
    try expectRelax(&.{ .{ .code = 41 }, .start, .{ .label = 0 }, .{ .code = 22 }, .{ .je = 0 }, .end }, &.{2}, &.{23});
    try expectRelax(&.{ .{ .code = 40 }, .start_always, .{ .label = 0 }, .{ .code = 22 }, .{ .je = 0 }, .end }, &.{2}, &.{24});
    // Two lines at least, for which 65 bytes only have one good place and 100 have many.
    try expectRelax(&.{ .{ .code = 63 }, .start, .{ .label = 0 }, .{ .code = 63 }, .{ .je = 0 }, .end }, &.{2}, &.{0});
    try expectRelax(&.{ .{ .code = 1 }, .start, .{ .label = 0 }, .{ .code = 62 }, .{ .je = 0 }, .end }, &.{2}, &.{63});
    try expectRelax(&.{ .{ .code = 28 }, .start, .{ .label = 0 }, .{ .code = 98 }, .{ .je = 0 }, .end }, &.{2}, &.{0});
}

test "padding pushes a jump out of reach" {
    try expectRelax(&.{
        .{ .code = 39 }, .{ .je = 1 }, .start, .{ .label = 0 }, .{ .code = 22 }, .{ .je = 0 }, .end, .{ .code = 80 }, .{ .label = 1 }, .{ .code = 1 },
    }, &.{ 2, 2 }, &.{23});
    // The longer jump also changes the padding.
    try expectRelax(&.{
        .{ .code = 39 }, .{ .je = 1 }, .start, .{ .label = 0 }, .{ .code = 22 }, .{ .je = 0 }, .end, .{ .code = 81 }, .{ .label = 1 }, .{ .code = 1 },
    }, &.{ 6, 2 }, &.{19});
}

test "a loop in a loop, with a block behind a jump" {
    try expectRelax(&.{
        .{ .label = 0 }, .{ .code = 50 }, .start,       .{ .label = 1 }, .{ .code = 10 }, .{ .je = 2 },    .{ .code = 5 },
        .{ .jmp = 3 },   .end,            .start,       .{ .label = 2 }, .{ .code = 50 }, .{ .label = 3 }, .{ .je = 1 },
        .end,            .{ .code = 30 }, .{ .je = 0 },
    }, &.{ 2, 2, 2, 6 }, &.{ 14, 45 });
}

test "random code" {
    const gpa = std.testing.allocator;
    for (0..3000) |seed| {
        errdefer std.debug.print("seed {}\n", .{seed});
        var prng: std.Random.DefaultPrng = .init(seed);
        const random = prng.random();
        var items: std.ArrayList(Item) = .empty;
        defer items.deinit(gpa);
        const labels = random.intRangeAtMost(u8, 1, 40);
        var in_block = false;
        for (0..labels) |label| {
            if (random.uintLessThan(u8, 4) == 0) {
                if (in_block) try items.append(gpa, .end);
                in_block = true;
                try items.append(gpa, if (random.uintLessThan(u8, 5) == 0) .start_always else .start);
            }
            try items.append(gpa, .{ .label = @intCast(label) });
            try items.append(gpa, .{ .code = random.uintAtMost(u32, if (random.boolean()) 5 else 70) });
            for (0..random.uintAtMost(u8, 3)) |_| {
                const near = @min(labels - 1, (label + random.uintAtMost(u8, 8)) -| 4);
                try items.append(gpa, if (random.boolean()) .{ .jmp = @intCast(near) } else .{ .je = @intCast(near) });
            }
            if (in_block and random.boolean()) {
                in_block = false;
                try items.append(gpa, .end);
            }
        }
        if (in_block) try items.append(gpa, .end);
        try expectRelax(items.items, &.{}, &.{});
    }
}

test "a chain of jumps that takes too many rounds" {
    const gpa = std.testing.allocator;
    const count = 30;
    var items: std.ArrayList(Item) = .empty;
    defer items.deinit(gpa);
    // Each jump just reaches its target as long as the next one is short, and the last one does not.
    for (0..count) |index| {
        try items.appendSlice(gpa, &.{ .{ .je = @intCast(index) }, .{ .code = 27 } });
        if (index > 0) try items.append(gpa, .{ .label = @intCast(index - 1) });
        try items.append(gpa, .{ .code = 71 });
    }
    try items.appendSlice(gpa, &.{ .{ .code = 30 }, .{ .label = count - 1 } });
    // The padding of the block gets four bytes less with each round, and in the end it is much more than at
    // first. Then the jump over it does not reach anymore. Another one always does.
    const size = count * 100 + 30;
    try items.appendSlice(gpa, &.{
        .{ .code = (line + 34 - size % line) % line }, .{ .je = 100 },    .start_always,  .{ .code = 99 },
        .end,                                          .{ .label = 100 }, .{ .je = 101 }, .{ .code = 100 },
        .{ .label = 101 },                             .{ .code = 1 },
    });
    try expectRelax(items.items, &(@as([count + 1]u8, @splat(6)) ++ .{2}), &.{32});
}

test "the check finds wrong code" {
    const gpa = std.testing.allocator;
    var t: Test = try .init(gpa, &.{
        .{ .je = 1 }, .{ .code = 40 }, .start, .{ .label = 0 }, .{ .code = 30 }, .{ .je = 0 }, .end, .{ .label = 1 }, .{ .code = 200 }, .{ .jmp = 1 }, .{ .code = 1 },
    });
    defer t.deinit();
    var relax: Relax = try .init(gpa, @intCast(t.code.items.len), t.jumps.items, t.blocks.items);
    defer relax.deinit(gpa);
    const new = try t.finish(&relax);
    defer gpa.free(new);
    try t.check(&relax, new);
    // Every bit of the code matters.
    for (0..new.len * 8) |bit| {
        new[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        defer new[bit / 8] ^= @as(u8, 1) << @intCast(bit % 8);
        try std.testing.expectError(error.RelaxCheckFailed, t.check(&relax, new));
    }
    // So does every place.
    for (relax.saved[1..]) |*saved| {
        saved.* += 1;
        defer saved.* -= 1;
        try std.testing.expectError(error.RelaxCheckFailed, t.check(&relax, new));
    }
}

const Relax = @This();

const Allocator = std.mem.Allocator;
const assert = std.debug.assert;
const expect = std.testing.expect;
const RelaxCheck = @import("RelaxCheck.zig");
const std = @import("std");
