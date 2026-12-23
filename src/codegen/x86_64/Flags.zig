//! Which instructions write the status flags. Codegen keeps the results of comparisons there.

/// `true` if the flags do not have the same value after the instruction, or if that is not known.
/// There is no `else` for the tags, so that a new one has to be put into one of the groups.
pub fn isWrittenBy(fixes: Mir.Inst.Fixes, tag: Mir.Inst.Tag) bool {
    return switch (tag) {
        // These have the same tag as instructions on vectors and floats, which leave the flags alone.
        .add, .@"and", .andn, .cmp, .div, .mul, .@"or", .sub, .xor => !isVectorOrFloat(fixes) and fixes != ._x,
        // Without flags: rorx, sarx, shlx, shrx.
        .ro, .sa, .sh => fixes != ._x and fixes != ._lx and fixes != ._rx,
        // inc, dec, clc, clrssbsy, stc, and another spelling of int1
        .in, .de, .cl, .st => switch (fixes) {
            ._c, .@"lock _c", ._rssbsy, ._t1 => true,
            else => false,
        },
        // Other spellings of popf and bextr.
        .pop => fixes == ._f,
        .extr => fixes == .b_,
        // rdrand, rdseed
        .rd => fixes == ._rand or fixes == ._seed,
        // Only the variants with a key locker handle.
        .aesdec, .aesenc => switch (fixes) {
            ._128kl, ._256kl, ._wide128kl, ._wide256kl => true,
            else => false,
        },
        // sysenter
        .enter => fixes == .sys_,
        // tpause
        .pause => fixes == .t_,
        // umwait
        .wait => fixes == .um_,

        // zig fmt: off
        .aa, .adc, .ado, .arpl, .bextr, .bls, .bs, .bt, .bzhi, .call, .cmc, .cmpxchg, .comi, .da, .encodekey, .enqcmd,
        .exit, .int, .lar, .loadiwkey, .lsl, .lzcnt, .neg, .popcnt, .popf, .pseudo, .rc, .ret, .rsm, .sahf, .sbb, .sca,
        .@"test", .tzcnt, .ucomi, .ver, .xadd,
        => true,

        .@"2xm1", .abs, .ackssd, .ackssw, .ackusd, .ackusw, .adds, .addsub, .addus, .aesdeclast, .aesenclast, .aesimc,
        .aeskeygenassist, .alignr, .avg, .blend, .blendv, .bound, .broadcast, .cbw, .cdq, .cdqe, .chs, .clex, .cmov,
        .cmpeq, .cmpgt, .com, .cos, .cpuid, .cqo, .crc32, .cvtdq2, .cvtpd2, .cvtpd2dq, .cvtpd2pi, .cvtph2, .cvtpi2,
        .cvtps2, .cvtps2dq, .cvtps2ph, .cvtps2pi, .cvtsd2, .cvtsd2si, .cvtsi2, .cvtss2, .cvtss2si, .cvttpd2dq, .cvttpd2pi,
        .cvttps2dq, .cvttps2pi, .cvttsd2si, .cvttss2si, .cwd, .cwde, .divr, .dp, .emms, .endbr, .extract,
        .fence, .fmadd132, .fmadd213, .fmadd231, .free, .gf2p8affineinvq, .gf2p8affineq, .gf2p8mul, .hlt, .hreset, .init,
        .insert, .insr, .inv, .j, .lahf, .ld, .lea, .leave, .lgdt, .lidt, .lldt, .lmsw, .lod, .loop, .ltr, .maddubs, .maddw,
        .maskmov, .max, .maxs, .maxu, .min, .minposu, .mins, .minu, .mov, .mova, .movddup, .movh, .movhl, .movl, .movlh,
        .movmsk, .movshdup, .movsldup, .movsx, .movsxb, .movsxd, .movsxw, .movu, .movzx, .movzxb, .movzxd, .movzxw, .mulh,
        .mulhrs, .mulhu, .mull, .nop, .not, .out, .patan, .pdep, .perm, .perm2, .permil, .pext, .prefetch, .prem,
        .ptan, .push, .pushf, .rndint, .round, .rstor, .sadb, .save, .scale, .senduipi, .serialize, .set, .sha1msg,
        .sha1nexte, .sha1rnds, .sha256msg, .sha256rnds, .shuf, .shufh, .shufl, .sidt, .sign, .sin, .sincos, .sldt, .sll,
        .sllv, .smsw, .sqrt, .sra, .srav, .srl, .srlv, .sto, .stt, .subr, .subs, .subus, .swap, .tst, .ucom, .ud, .umonitor,
        .unpckh, .unpckhbw, .unpckhdq, .unpckhqdq, .unpckhwd, .unpckl, .unpcklbw, .unpckldq, .unpcklqdq, .unpcklwd, .wr,
        .xam, .xch, .xgetbv, .xlat, .xtract, .yl2x,
        => false,
        // zig fmt: on
    };
}

fn isVectorOrFloat(fixes: Mir.Inst.Fixes) bool {
    return switch (fixes) {
        ._ss, ._ps, ._sd, ._pd => true,
        .f_, .f_p, .fi_ => true,
        .h_ps, .h_pd, .vh_ps, .vh_pd => true,
        .p_, .p_b, .p_w, .p_d, .p_q, .p_dq, .p_udq, .pcl_qdq, .vpcl_qdq, .ph_d, .ph_w, .ph_sw => true,
        .v_ss, .v_ps, .v_sd, .v_pd, .vp_, .vp_b, .vp_w, .vp_d, .vp_q, .vp_dq, .vp_udq, .vph_d, .vph_w, .vph_sw => true,
        else => false,
    };
}

// Checks each combination of a tag and fixes that is an instruction, so that a new one does not get a wrong
// answer from the group of its tag. The other direction only costs a spill.
comptime {
    @setEvalBranchQuota(200_000);
    for (std.enums.values(Mir.Inst.Tag)) |tag| for (std.enums.values(Mir.Inst.Fixes)) |fixes| {
        const mnemonic = Lower.mnemonicOf(fixes, tag) orelse continue;
        if (isWrittenByMnemonic(fixes, mnemonic) and !isWrittenBy(fixes, tag))
            @compileError(@tagName(mnemonic) ++ " writes the flags");
    };
}

/// From the descriptions in the Intel manual. Calls, returns and interrupts are here because nothing in the flags
/// survives them.
fn isWrittenByMnemonic(fixes: Mir.Inst.Fixes, mnemonic: encoder.Instruction.Mnemonic) bool {
    return switch (mnemonic) {
        // The comparison of strings has the same name as the one of floats.
        .cmpsd => fixes != ._sd,

        // zig fmt: off
        .aaa, .aad, .aam, .aas, .adc, .adcx, .add, .adox, .aesdec128kl, .aesdec256kl, .aesdecwide128kl, .aesdecwide256kl,
        .aesenc128kl, .aesenc256kl, .aesencwide128kl, .aesencwide256kl, .@"and", .andn, .arpl, .bextr, .blsi, .blsmsk,
        .blsr, .bsf, .bsr, .bt, .btc, .btr, .bts, .bzhi, .call, .clc, .clrssbsy, .cmc, .cmp, .cmps, .cmpsb, .cmpsq, .cmpsw,
        .cmpxchg, .cmpxchg16b, .cmpxchg8b, .comisd, .comiss, .daa, .das, .dec, .div, .encodekey128, .encodekey256, .enqcmd,
        .enqcmds, .fcomi, .fcomip, .fucomi, .fucomip, .idiv, .imul, .inc, .int, .int1, .int3, .into, .iret, .iretd, .iretq,
        .iretw, .lar, .loadiwkey, .lret, .lsl, .lzcnt, .mul, .neg, .@"or", .popcnt, .popf, .popfd, .popfq, .ptest, .rcl,
        .rcr, .rdrand, .rdseed, .ret, .rol, .ror, .rsm, .sahf, .sal, .sar, .sbb, .scas, .scasb, .scasd, .scasq, .scasw, .shl,
        .shld, .shr, .shrd, .stc, .sub, .syscall, .sysenter, .sysexit, .sysret, .@"test", .testui, .tpause, .tzcnt,
        .ucomisd, .ucomiss, .uiret, .umwait, .vcomisd, .vcomiss, .verr, .verw, .vptest, .vtestpd, .vtestps, .vucomisd,
        .vucomiss, .xadd, .xor,
        => true,
        // zig fmt: on
        else => false,
    };
}

const encoder = @import("encoder.zig");
const Lower = @import("Lower.zig");
const Mir = @import("Mir.zig");
const std = @import("std");
