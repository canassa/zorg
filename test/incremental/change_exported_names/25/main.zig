const std = @import("std");
const io = std.Io.Threaded.global_single_threaded.io();

const c = struct {
    extern fn foo() u32;
    extern fn bar() u32;
};

pub fn main() !void {
    var stdout = std.Io.File.stdout().writerStreaming(io, &.{});
    try stdout.interface.print("{d} {d} {d}\n", .{ call(), callOther(), new0() + new1() + new2() + new3() + new4() + new5() + new6() + new7() + new8() + new9() + new10() + new11() + new12() + new13() + new14() + new15() + new16() + new17() + new18() + new19() + new20() + new21() + new22() + new23() + new24() + new25() + new26() + new27() + new28() + new29() + new30() + new31() + new32() + new33() + new34() + new35() + new36() + new37() + new38() + new39() + new40() + new41() + new42() + new43() + new44() + new45() + new46() + new47() + new48() + new49() + new50() + new51() + new52() + new53() + new54() + new55() + new56() + new57() + new58() + new59() + new60() + new61() + new62() + new63() + new64() + new65() + new66() + new67() + new68() + new69() + new70() + new71() + new72() + new73() + new74() + new75() + new76() + new77() + new78() + new79() });
}

/// Nothing in here changes, only what the names refer to.
fn call() u32 {
    return c.foo();
}
fn callOther() u32 {
    return c.bar();
}
fn unrelated() u32 {
    return 0;
}

fn one() callconv(.c) u32 {
    return 1;
}
fn two() callconv(.c) u32 {
    return 2;
}

fn new0() u32 {
    return 0;
}
fn new1() u32 {
    return 1;
}
fn new2() u32 {
    return 2;
}
fn new3() u32 {
    return 3;
}
fn new4() u32 {
    return 4;
}
fn new5() u32 {
    return 5;
}
fn new6() u32 {
    return 6;
}
fn new7() u32 {
    return 7;
}
fn new8() u32 {
    return 8;
}
fn new9() u32 {
    return 9;
}
fn new10() u32 {
    return 10;
}
fn new11() u32 {
    return 11;
}
fn new12() u32 {
    return 12;
}
fn new13() u32 {
    return 13;
}
fn new14() u32 {
    return 14;
}
fn new15() u32 {
    return 15;
}
fn new16() u32 {
    return 16;
}
fn new17() u32 {
    return 17;
}
fn new18() u32 {
    return 18;
}
fn new19() u32 {
    return 19;
}
fn new20() u32 {
    return 20;
}
fn new21() u32 {
    return 21;
}
fn new22() u32 {
    return 22;
}
fn new23() u32 {
    return 23;
}
fn new24() u32 {
    return 24;
}
fn new25() u32 {
    return 25;
}
fn new26() u32 {
    return 26;
}
fn new27() u32 {
    return 27;
}
fn new28() u32 {
    return 28;
}
fn new29() u32 {
    return 29;
}
fn new30() u32 {
    return 30;
}
fn new31() u32 {
    return 31;
}
fn new32() u32 {
    return 32;
}
fn new33() u32 {
    return 33;
}
fn new34() u32 {
    return 34;
}
fn new35() u32 {
    return 35;
}
fn new36() u32 {
    return 36;
}
fn new37() u32 {
    return 37;
}
fn new38() u32 {
    return 38;
}
fn new39() u32 {
    return 39;
}
fn new40() u32 {
    return 40;
}
fn new41() u32 {
    return 41;
}
fn new42() u32 {
    return 42;
}
fn new43() u32 {
    return 43;
}
fn new44() u32 {
    return 44;
}
fn new45() u32 {
    return 45;
}
fn new46() u32 {
    return 46;
}
fn new47() u32 {
    return 47;
}
fn new48() u32 {
    return 48;
}
fn new49() u32 {
    return 49;
}
fn new50() u32 {
    return 50;
}
fn new51() u32 {
    return 51;
}
fn new52() u32 {
    return 52;
}
fn new53() u32 {
    return 53;
}
fn new54() u32 {
    return 54;
}
fn new55() u32 {
    return 55;
}
fn new56() u32 {
    return 56;
}
fn new57() u32 {
    return 57;
}
fn new58() u32 {
    return 58;
}
fn new59() u32 {
    return 59;
}
fn new60() u32 {
    return 60;
}
fn new61() u32 {
    return 61;
}
fn new62() u32 {
    return 62;
}
fn new63() u32 {
    return 63;
}
fn new64() u32 {
    return 64;
}
fn new65() u32 {
    return 65;
}
fn new66() u32 {
    return 66;
}
fn new67() u32 {
    return 67;
}
fn new68() u32 {
    return 68;
}
fn new69() u32 {
    return 69;
}
fn new70() u32 {
    return 70;
}
fn new71() u32 {
    return 71;
}
fn new72() u32 {
    return 72;
}
fn new73() u32 {
    return 73;
}
fn new74() u32 {
    return 74;
}
fn new75() u32 {
    return 75;
}
fn new76() u32 {
    return 76;
}
fn new77() u32 {
    return 77;
}
fn new78() u32 {
    return 78;
}
fn new79() u32 {
    return 79;
}
comptime {
    @export(&two, .{ .name = "foo" });
}
comptime {
    @export(&one, .{ .name = "bar" });
}
