//! Only code uses the variable. With debug info, the debug info has its address too.
extern var variable: u32;
extern fn increment() void;
extern fn address() *u32;

pub fn main() void {
    increment();
    if (variable != 2) @panic("the program does not see the change of the library");
    if (address() != &variable) @panic("the library uses another variable");
}
