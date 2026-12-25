//! Initial values with the address of the variable, in every section which is writable while the
//! program is loaded.
extern var variable: u32;
extern fn increment() void;
extern fn address() *u32;

const Unaligned = extern struct { byte: u8, pointer: *align(1) u32 align(1) };

var data: *u32 = &variable;
const relro: *u32 = &variable;
threadlocal var tls: *u32 = &variable;
var data_unaligned: Unaligned = .{ .byte = 1, .pointer = &variable };
const relro_unaligned: Unaligned = .{ .byte = 2, .pointer = &variable };
threadlocal var tls_unaligned: Unaligned = .{ .byte = 3, .pointer = &variable };

pub fn main() void {
    increment();
    check(@as(*const volatile *u32, &data).*);
    check(@as(*const volatile *u32, &relro).*);
    check(@as(*const volatile *u32, &tls).*);
    checkUnaligned(&data_unaligned, 1);
    checkUnaligned(&relro_unaligned, 2);
    checkUnaligned(&tls_unaligned, 3);
}

fn check(pointer: *align(1) u32) void {
    if (pointer != address()) @panic("the library uses another variable");
    if (pointer.* != 2) @panic("the program does not see the change of the library");
}

fn checkUnaligned(unaligned: *const volatile Unaligned, byte: u8) void {
    if (unaligned.byte != byte) @panic("the byte next to the pointer has changed");
    check(unaligned.pointer);
}
