//! Usage: check PROGRAM LIBRARY..
//!
//! Fails if the program does not need each of the libraries exactly once.

const std = @import("std");
const elf = std.elf;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const file = try std.Io.Dir.cwd().readFileAlloc(init.io, args[1], arena, .unlimited);

    const header = std.mem.bytesToValue(elf.Elf64_Ehdr, file[0..@sizeOf(elf.Elf64_Ehdr)]);
    const sections = try arena.alloc(elf.Elf64_Shdr, header.e_shnum);
    @memcpy(std.mem.sliceAsBytes(sections), file[header.e_shoff..][0 .. sections.len * @sizeOf(elf.Elf64_Shdr)]);
    const dynamic = for (sections) |section| {
        if (section.sh_type == elf.SHT_DYNAMIC) break section;
    } else return error.NoDynamicSection;
    const strings = file[sections[dynamic.sh_link].sh_offset..];

    for (args[2..]) |library| {
        var count: usize = 0;
        var offset: usize = dynamic.sh_offset;
        while (offset < dynamic.sh_offset + dynamic.sh_size) : (offset += @sizeOf(elf.Elf64_Dyn)) {
            const entry = std.mem.bytesToValue(elf.Elf64_Dyn, file[offset..][0..@sizeOf(elf.Elf64_Dyn)]);
            if (entry.d_tag != elf.DT_NEEDED) continue;
            if (std.mem.eql(u8, std.mem.sliceTo(strings[entry.d_val..], 0), library)) count += 1;
        }
        if (count != 1) std.debug.panic("{s} is there {d} times", .{ library, count });
    }
}
