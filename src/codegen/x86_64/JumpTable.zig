//! How a switch finds its case in a table. The tables of a function come after its code, see `Emit`.

/// What the entries of a table are.
pub const Entries = enum {
    /// `jmp [table + index * 8]`. The linker writes the addresses.
    addresses,
    /// `lea reg, [rip + table]`, `add reg, [reg + index * 8]`, `jmp reg`, with the distances of the targets from
    /// the table. Works wherever the function is, but takes a register.
    distances,
};

/// Returns `null` if there can be no tables.
pub fn of(comp: *const Compilation, pic: bool) ?Entries {
    const target = &comp.root_mod.resolved_target.result;
    switch (target.ofmt) {
        .elf => {
            if (!pic) return .addresses;
            if (target.ptrBitWidth() != 64) return null;
            return if (hasFixedAddresses(comp)) .addresses else .distances;
        },
        // The linkers do not know the relocations that addresses need.
        .macho, .coff => return if (target.ptrBitWidth() == 64) .distances else null,
        else => return null,
    }
}

/// Some targets always want position-independent code, also in a program that is not. An address there has to
/// fit in 32 bits, as it does without PIC.
fn hasFixedAddresses(comp: *const Compilation) bool {
    const config = &comp.config;
    if (config.output_mode != .Exe or config.pie) return false;
    // Functions move often, and the addresses can become large.
    if (config.incremental) return false;
    const image_base = if (comp.bin_file.?.cast(.elf)) |elf|
        elf.image_base
    else if (comp.bin_file.?.cast(.elf2)) |elf|
        elf.options.image_base orelse 0
    else
        return false;
    return image_base <= 1 << 30;
}

const Compilation = @import("../../Compilation.zig");
