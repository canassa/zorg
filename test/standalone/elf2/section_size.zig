const std = @import("std");
const elf = std.elf;

/// Reads the section headers of this program.
pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const file = try std.Io.Dir.openFileAbsolute(io, "/proc/self/exe", .{});
    defer file.close(io);

    var ehdr: elf.Elf64.Ehdr = undefined;
    try read(file, io, std.mem.asBytes(&ehdr), 0);
    var names: elf.Elf64.Shdr = undefined;
    try read(file, io, std.mem.asBytes(&names), ehdr.shoff + ehdr.shstrndx * @sizeOf(elf.Elf64.Shdr));

    for (0..ehdr.shnum) |i| {
        var shdr: elf.Elf64.Shdr = undefined;
        try read(file, io, std.mem.asBytes(&shdr), ehdr.shoff + i * @sizeOf(elf.Elf64.Shdr));
        var name: ["numbers".len + 1]u8 = undefined;
        read(file, io, &name, names.offset + shdr.name) catch continue;
        if (!std.mem.eql(u8, &name, "numbers\x00")) continue;
        if (shdr.size != 1000) std.debug.panic("wrong size {d}", .{shdr.size});
        return;
    }
    @panic("no section");
}

fn read(file: std.Io.File, io: std.Io, buffer: []u8, offset: u64) !void {
    if (try file.readPositionalAll(io, buffer, offset) != buffer.len) return error.EndOfStream;
}
