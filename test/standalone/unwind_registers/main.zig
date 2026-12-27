//! Unwinds a function that saves registers for the values which it keeps over calls. The registers of its caller have
//! to be back afterwards.
const std = @import("std");

const marks = [5]u64{ 0x1111, 0x2222, 0x3333, 0x4444, 0x5555 };

pub fn main() !void {
    var sum: u64 = undefined;
    asm volatile (
        \\ movq $0x1111, %%r11
        \\ movq $0x2222, %%r12
        \\ movq $0x3333, %%r13
        \\ movq $0x4444, %%r14
        \\ movq $0x5555, %%r15
        \\ callq *%[function]
        : [sum] "={rax}" (sum),
        : [function] "{rbx}" (&keepsValues),
        : .{ .rax = true, .rcx = true, .rdx = true, .rsi = true, .rdi = true, .rbx = true, .r8 = true, .r9 = true, .r10 = true, .r11 = true, .r12 = true, .r13 = true, .r14 = true, .r15 = true, .memory = true, .xmm0 = true, .xmm1 = true, .xmm2 = true, .xmm3 = true, .xmm4 = true, .xmm5 = true, .xmm6 = true, .xmm7 = true, .xmm8 = true, .xmm9 = true, .xmm10 = true, .xmm11 = true, .xmm12 = true, .xmm13 = true, .xmm14 = true, .xmm15 = true });
    if (sum == 0) return error.WrongSum;
}

noinline fn next(x: u64) u64 {
    return x *% 3 +% 1;
}

/// What this keeps in registers over the calls is not in the slots of its frame.
noinline fn keepsValues() u64 {
    var a: u64 = 1;
    var b: u64 = 2;
    var c: u64 = 3;
    var d: u64 = 4;
    var e: u64 = 5;
    var round: u32 = 0;
    while (round < 5) : (round += 1) {
        a +%= next(b);
        b +%= next(c);
        c +%= next(d);
        d +%= next(e);
        e +%= next(a);
        if (round == 3) checkCaller();
    }
    return a ^ b ^ c ^ d ^ e;
}

noinline fn checkCaller() void {
    check() catch |err| std.debug.panic("unwinding failed: {t}", .{err});
}

fn check() !void {
    const info = try std.debug.getSelfDebugInfo();
    const io = std.Options.debug_io;
    const registers: std.debug.cpu_context.Native = .current();
    var unwinder: std.debug.SelfInfo.UnwindContext = .init(&registers);
    defer unwinder.deinit();
    // Up to the call in `main`. Functions that are inlined have no frame.
    for (0..8) |_| {
        _ = try info.unwindFrame(io, &unwinder);
        var found: usize = 0;
        for (marks, 11..) |mark, register| {
            const bytes = try unwinder.cpu_state.dwarfRegisterBytes(@intCast(register));
            if (std.mem.readInt(u64, bytes[0..8], .native) == mark) found += 1;
        }
        if (found == marks.len) return;
    }
    return error.RegistersNotRestored;
}
