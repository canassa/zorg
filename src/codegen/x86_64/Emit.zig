//! This file contains the functionality for emitting x86_64 MIR as machine code

lower: Lower,
bin_file: *link.File,
pt: Zcu.PerThread,
pic: bool,
atom_id: link.File.AtomId,
debug_output: link.File.DebugInfoOutput,
w: *std.Io.Writer,

prev_di_loc: Loc,
/// Relative to the beginning of `code`.
prev_di_pc: usize,

code_offset_mapping: std.ArrayList(u32),
relocs: std.ArrayList(Reloc),
table_relocs: std.ArrayList(TableReloc),
/// The blocks of `Mir.loop_blocks` that are still to come.
loop_blocks: []const LoopHeads.Block,
/// Null if the lengths of jumps and the padding of loops are chosen while the code is emitted.
late: ?LateOffsets,
/// Where the code is that the current debug information is about.
debug_offset: usize = undefined,

pub const Error = Lower.Error || codegen.Error || std.Io.Writer.Error || error{
    EmitFail,
} || std.posix.MMapError || std.posix.MRemapError || link.File.UpdateDebugInfoError;

pub fn emitMir(emit: *Emit) Error!void {
    return if (emit.late == null) emit.emitMirInner(false) else emit.emitMirInner(true);
}

/// `is_late` is whether `late` is used, known at compile time to have no cost for each instruction.
fn emitMirInner(emit: *Emit, comptime is_late: bool) Error!void {
    const comp = emit.bin_file.comp;
    const gpa = comp.gpa;
    const inst_count = emit.lower.mir.instructions.len;
    try emit.code_offset_mapping.resize(gpa, inst_count + 1);
    emit.relocs.clearRetainingCapacity();
    emit.table_relocs.clearRetainingCapacity();
    var local_index: usize = 0;
    var next_index: Mir.Inst.Index = 0;
    while (try emit.nextInst(is_late, &next_index)) |mir_index| {
        const lowered = try emit.lower.lowerMir(mir_index);
        var lowered_relocs = lowered.relocs;
        lowered_inst: for (lowered.insts, 0..) |lowered_inst, lowered_index| {
            if (lowered_inst.prefix == .directive) {
                if (try emit.postpone(is_late, mir_index, .unwind)) continue;
                const start_offset: u32 = @intCast(emit.debug_offset);
                switch (emit.debug_output) {
                    inline .dwarf, .dwarf2, .eh_frame => |dwarf| switch (lowered_inst.encoding.mnemonic) {
                        .@".cfi_def_cfa" => try dwarf.genDebugFrame(start_offset, .{ .def_cfa = .{
                            .reg = lowered_inst.ops[0].reg.dwarfNum(),
                            .off = lowered_inst.ops[1].imm.signed,
                        } }),
                        .@".cfi_def_cfa_register" => try dwarf.genDebugFrame(start_offset, .{
                            .def_cfa_register = lowered_inst.ops[0].reg.dwarfNum(),
                        }),
                        .@".cfi_def_cfa_offset" => try dwarf.genDebugFrame(start_offset, .{
                            .def_cfa_offset = lowered_inst.ops[0].imm.signed,
                        }),
                        .@".cfi_adjust_cfa_offset" => try dwarf.genDebugFrame(start_offset, .{
                            .adjust_cfa_offset = lowered_inst.ops[0].imm.signed,
                        }),
                        .@".cfi_offset" => try dwarf.genDebugFrame(start_offset, .{ .offset = .{
                            .reg = lowered_inst.ops[0].reg.dwarfNum(),
                            .off = lowered_inst.ops[1].imm.signed,
                        } }),
                        .@".cfi_val_offset" => try dwarf.genDebugFrame(start_offset, .{ .val_offset = .{
                            .reg = lowered_inst.ops[0].reg.dwarfNum(),
                            .off = lowered_inst.ops[1].imm.signed,
                        } }),
                        .@".cfi_rel_offset" => try dwarf.genDebugFrame(start_offset, .{ .rel_offset = .{
                            .reg = lowered_inst.ops[0].reg.dwarfNum(),
                            .off = lowered_inst.ops[1].imm.signed,
                        } }),
                        .@".cfi_register" => try dwarf.genDebugFrame(start_offset, .{ .register = .{
                            lowered_inst.ops[0].reg.dwarfNum(),
                            lowered_inst.ops[1].reg.dwarfNum(),
                        } }),
                        .@".cfi_restore" => try dwarf.genDebugFrame(start_offset, .{
                            .restore = lowered_inst.ops[0].reg.dwarfNum(),
                        }),
                        .@".cfi_undefined" => try dwarf.genDebugFrame(start_offset, .{
                            .undefined = lowered_inst.ops[0].reg.dwarfNum(),
                        }),
                        .@".cfi_same_value" => try dwarf.genDebugFrame(start_offset, .{
                            .same_value = lowered_inst.ops[0].reg.dwarfNum(),
                        }),
                        .@".cfi_remember_state" => try dwarf.genDebugFrame(start_offset, .remember_state),
                        .@".cfi_restore_state" => try dwarf.genDebugFrame(start_offset, .restore_state),
                        .@".cfi_escape" => try dwarf.genDebugFrame(start_offset, .{
                            .escape = lowered_inst.ops[0].bytes,
                        }),
                        else => unreachable,
                    },
                    .none => {},
                }
                continue;
            }
            if (is_late and emit.late.?.is_final) continue;
            var reloc_info_buf: [2]RelocInfo = undefined;
            var reloc_info_index: usize = 0;
            const ip = &emit.pt.zcu.intern_pool;
            while (lowered_relocs.len > 0 and
                lowered_relocs[0].lowered_inst_index == lowered_index) : ({
                lowered_relocs = lowered_relocs[1..];
                reloc_info_index += 1;
            }) reloc_info_buf[reloc_info_index] = .{
                .op_index = lowered_relocs[0].op_index,
                .off = lowered_relocs[0].off,
                .target = target: switch (lowered_relocs[0].target) {
                    .inst => |inst| .{ .inst = inst },
                    .table => .table,
                    .nav => |nav| {
                        const symbol_id = try emit.bin_file.navSymbol(nav);
                        const target_symbol: RelocInfo.Target.Symbol = if (ip.getNav(nav).getExtern(ip)) |@"extern"| .{
                            .symbol = symbol_id,
                            .is_extern = switch (@"extern".visibility) {
                                .default => true,
                                .hidden, .protected => false,
                            },
                            .is_dll_import = @"extern".is_dll_import,
                            .force_pcrel_direct = switch (@"extern".relocation) {
                                .any => false,
                                .pcrel => true,
                            },
                        } else .{ .symbol = symbol_id, .is_extern = false };
                        if (ip.getNav(nav).resolved.?.@"threadlocal" and comp.config.any_non_single_threaded) {
                            break :target .{ .tlv = target_symbol };
                        } else {
                            break :target .{ .symbol = target_symbol };
                        }
                    },
                    .uav => |uav| .{ .symbol = .{
                        .symbol = try emit.bin_file.uavSymbol(
                            emit.pt,
                            uav.val,
                            Type.fromInterned(uav.orig_ty).ptrAlignment(emit.pt.zcu),
                        ),
                        .is_extern = false,
                    } },
                    .lazy_sym => |lazy_sym| .{ .symbol = .{
                        .symbol = if (emit.bin_file.cast(.elf)) |elf_file|
                            @fromBackingInt(@intCast(
                                elf_file.zigObjectPtr().?.getOrCreateMetadataForLazySymbol(elf_file, emit.pt, lazy_sym) catch |err|
                                    return emit.fail("{s} creating lazy symbol", .{@errorName(err)}),
                            ))
                        else if (emit.bin_file.cast(.elf2)) |elf|
                            try elf.lazySymbol(lazy_sym)
                        else if (emit.bin_file.cast(.macho)) |macho_file|
                            @fromBackingInt(@intCast(macho_file.getZigObject().?.getOrCreateMetadataForLazySymbol(macho_file, emit.pt, lazy_sym) catch |err|
                                return emit.fail("{s} creating lazy symbol", .{@errorName(err)})))
                        else if (emit.bin_file.cast(.coff)) |coff|
                            @fromBackingInt(@intCast(@backingInt(try coff.lazySymbol(lazy_sym))))
                        else
                            return emit.fail("lazy symbols unimplemented for {s}", .{@tagName(emit.bin_file.tag)}),
                        .is_extern = false,
                    } },
                    .extern_func => |extern_func| .{ .symbol = .{
                        .symbol = if (emit.bin_file.cast(.elf)) |elf_file|
                            @fromBackingInt(@intCast(try elf_file.getGlobalSymbol(extern_func.toSlice(&emit.lower.mir).?, null)))
                        else if (emit.bin_file.cast(.elf2)) |elf| try elf.externSymbol(.{
                            .name = extern_func.toSlice(&emit.lower.mir).?,
                            .lib_name = null,
                            .type = .FUNC,
                        }) else if (emit.bin_file.cast(.macho)) |macho_file|
                            @fromBackingInt(@intCast(try macho_file.getGlobalSymbol(extern_func.toSlice(&emit.lower.mir).?, null)))
                        else if (emit.bin_file.cast(.coff)) |coff| @fromBackingInt(@intCast(@backingInt(try coff.globalSymbol(.{
                            .name = extern_func.toSlice(&emit.lower.mir).?,
                        })))) else return emit.fail("external symbol unimplemented for {s}", .{@tagName(emit.bin_file.tag)}),
                        .is_extern = true,
                    } },
                },
            };
            const reloc_info = reloc_info_buf[0..reloc_info_index];
            for (reloc_info) |*reloc| switch (reloc.target) {
                .inst, .table => {},
                .symbol => |target| {
                    switch (lowered_inst.encoding.mnemonic) {
                        .call => {
                            reloc.target = .{ .branch = target };
                            if (target.is_dll_import and emit.bin_file.cast(.coff) != null) {
                                try emit.encodeInst(try .new(.none, .call, &.{
                                    .{ .mem = .initRip(.ptr, 0) },
                                }, emit.lower.target), reloc_info);
                            } else {
                                try emit.encodeInst(lowered_inst, reloc_info);
                            }
                            continue :lowered_inst;
                        },
                        else => {},
                    }
                    if (emit.bin_file.cast(.elf) != null or emit.bin_file.cast(.elf2) != null) {
                        const is_loaded = emit.pic and target.is_extern;
                        if (!is_loaded and lowered_inst.encoding.mnemonic != .lea) {
                            const inst = lowered_inst.withSymbol(reloc.op_index, emit.pic) catch |err|
                                return emit.failSymbol(lowered_inst, @errorName(err));
                            try emit.encodeInst(inst, reloc_info);
                            continue :lowered_inst;
                        }
                        try emit.verifySymbolLoad(lowered_inst, reloc.op_index);
                        if (!emit.pic) switch (lowered_inst.encoding.mnemonic) {
                            .lea => try emit.encodeInst(try .new(.none, .mov, &.{
                                lowered_inst.ops[0],
                                .{ .imm = .s(0) },
                            }, emit.lower.target), reloc_info),
                            else => unreachable,
                        } else if (target.is_extern) switch (lowered_inst.encoding.mnemonic) {
                            .lea => try emit.encodeInst(try .new(.none, .mov, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initRip(.ptr, 0) },
                            }, emit.lower.target), reloc_info),
                            .mov => {
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    lowered_inst.ops[0],
                                    .{ .mem = .initRip(.ptr, 0) },
                                }, emit.lower.target), reloc_info);
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    lowered_inst.ops[0],
                                    .{ .mem = .initSib(lowered_inst.ops[reloc.op_index].mem.sib.ptr_size, .{ .base = .{
                                        .reg = lowered_inst.ops[0].reg.to64(),
                                    } }) },
                                }, emit.lower.target), &.{});
                            },
                            else => unreachable,
                        } else switch (lowered_inst.encoding.mnemonic) {
                            .lea => try emit.encodeInst(try .new(.none, .lea, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initRip(.none, 0) },
                            }, emit.lower.target), reloc_info),
                            else => unreachable,
                        }
                    } else if (emit.bin_file.cast(.macho)) |_| {
                        try emit.verifySymbolLoad(lowered_inst, reloc.op_index);
                        if (target.is_extern) switch (lowered_inst.encoding.mnemonic) {
                            .lea => try emit.encodeInst(try .new(.none, .mov, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initRip(.ptr, 0) },
                            }, emit.lower.target), reloc_info),
                            .mov => {
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    lowered_inst.ops[0],
                                    .{ .mem = .initRip(.ptr, 0) },
                                }, emit.lower.target), reloc_info);
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    lowered_inst.ops[0],
                                    .{ .mem = .initSib(lowered_inst.ops[reloc.op_index].mem.sib.ptr_size, .{ .base = .{
                                        .reg = lowered_inst.ops[0].reg.to64(),
                                    } }) },
                                }, emit.lower.target), &.{});
                            },
                            else => unreachable,
                        } else switch (lowered_inst.encoding.mnemonic) {
                            .lea => try emit.encodeInst(try .new(.none, .lea, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initRip(.none, 0) },
                            }, emit.lower.target), reloc_info),
                            .mov => try emit.encodeInst(try .new(.none, .mov, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initRip(lowered_inst.ops[reloc.op_index].mem.sib.ptr_size, 0) },
                            }, emit.lower.target), reloc_info),
                            else => unreachable,
                        }
                    } else if (emit.bin_file.cast(.coff)) |_| {
                        try emit.verifySymbolLoad(lowered_inst, reloc.op_index);
                        if (target.is_dll_import) switch (lowered_inst.encoding.mnemonic) {
                            .lea => try emit.encodeInst(try .new(.none, .mov, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initRip(.ptr, 0) },
                            }, emit.lower.target), reloc_info),
                            .mov => {
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    lowered_inst.ops[0],
                                    .{ .mem = .initRip(.ptr, 0) },
                                }, emit.lower.target), reloc_info);
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    lowered_inst.ops[0],
                                    .{ .mem = .initSib(lowered_inst.ops[reloc.op_index].mem.sib.ptr_size, .{ .base = .{
                                        .reg = lowered_inst.ops[0].reg.to64(),
                                    } }) },
                                }, emit.lower.target), &.{});
                            },
                            else => unreachable,
                        } else switch (lowered_inst.encoding.mnemonic) {
                            .lea => try emit.encodeInst(try .new(.none, .lea, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initRip(.none, 0) },
                            }, emit.lower.target), reloc_info),
                            .mov => try emit.encodeInst(try .new(.none, .mov, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initRip(lowered_inst.ops[reloc.op_index].mem.sib.ptr_size, 0) },
                            }, emit.lower.target), reloc_info),
                            else => unreachable,
                        }
                    } else return emit.fail("TODO implement relocs for {s}", .{
                        @tagName(emit.bin_file.tag),
                    });
                    continue :lowered_inst;
                },
                .branch, .tls => unreachable,
                .tlv => |target| {
                    // These are the only instructions which write registers that MIR does not name.
                    // `Slots.usesThreadLocal` and `SlotCheck.isThreadLocal` know about them, and
                    // `CodeGen.callsForAddress` knows which of them are calls.
                    try emit.verifySymbolLoad(lowered_inst, reloc.op_index);
                    if (emit.bin_file.cast(.elf) != null or emit.bin_file.cast(.elf2) != null) {
                        if (target.is_extern) {
                            try emit.encodeExternTls(lowered_inst, reloc.off, target.symbol);
                        } else if (emit.pic) switch (lowered_inst.encoding.mnemonic) {
                            .lea, .mov => {
                                // Here, we currently assume local dynamic TLS vars, and so
                                // we emit LD model.
                                try emit.encodeInst(try .new(.none, .lea, &.{
                                    .{ .reg = .rdi },
                                    .{ .mem = .initRip(.none, 0) },
                                }, emit.lower.target), &.{.{
                                    .op_index = 1,
                                    .target = .{ .tls = .{ .symbol = target.symbol, .model = .TLSLD } },
                                }});
                                try emit.encodeInst(try .new(.none, .call, &.{
                                    .{ .imm = .s(0) },
                                }, emit.lower.target), &.{.{
                                    .op_index = 0,
                                    .target = .{ .branch = .{
                                        .symbol = if (emit.bin_file.cast(.elf)) |elf_file| @fromBackingInt(@intCast(try elf_file.getGlobalSymbol(
                                            "__tls_get_addr",
                                            if (comp.config.link_libc) "c" else null,
                                        ))) else if (emit.bin_file.cast(.elf2)) |elf| try elf.externSymbol(.{
                                            .name = "__tls_get_addr",
                                            .lib_name = if (comp.config.link_libc) "c" else null,
                                            .type = .FUNC,
                                        }) else unreachable,
                                        .is_extern = true,
                                    } },
                                }});
                                try emit.encodeInst(try .new(.none, lowered_inst.encoding.mnemonic, &.{
                                    lowered_inst.ops[0],
                                    .{ .mem = .initSib(.none, .{
                                        .base = .{ .reg = .rax },
                                        .disp = std.math.minInt(i32),
                                    }) },
                                }, emit.lower.target), reloc_info);
                            },
                            else => unreachable,
                        } else switch (lowered_inst.encoding.mnemonic) {
                            .lea, .mov => {
                                // Since we are linking statically, we emit LE model directly.
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    .{ .reg = .rax },
                                    .{ .mem = .initSib(.qword, .{ .base = .{ .reg = .fs } }) },
                                }, emit.lower.target), &.{});
                                try emit.encodeInst(try .new(.none, lowered_inst.encoding.mnemonic, &.{
                                    lowered_inst.ops[0],
                                    .{ .mem = .initSib(.none, .{
                                        .base = .{ .reg = .rax },
                                        .disp = std.math.minInt(i32),
                                    }) },
                                }, emit.lower.target), reloc_info);
                            },
                            else => unreachable,
                        }
                    } else if (emit.bin_file.cast(.macho)) |_| switch (lowered_inst.encoding.mnemonic) {
                        .lea => {
                            try emit.encodeInst(try .new(.none, .mov, &.{
                                .{ .reg = .rdi },
                                .{ .mem = .initRip(.ptr, 0) },
                            }, emit.lower.target), reloc_info);
                            try emit.encodeInst(try .new(.none, .call, &.{
                                .{ .mem = .initSib(.qword, .{ .base = .{ .reg = .rdi } }) },
                            }, emit.lower.target), &.{});
                            try emit.encodeInst(try .new(.none, .mov, &.{
                                lowered_inst.ops[0],
                                .{ .reg = .rax },
                            }, emit.lower.target), &.{});
                        },
                        .mov => {
                            try emit.encodeInst(try .new(.none, .mov, &.{
                                .{ .reg = .rdi },
                                .{ .mem = .initRip(.ptr, 0) },
                            }, emit.lower.target), reloc_info);
                            try emit.encodeInst(try .new(.none, .call, &.{
                                .{ .mem = .initSib(.qword, .{ .base = .{ .reg = .rdi } }) },
                            }, emit.lower.target), &.{});
                            try emit.encodeInst(try .new(.none, .mov, &.{
                                lowered_inst.ops[0],
                                .{ .mem = .initSib(.qword, .{ .base = .{ .reg = .rax } }) },
                            }, emit.lower.target), &.{});
                        },
                        else => unreachable,
                    } else if (emit.bin_file.cast(.coff)) |coff| {
                        switch (emit.lower.target.cpu.arch) {
                            else => unreachable,
                            .x86 => {
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    .{ .reg = .eax },
                                    .{ .mem = .initSib(.qword, .{
                                        .base = .{ .reg = .fs },
                                        .disp = 4 * 11,
                                    }) },
                                }, emit.lower.target), &.{});
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    .{ .reg = .edi },
                                    .{ .mem = .initSib(.dword, .{}) },
                                }, emit.lower.target), &.{.{
                                    .op_index = 1,
                                    .target = .{ .symbol = .{
                                        .symbol = @fromBackingInt(@intCast(@backingInt(
                                            try coff.globalSymbol(.{ .name = "__tls_index" }),
                                        ))),
                                        .is_extern = false,
                                    } },
                                }});
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    .{ .reg = .eax },
                                    .{ .mem = .initSib(.dword, .{
                                        .base = .{ .reg = .eax },
                                        .scale_index = .{ .index = .edi, .scale = 4 },
                                    }) },
                                }, emit.lower.target), &.{});
                                try emit.encodeInst(try .new(.none, lowered_inst.encoding.mnemonic, &.{
                                    lowered_inst.ops[0],
                                    .{ .mem = .initSib(lowered_inst.ops[1].mem.sib.ptr_size, .{
                                        .base = .{ .reg = .eax },
                                        .disp = std.math.minInt(i32),
                                    }) },
                                }, emit.lower.target), reloc_info);
                            },
                            .x86_64 => {
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    .{ .reg = .rax },
                                    .{ .mem = .initSib(.qword, .{
                                        .base = .{ .reg = .gs },
                                        .disp = 8 * 11,
                                    }) },
                                }, emit.lower.target), &.{});
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    .{ .reg = .edi },
                                    .{ .mem = .initRip(.dword, 0) },
                                }, emit.lower.target), &.{.{
                                    .op_index = 1,
                                    .target = .{ .symbol = .{
                                        .symbol = @fromBackingInt(@intCast(@backingInt(
                                            try coff.globalSymbol(.{ .name = "_tls_index" }),
                                        ))),
                                        .is_extern = false,
                                    } },
                                }});
                                try emit.encodeInst(try .new(.none, .mov, &.{
                                    .{ .reg = .rax },
                                    .{ .mem = .initSib(.qword, .{
                                        .base = .{ .reg = .rax },
                                        .scale_index = .{ .index = .rdi, .scale = 8 },
                                    }) },
                                }, emit.lower.target), &.{});
                                try emit.encodeInst(try .new(.none, lowered_inst.encoding.mnemonic, &.{
                                    lowered_inst.ops[0],
                                    .{ .mem = .initSib(lowered_inst.ops[1].mem.sib.ptr_size, .{
                                        .base = .{ .reg = .rax },
                                        .disp = std.math.minInt(i32),
                                    }) },
                                }, emit.lower.target), reloc_info);
                            },
                        }
                    } else return emit.fail("TODO implement relocs for {s}", .{
                        @tagName(emit.bin_file.tag),
                    });
                    continue :lowered_inst;
                },
            };
            const relocs_len = emit.relocs.items.len;
            try emit.encodeInst(lowered_inst, reloc_info);
            if (emit.relocs.items.len > relocs_len) emit.shortenJump(is_late, mir_index);
        }
        assert(lowered_relocs.len == 0);

        if (lowered.insts.len == 0) {
            const mir_inst = emit.lower.mir.instructions.get(mir_index);
            assert(mir_inst.tag == .pseudo);
            switch (mir_inst.ops) {
                // `Lower` makes no instruction of a list without registers.
                .pseudo_push_reg_list, .pseudo_pop_reg_list => continue,
                else => {},
            }
            if (try emit.postpone(is_late, mir_index, .debug_info)) continue;
            if (is_late and try emit.late.?.handleMoved(emit, mir_inst)) continue;
            switch (mir_inst.ops) {
                else => unreachable,
                .pseudo_dbg_prologue_end_none => switch (emit.debug_output) {
                    inline .dwarf, .dwarf2 => |dwarf| {
                        try dwarf.setPrologueEnd();
                        log.debug("mirDbgPrologueEnd (line={d}, col={d})", .{
                            emit.prev_di_loc.line, emit.prev_di_loc.column,
                        });
                    },
                    .eh_frame, .none => {},
                },
                .pseudo_dbg_line_stmt_line_column => try emit.dbgAdvanceLineAndPc(.{
                    .line = mir_inst.data.line_column.line,
                    .column = mir_inst.data.line_column.column,
                    .is_stmt = true,
                }),
                .pseudo_dbg_line_line_column => try emit.dbgAdvanceLineAndPc(.{
                    .line = mir_inst.data.line_column.line,
                    .column = mir_inst.data.line_column.column,
                    .is_stmt = false,
                }),
                .pseudo_dbg_epilogue_begin_line_column => {
                    switch (emit.debug_output) {
                        inline .dwarf, .dwarf2 => |dwarf| {
                            try dwarf.setEpilogueBegin();
                            log.debug("mirDbgEpilogueBegin (line={d}, col={d})", .{
                                emit.prev_di_loc.line, emit.prev_di_loc.column,
                            });
                        },
                        .eh_frame, .none => {},
                    }
                    try emit.dbgAdvanceLineAndPc(.{
                        .line = mir_inst.data.line_column.line,
                        .column = mir_inst.data.line_column.column,
                    });
                },
                .pseudo_dbg_enter_block_none => switch (emit.debug_output) {
                    inline .dwarf, .dwarf2 => |dwarf| {
                        log.debug("mirDbgEnterBlock (line={d}, col={d})", .{
                            emit.prev_di_loc.line, emit.prev_di_loc.column,
                        });
                        try dwarf.enterBlock(emit.debug_offset);
                    },
                    .eh_frame, .none => {},
                },
                .pseudo_dbg_leave_block_none => switch (emit.debug_output) {
                    inline .dwarf, .dwarf2 => |dwarf| {
                        log.debug("mirDbgLeaveBlock (line={d}, col={d})", .{
                            emit.prev_di_loc.line, emit.prev_di_loc.column,
                        });
                        try dwarf.leaveBlock(emit.debug_offset);
                    },
                    .eh_frame, .none => {},
                },
                .pseudo_dbg_enter_inline_func => switch (emit.debug_output) {
                    inline .dwarf, .dwarf2 => |dwarf| {
                        log.debug("mirDbgEnterInline (line={d}, col={d})", .{
                            emit.prev_di_loc.line, emit.prev_di_loc.column,
                        });
                        try dwarf.enterInlineFunc(mir_inst.data.ip_index, emit.debug_offset, emit.prev_di_loc.line, emit.prev_di_loc.column);
                    },
                    .eh_frame, .none => {},
                },
                .pseudo_dbg_leave_inline_func => switch (emit.debug_output) {
                    inline .dwarf, .dwarf2 => |dwarf| {
                        log.debug("mirDbgLeaveInline (line={d}, col={d})", .{
                            emit.prev_di_loc.line, emit.prev_di_loc.column,
                        });
                        try dwarf.leaveInlineFunc(mir_inst.data.ip_index, emit.debug_offset);
                    },
                    .eh_frame, .none => {},
                },
                .pseudo_dbg_end_none => try emit.dbgAdvanceLineAndPc(.{
                    .line = emit.prev_di_loc.line,
                    .column = emit.prev_di_loc.column,
                    .end = true,
                }),
                .pseudo_dbg_arg_i_s,
                .pseudo_dbg_arg_i_u,
                .pseudo_dbg_arg_i_64,
                .pseudo_dbg_arg_ro,
                .pseudo_dbg_arg_fa,
                .pseudo_dbg_arg_pfa,
                .pseudo_dbg_arg_m,
                .pseudo_dbg_arg_none,
                .pseudo_dbg_var_i_s,
                .pseudo_dbg_var_i_u,
                .pseudo_dbg_var_i_64,
                .pseudo_dbg_var_ro,
                .pseudo_dbg_var_fa,
                .pseudo_dbg_var_pfa,
                .pseudo_dbg_var_m,
                .pseudo_dbg_var_none,
                => switch (emit.debug_output) {
                    inline .dwarf, .dwarf2 => |dwarf, tag| {
                        const DwarfLoc, const addr_loc = switch (tag) {
                            .dwarf => .{ link.File.Dwarf.Loc, "addr_reloc" },
                            .dwarf2 => .{ link.File.Dwarf2.Loc, "addrx_sym" },
                            .eh_frame, .none => comptime unreachable,
                        };
                        var loc_buf: [3]DwarfLoc = undefined;
                        const loc: DwarfLoc = loc: switch (mir_inst.ops) {
                            else => unreachable,
                            .pseudo_dbg_arg_none, .pseudo_dbg_var_none => .empty,
                            .pseudo_dbg_arg_i_s,
                            .pseudo_dbg_arg_i_u,
                            .pseudo_dbg_var_i_s,
                            .pseudo_dbg_var_i_u,
                            => .{ .stack_value = stack_value: {
                                loc_buf[0] = switch (emit.lower.imm(mir_inst.ops, mir_inst.data.i.i)) {
                                    .signed => |s| .{ .consts = s },
                                    .unsigned => |u| .{ .constu = u },
                                };
                                break :stack_value &loc_buf[0];
                            } },
                            .pseudo_dbg_arg_i_64, .pseudo_dbg_var_i_64 => .{ .stack_value = stack_value: {
                                loc_buf[0] = .{ .constu = mir_inst.data.i64 };
                                break :stack_value &loc_buf[0];
                            } },
                            // The variable is the register itself.
                            .pseudo_dbg_arg_ro, .pseudo_dbg_var_ro => {
                                assert(mir_inst.data.ro.off == 0);
                                break :loc .{ .reg = mir_inst.data.ro.reg.dwarfNum() };
                            },
                            .pseudo_dbg_arg_fa, .pseudo_dbg_var_fa => {
                                const reg_off = emit.lower.mir.resolveFrameAddr(mir_inst.data.fa);
                                break :loc .{ .plus = .{
                                    reg: {
                                        loc_buf[0] = .{ .breg = reg_off.reg.dwarfNum() };
                                        break :reg &loc_buf[0];
                                    },
                                    off: {
                                        loc_buf[1] = .{ .consts = reg_off.off };
                                        break :off &loc_buf[1];
                                    },
                                } };
                            },
                            .pseudo_dbg_arg_pfa, .pseudo_dbg_var_pfa => {
                                const reg_off = emit.lower.mir.resolveFrameAddr(mir_inst.data.fa);
                                loc_buf[0] = .{ .breg = reg_off.reg.dwarfNum() };
                                loc_buf[1] = .{ .consts = reg_off.off };
                                loc_buf[2] = .{ .plus = .{ &loc_buf[0], &loc_buf[1] } };
                                break :loc .{ .deref = &loc_buf[2] };
                            },
                            .pseudo_dbg_arg_m, .pseudo_dbg_var_m => {
                                const mem = emit.lower.mir.resolveMemoryExtra(mir_inst.data.x.payload).decode();
                                break :loc .{ .plus = .{
                                    base: {
                                        loc_buf[0] = switch (mem.base()) {
                                            .none => .{ .constu = 0 },
                                            .reg => |reg| .{ .breg = reg.dwarfNum() },
                                            .frame, .table, .rip_inst => unreachable,
                                            .nav => |nav| @unionInit(
                                                DwarfLoc,
                                                addr_loc,
                                                try emit.bin_file.navSymbol(nav),
                                            ),
                                            .uav => |uav| @unionInit(
                                                DwarfLoc,
                                                addr_loc,
                                                try emit.bin_file.uavSymbol(
                                                    emit.pt,
                                                    uav.val,
                                                    Type.fromInterned(uav.orig_ty)
                                                        .ptrAlignment(emit.pt.zcu),
                                                ),
                                            ),
                                            .lazy_sym, .extern_func => unreachable,
                                        };
                                        break :base &loc_buf[0];
                                    },
                                    disp: {
                                        loc_buf[1] = switch (mem.disp()) {
                                            .signed => |s| .{ .consts = s },
                                            .unsigned => |u| .{ .constu = u },
                                        };
                                        break :disp &loc_buf[1];
                                    },
                                } };
                            },
                        };

                        const local = &emit.lower.mir.locals[local_index];
                        local_index += 1;
                        try dwarf.genLocalVarDebugInfo(
                            switch (mir_inst.ops) {
                                else => unreachable,
                                .pseudo_dbg_arg_i_s,
                                .pseudo_dbg_arg_i_u,
                                .pseudo_dbg_arg_i_64,
                                .pseudo_dbg_arg_ro,
                                .pseudo_dbg_arg_fa,
                                .pseudo_dbg_arg_pfa,
                                .pseudo_dbg_arg_m,
                                .pseudo_dbg_arg_none,
                                => .arg,
                                .pseudo_dbg_var_i_s,
                                .pseudo_dbg_var_i_u,
                                .pseudo_dbg_var_i_64,
                                .pseudo_dbg_var_ro,
                                .pseudo_dbg_var_fa,
                                .pseudo_dbg_var_pfa,
                                .pseudo_dbg_var_m,
                                .pseudo_dbg_var_none,
                                => .local_var,
                            },
                            local.name.toSlice(&emit.lower.mir),
                            .fromInterned(local.type),
                            loc,
                        );
                    },
                    .eh_frame, .none => local_index += 1,
                },
                .pseudo_dbg_arg_val, .pseudo_dbg_var_val => switch (emit.debug_output) {
                    inline .dwarf, .dwarf2 => |dwarf| {
                        const local = &emit.lower.mir.locals[local_index];
                        local_index += 1;
                        try dwarf.genLocalConstDebugInfo(
                            switch (mir_inst.ops) {
                                else => unreachable,
                                .pseudo_dbg_arg_val => .comptime_arg,
                                .pseudo_dbg_var_val => .local_const,
                            },
                            local.name.toSlice(&emit.lower.mir),
                            .fromInterned(mir_inst.data.ip_index),
                        );
                    },
                    .eh_frame, .none => local_index += 1,
                },
                .pseudo_dbg_var_args_none => switch (emit.debug_output) {
                    inline .dwarf, .dwarf2 => |dwarf| try dwarf.genVarArgsDebugInfo(),
                    .eh_frame, .none => {},
                },
                .pseudo_dead_none,
                .pseudo_dbg_moved_from_i,
                .pseudo_dbg_moved_start_i,
                .pseudo_dbg_moved_end_i,
                => {},
            }
        }
    }
    for (emit.relocs.items) |reloc| {
        const target = if (is_late) reloc.target_code else emit.code_offset_mapping.items[reloc.target];
        const disp = @as(i64, @intCast(target)) - @as(i64, @intCast(reloc.inst_offset + reloc.inst_length)) + reloc.target_offset;
        const inst_bytes = emit.w.buffered()[reloc.inst_offset..][0..reloc.inst_length];
        switch (reloc.source_length) {
            else => unreachable,
            inline 1, 4 => |source_length| std.mem.writeInt(
                @Int(.signed, @as(u16, 8) * source_length),
                inst_bytes[reloc.source_offset..][0..source_length],
                @intCast(disp),
                .little,
            ),
        }
    }
    if (is_late) try emit.late.?.check(emit);
    if (emit.lower.mir.table.len > 0) {
        const ptr_size = @divExact(emit.lower.target.ptrBitWidth(), 8);
        var table_offset = std.mem.alignForward(u32, @intCast(emit.w.end), ptr_size);
        if (JumpTable.of(comp, emit.pic).? == .distances) {
            // The function contains both ends of each distance, so it can move without relocations.
            for (emit.table_relocs.items) |table_reloc| {
                const next_offset = table_reloc.source_offset + 4;
                std.mem.writeInt(
                    i32,
                    emit.w.buffered()[table_reloc.source_offset..][0..4],
                    @intCast(@as(i64, table_offset) + table_reloc.target_offset - next_offset),
                    .little,
                );
            }
            try emit.w.splatByteAll(0, table_offset - emit.w.end);
            for (emit.lower.mir.table) |entry|
                try emit.w.writeInt(i64, @as(i64, emit.finalOffset(entry)) - table_offset, .little);
        } else if (emit.bin_file.cast(.elf)) |elf_file| {
            const zo = elf_file.zigObjectPtr().?;
            const atom = zo.symbol(@backingInt(emit.atom_id)).atom(elf_file).?;

            for (emit.table_relocs.items) |table_reloc| try atom.addReloc(gpa, .{
                .r_offset = table_reloc.source_offset,
                .r_info = @as(u64, @backingInt(emit.atom_id)) << 32 | @backingInt(std.elf.R_X86_64.@"32S"),
                .r_addend = @as(i64, table_offset) + table_reloc.target_offset,
            }, zo);
            for (emit.lower.mir.table) |entry| {
                try atom.addReloc(gpa, .{
                    .r_offset = table_offset,
                    .r_info = @as(u64, @backingInt(emit.atom_id)) << 32 | @backingInt(std.elf.R_X86_64.@"64"),
                    .r_addend = emit.finalOffset(entry),
                }, zo);
                table_offset += ptr_size;
            }
            try emit.w.splatByteAll(0, table_offset - emit.w.end);
        } else if (emit.bin_file.cast(.elf2)) |elf| {
            for (emit.table_relocs.items) |table_reloc| try elf.addReloc(
                emit.atom_id,
                table_reloc.source_offset,
                elf.symbolForAtom(emit.atom_id),
                @as(i64, table_offset) + table_reloc.target_offset,
                .{ .X86_64 = .@"32S" },
            );
            for (emit.lower.mir.table) |entry| {
                try elf.addReloc(
                    emit.atom_id,
                    table_offset,
                    elf.symbolForAtom(emit.atom_id),
                    emit.finalOffset(entry),
                    .{ .X86_64 = .@"64" },
                );
                table_offset += ptr_size;
            }
            try emit.w.splatByteAll(0, table_offset - emit.w.end);
        } else unreachable;
    }
}

/// The next instruction to emit. After the last one, those come once more that need the final offsets.
inline fn nextInst(emit: *Emit, comptime is_late: bool, next: *Mir.Inst.Index) Error!?Mir.Inst.Index {
    const index = next.*;
    const offsets = emit.code_offset_mapping.items;
    if (index < offsets.len) {
        if (!is_late and emit.loop_blocks.len > 0 and emit.loop_blocks[0].start == index) {
            emit.loop_blocks = emit.loop_blocks[1..];
            try emit.alignLoop();
        }
        // A label can follow the last MIR instruction, including a branch to an
        // unreachable block that emits no instructions.
        offsets[index] = @intCast(emit.w.end);
        next.* = index + 1;
        if (index + 1 < offsets.len) return index;
    }
    return if (is_late) emit.late.?.nextInst(emit) else null;
}

/// Whether an instruction for a debugger or for unwinding has to wait for its final offset. If not, sets
/// `debug_offset`.
inline fn postpone(
    emit: *Emit,
    comptime is_late: bool,
    mir_index: Mir.Inst.Index,
    kind: LateOffsets.Record.Kind,
) Error!bool {
    emit.debug_offset = emit.w.end;
    return if (is_late) emit.late.?.postpone(emit, mir_index, kind) else false;
}

/// Where the code for an instruction is, once all code is emitted.
fn finalOffset(emit: *const Emit, inst: Mir.Inst.Index) u32 {
    const offset = emit.code_offset_mapping.items[inst];
    return if (emit.late) |*late| late.at(offset) else offset;
}

pub fn deinit(emit: *Emit) void {
    const gpa = emit.bin_file.comp.gpa;
    if (emit.late) |*late| late.deinit(gpa);
    emit.code_offset_mapping.deinit(gpa);
    emit.relocs.deinit(gpa);
    emit.table_relocs.deinit(gpa);
    emit.* = undefined;
}

pub const RelocInfo = struct {
    op_index: Lower.InstOpIndex,
    off: i32 = 0,
    target: Target,

    const Target = union(enum) {
        inst: Mir.Inst.Index,
        table,
        branch: Symbol,
        symbol: Symbol,
        tlv: Symbol,
        tls: struct {
            symbol: link.File.SymbolId,
            model: enum { TLSLD, TLSGD, GOTTPOFF },
        },

        const Symbol = struct {
            symbol: link.File.SymbolId,
            is_extern: bool,
            is_dll_import: bool = false,
            force_pcrel_direct: bool = false,
        };
    };
};

fn encodeInst(emit: *Emit, lowered_inst: Instruction, reloc_info: []const RelocInfo) Error!void {
    const comp = emit.bin_file.comp;
    const gpa = comp.gpa;
    const start_offset: u32 = @intCast(emit.w.end);
    lowered_inst.encode(emit.w, .{}) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    const end_offset: u32 = @intCast(emit.w.end);
    for (reloc_info) |reloc| switch (reloc.target) {
        .inst => |target_inst| {
            const inst_length: u4 = @intCast(end_offset - start_offset);
            const reloc_offset, const reloc_length = reloc_offset_length: {
                var reloc_offset = inst_length;
                var op_index: usize = lowered_inst.ops.len;
                while (true) {
                    op_index -= 1;
                    const op = lowered_inst.encoding.data.ops[op_index];
                    if (op == .none) continue;
                    const is_mem = op.isMemory();
                    const enc_length: u4 = if (is_mem) switch (lowered_inst.ops[op_index].mem.sib.base) {
                        .rip_inst => 4,
                        else => unreachable,
                    } else @intCast(@divCeil(op.immBitSize(), 8));
                    reloc_offset -= enc_length;
                    if (op_index == reloc.op_index) break :reloc_offset_length .{ reloc_offset, enc_length };
                    assert(!is_mem);
                }
            };
            try emit.relocs.append(emit.lower.allocator, .{
                .inst_offset = start_offset,
                .inst_length = inst_length,
                .source_offset = reloc_offset,
                .source_length = reloc_length,
                .target = target_inst,
                .target_offset = reloc.off,
            });
        },
        .table => try emit.table_relocs.append(emit.lower.allocator, .{
            .source_offset = end_offset - 4,
            .target_offset = reloc.off,
        }),
        else => if (emit.late) |*late|
            try late.relocs.append(gpa, .{ .end = end_offset, .info = reloc })
        else
            try emit.addReloc(end_offset, &reloc),
    };
}

/// Tells the linker about the address in the last four bytes of the instruction that ends at `end_offset`.
pub inline fn addReloc(emit: *Emit, end_offset: u32, reloc: *const RelocInfo) Error!void {
    const comp = emit.bin_file.comp;
    const gpa = comp.gpa;
    switch (reloc.target) {
        .inst, .table => unreachable,
        .symbol => |target| if (emit.bin_file.cast(.elf)) |elf_file| {
            const zo = elf_file.zigObjectPtr().?;
            const atom = zo.symbol(@backingInt(emit.atom_id)).atom(elf_file).?;
            const r_type: std.elf.R_X86_64 = if (!emit.pic)
                .@"32S"
            else if (target.is_extern and !target.force_pcrel_direct)
                .GOTPCREL
            else
                .PC32;
            try atom.addReloc(gpa, .{
                .r_offset = end_offset - 4,
                .r_info = @as(u64, @backingInt(target.symbol)) << 32 | @backingInt(r_type),
                .r_addend = if (emit.pic) reloc.off - 4 else reloc.off,
            }, zo);
        } else if (emit.bin_file.cast(.macho)) |macho_file| {
            const zo = macho_file.getZigObject().?;
            const atom = zo.symbols.items[@backingInt(emit.atom_id)].getAtom(macho_file).?;
            try atom.addReloc(macho_file, .{
                .tag = .@"extern",
                .offset = end_offset - 4,
                .target = @backingInt(target.symbol),
                .addend = reloc.off,
                .type = if (target.is_extern and !target.force_pcrel_direct) .got_load else .signed,
                .meta = .{
                    .pcrel = true,
                    .has_subtractor = false,
                    .length = 2,
                    .symbolnum = @intCast(@backingInt(target.symbol)),
                },
            });
        } else if (emit.bin_file.cast(.elf2)) |elf| try elf.addReloc(
            emit.atom_id,
            end_offset - 4,
            target.symbol,
            if (emit.pic) reloc.off - 4 else reloc.off,
            .{ .X86_64 = rt: {
                if (!emit.pic) break :rt .@"32S";
                if (target.is_extern and !target.force_pcrel_direct) break :rt .GOTPCREL;
                break :rt .PC32;
            } },
        ) else if (emit.bin_file.cast(.coff)) |coff| try coff.addReloc(
            @fromBackingInt(@intCast(@backingInt(emit.atom_id))),
            end_offset - 4,
            @fromBackingInt(@intCast(@backingInt(target.symbol))),
            .{ .known = reloc.off },
            .{ .AMD64 = .REL32 },
        ) else unreachable,
        .branch => |target| if (emit.bin_file.cast(.elf)) |elf_file| {
            const zo = elf_file.zigObjectPtr().?;
            const atom = zo.symbol(@backingInt(emit.atom_id)).atom(elf_file).?;
            const r_type: std.elf.R_X86_64 = .PLT32;
            try atom.addReloc(gpa, .{
                .r_offset = end_offset - 4,
                .r_info = @as(u64, @backingInt(target.symbol)) << 32 | @backingInt(r_type),
                .r_addend = reloc.off - 4,
            }, zo);
        } else if (emit.bin_file.cast(.elf2)) |elf| try elf.addReloc(
            emit.atom_id,
            end_offset - 4,
            target.symbol,
            reloc.off - 4,
            .{ .X86_64 = .PLT32 },
        ) else if (emit.bin_file.cast(.macho)) |macho_file| {
            const zo = macho_file.getZigObject().?;
            const atom = zo.symbols.items[@backingInt(emit.atom_id)].getAtom(macho_file).?;
            try atom.addReloc(macho_file, .{
                .tag = .@"extern",
                .offset = end_offset - 4,
                .target = @backingInt(target.symbol),
                .addend = reloc.off,
                .type = .branch,
                .meta = .{
                    .pcrel = true,
                    .has_subtractor = false,
                    .length = 2,
                    .symbolnum = @intCast(@backingInt(target.symbol)),
                },
            });
        } else if (emit.bin_file.cast(.coff)) |coff| try coff.addReloc(
            @fromBackingInt(@intCast(@backingInt(emit.atom_id))),
            end_offset - 4,
            @fromBackingInt(@intCast(@backingInt(target.symbol))),
            .{ .known = reloc.off },
            .{ .AMD64 = .REL32 },
        ) else return emit.fail("TODO implement {s} reloc for {s}", .{
            @tagName(reloc.target), @tagName(emit.bin_file.tag),
        }),
        .tls => |target| if (emit.bin_file.cast(.elf)) |elf_file| {
            const zo = elf_file.zigObjectPtr().?;
            const atom = zo.symbol(@backingInt(emit.atom_id)).atom(elf_file).?;
            const r_type: std.elf.R_X86_64 = switch (target.model) {
                inline else => |model| @field(std.elf.R_X86_64, @tagName(model)),
            };
            try atom.addReloc(gpa, .{
                .r_offset = end_offset - 4,
                .r_info = @as(u64, @backingInt(target.symbol)) << 32 | @backingInt(r_type),
                .r_addend = reloc.off - 4,
            }, zo);
        } else if (emit.bin_file.cast(.elf2)) |elf| try elf.addReloc(
            emit.atom_id,
            end_offset - 4,
            target.symbol,
            reloc.off - 4,
            .{ .X86_64 = switch (target.model) {
                inline else => |model| @field(std.elf.R_X86_64, @tagName(model)),
            } },
        ) else return emit.fail("TODO implement {s} reloc for {s}", .{
            @tagName(reloc.target), @tagName(emit.bin_file.tag),
        }),
        .tlv => |target| if (emit.bin_file.cast(.elf)) |elf_file| {
            const zo = elf_file.zigObjectPtr().?;
            const atom = zo.symbol(@backingInt(emit.atom_id)).atom(elf_file).?;
            const r_type: std.elf.R_X86_64 = if (emit.pic) .DTPOFF32 else .TPOFF32;
            try atom.addReloc(gpa, .{
                .r_offset = end_offset - 4,
                .r_info = @as(u64, @backingInt(target.symbol)) << 32 | @backingInt(r_type),
                .r_addend = reloc.off,
            }, zo);
        } else if (emit.bin_file.cast(.elf2)) |elf| try elf.addReloc(
            emit.atom_id,
            end_offset - 4,
            target.symbol,
            reloc.off,
            .{ .X86_64 = if (emit.pic) .DTPOFF32 else .TPOFF32 },
        ) else if (emit.bin_file.cast(.macho)) |macho_file| {
            const zo = macho_file.getZigObject().?;
            const atom = zo.symbols.items[@backingInt(emit.atom_id)].getAtom(macho_file).?;
            try atom.addReloc(macho_file, .{
                .tag = .@"extern",
                .offset = end_offset - 4,
                .target = @backingInt(target.symbol),
                .addend = reloc.off,
                .type = .tlv,
                .meta = .{
                    .pcrel = true,
                    .has_subtractor = false,
                    .length = 2,
                    .symbolnum = @intCast(@backingInt(target.symbol)),
                },
            });
        } else if (emit.bin_file.cast(.coff)) |coff| try coff.addReloc(
            @fromBackingInt(@intCast(@backingInt(emit.atom_id))),
            end_offset - 4,
            @fromBackingInt(@intCast(@backingInt(target.symbol))),
            .{ .known = reloc.off },
            .{ .AMD64 = .SECREL },
        ) else return emit.fail("TODO implement {s} reloc for {s}", .{
            @tagName(reloc.target), @tagName(emit.bin_file.tag),
        }),
    }
}

/// Several instructions replace this one, or one that only has the same register. They know nothing about an index
/// or about other operands.
fn verifySymbolLoad(emit: *Emit, inst: Instruction, op_index: usize) Error!void {
    switch (inst.encoding.mnemonic) {
        .lea, .mov => if (op_index == 1 and inst.ops[0] == .reg and inst.ops[0].reg.isClass(.general_purpose) and
            inst.ops[1].mem.scaleIndex() == null) return,
        else => {},
    }
    return emit.failSymbol(inst, "SymbolOperand");
}

fn failSymbol(emit: *Emit, inst: Instruction, reason: []const u8) Error {
    return emit.fail("no relocation for the symbol in '{f}' (Zig compiler bug): {s}", .{ inst, reason });
}

/// Loads or takes the address of a thread local variable that another module can define, for ELF.
/// Its place in the thread local storage is only known at run time, so it comes from the GOT.
/// Writes the same registers as the code for the variables of this module.
fn encodeExternTls(emit: *Emit, lowered_inst: Instruction, off: i32, symbol: link.File.SymbolId) Error!void {
    const comp = emit.bin_file.comp;
    const address: Instruction.Memory = if (emit.pic and comp.config.output_mode != .Exe) address: {
        // General dynamic. A linker that knows the variable replaces all 16 bytes, prefixes included.
        try emit.w.writeAll("\x66");
        try emit.encodeInst(try .new(.none, .lea, &.{
            .{ .reg = .rdi },
            .{ .mem = .initRip(.none, 0) },
        }, emit.lower.target), &.{.{
            .op_index = 1,
            .target = .{ .tls = .{ .symbol = symbol, .model = .TLSGD } },
        }});
        try emit.w.writeAll("\x66\x66\x48");
        const lib_name: ?[]const u8 = if (comp.config.link_libc) "c" else null;
        try emit.encodeInst(try .new(.none, .call, &.{
            .{ .imm = .s(0) },
        }, emit.lower.target), &.{.{
            .op_index = 0,
            .target = .{ .branch = .{
                .symbol = if (emit.bin_file.cast(.elf)) |elf_file|
                    @fromBackingInt(@intCast(try elf_file.getGlobalSymbol("__tls_get_addr", lib_name)))
                else
                    try emit.bin_file.cast(.elf2).?.externSymbol(.{
                        .name = "__tls_get_addr",
                        .lib_name = lib_name,
                        .type = .FUNC,
                    }),
                .is_extern = true,
            } },
        }});
        break :address .initSib(.none, .{ .base = .{ .reg = .rax }, .disp = off });
    } else address: {
        // Initial exec. The library of the variable is loaded together with the program.
        try emit.encodeInst(try .new(.none, .mov, &.{
            .{ .reg = .rax },
            .{ .mem = .initRip(.qword, 0) },
        }, emit.lower.target), &.{.{
            .op_index = 1,
            .target = .{ .tls = .{ .symbol = symbol, .model = .GOTTPOFF } },
        }});
        try emit.encodeInst(try .new(.none, .mov, &.{
            .{ .reg = .rdi },
            .{ .mem = .initSib(.qword, .{ .base = .{ .reg = .fs } }) },
        }, emit.lower.target), &.{});
        break :address .initSib(.none, .{
            .base = .{ .reg = .rax },
            .scale_index = .{ .index = .rdi, .scale = 1 },
            .disp = off,
        });
    };
    switch (lowered_inst.encoding.mnemonic) {
        .lea, .mov => |mnemonic| try emit.encodeInst(try .new(.none, mnemonic, &.{
            lowered_inst.ops[0],
            .{ .mem = address },
        }, emit.lower.target), &.{}),
        else => unreachable,
    }
}

fn alignLoop(emit: *Emit) std.Io.Writer.Error!void {
    try Relax.writePadding(emit.w, @intCast(LoopHeads.alignment.forward(emit.w.end) - emit.w.end));
}

/// Encodes the jump that was just emitted for `mir_index` with a one byte offset if that is sure to
/// reach its target. `Relax` does better when all code is known.
fn shortenJump(emit: *Emit, comptime is_late: bool, mir_index: Mir.Inst.Index) void {
    const reloc = &emit.relocs.items[emit.relocs.items.len - 1];
    const inst_bytes = emit.w.buffered()[reloc.inst_offset..];
    const short_opcode = switch (inst_bytes[0]) {
        0xe9 => 0xeb,
        0x0f => if (inst_bytes[1] & 0xf0 == 0x80) inst_bytes[1] - 0x10 else return,
        else => return,
    };
    const short_length = 2;
    if (is_late) {
        // Leaves the jump as it is, but remembers what would happen without `Relax`.
        if (emit.late.?.mode == .loops) reloc.stays_long = !emit.isSureToReach(reloc, mir_index, short_length);
        return;
    }
    if (!emit.isSureToReach(reloc, mir_index, short_length)) return;
    assert(reloc.target_offset == 0);
    inst_bytes[0] = short_opcode;
    emit.w.undo(inst_bytes.len - short_length);
    reloc.inst_length = short_length;
    reloc.source_offset = 1;
    reloc.source_length = 1;
}

inline fn isSureToReach(emit: *Emit, reloc: *const Reloc, mir_index: Mir.Inst.Index, short_length: u32) bool {
    if (reloc.target > mir_index) {
        var distance = JumpDistance.max(&emit.lower.mir, mir_index, reloc.target);
        for (emit.loop_blocks) |block| {
            if (block.start > reloc.target or distance > std.math.maxInt(i8)) break;
            if (block.is_head and block.start > mir_index) distance += LoopHeads.max_padding;
        }
        return distance <= std.math.maxInt(i8);
    }
    return reloc.inst_offset + short_length - emit.code_offset_mapping.items[reloc.target] <= -std.math.minInt(i8);
}

pub fn fail(emit: *Emit, comptime format: []const u8, args: anytype) Error {
    return switch (emit.lower.fail(format, args)) {
        error.LowerFail => error.EmitFail,
        else => |e| e,
    };
}

const Reloc = struct {
    /// Offset of the instruction.
    inst_offset: u32,
    /// Length of the instruction.
    inst_length: u4,
    /// Offset of the relocation within the instruction.
    source_offset: u4,
    /// Length of the relocation.
    source_length: u4,
    /// Target of the relocation.
    target: Mir.Inst.Index,
    /// Offset from the target.
    target_offset: i32,
    /// For a jump with an offset of four bytes, see `Relax.Jump.stays_long`.
    stays_long: bool = false,
    /// Where the target is, only set by `LateOffsets`.
    target_code: u32 = undefined,
};

const TableReloc = struct {
    /// Offset of the relocation.
    source_offset: u32,
    /// Offset from the start of the table.
    target_offset: i32,
};

pub const Loc = struct {
    line: u32,
    column: u32,
    is_stmt: ?bool = null,
    end: bool = false,
};

pub fn dbgAdvanceLineAndPc(emit: *Emit, loc: Loc) Error!void {
    switch (emit.debug_output) {
        inline .dwarf, .dwarf2 => |dwarf| {
            const delta_line = @as(i33, loc.line) - @as(i33, emit.prev_di_loc.line);
            const delta_pc: usize = emit.debug_offset - emit.prev_di_pc;
            log.debug("  (advance pc={d} and line={d})", .{ delta_pc, delta_line });
            if (loc.is_stmt) |is_stmt| if (is_stmt != emit.prev_di_loc.is_stmt) try dwarf.negateStmt();
            if (loc.column != emit.prev_di_loc.column) try dwarf.setColumn(loc.column);
            try dwarf.advanceLineAndPc(delta_line, delta_pc, loc.end);
            const is_stmt = loc.is_stmt orelse emit.prev_di_loc.is_stmt;
            emit.prev_di_loc = loc;
            emit.prev_di_loc.is_stmt = is_stmt;
            emit.prev_di_pc = emit.debug_offset;
        },
        .eh_frame, .none => {},
    }
}

const assert = std.debug.assert;
const bits = @import("bits.zig");
const codegen = @import("../../codegen.zig");
const Emit = @This();
const encoder = @import("encoder.zig");
const Instruction = encoder.Instruction;
const InternPool = @import("../../InternPool.zig");
const link = @import("../../link.zig");
const JumpDistance = @import("JumpDistance.zig");
const JumpTable = @import("JumpTable.zig");
const log = std.log.scoped(.emit);
const LateOffsets = @import("LateOffsets.zig");
const LoopHeads = @import("LoopHeads.zig");
const Lower = @import("Lower.zig");
const Mir = @import("Mir.zig");
const Relax = @import("Relax.zig");
const std = @import("std");
const Type = @import("../../Type.zig");
const Zcu = @import("../../Zcu.zig");
