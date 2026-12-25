//! An address in read-only data has to be known at link time, so only a copy can work.
extern var variable: u32;
extern fn increment() void;
extern fn address() *u32;

const pointer: *u32 linksection(".rodata") = &variable;

pub fn main() void {
    increment();
    const copy = @as(*const volatile *u32, &pointer).*;
    if (copy.* != 2) @panic("the program does not see the change of the library");
    if (copy != address()) @panic("the library uses another variable");
}
