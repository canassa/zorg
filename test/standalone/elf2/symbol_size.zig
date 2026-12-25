export var array: [48]u8 = @splat(1);
extern fn sizeOfArray() u32;
extern fn sizeOfArrayPlusTwo() u32;

pub fn main() void {
    if (sizeOfArray() != 48) @panic("wrong size");
    if (sizeOfArrayPlusTwo() != 50) @panic("wrong size with an addend");
}
