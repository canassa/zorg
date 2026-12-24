const image_base = 0x10000000;
const constant: u32 = 1;
var variable: u32 = 2;

pub fn main() void {
    if (@intFromPtr(&main) < image_base) @panic("code is below the image base");
    if (@intFromPtr(&constant) < image_base) @panic("constant is below the image base");
    if (@intFromPtr(&variable) < image_base) @panic("variable is below the image base");
}
