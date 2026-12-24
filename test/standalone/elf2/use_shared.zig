extern fn add(a: i32, b: i32) i32;
extern fn addCalls() i32;

pub fn main() void {
    if (add(1, 2) != 3) @panic("wrong sum");
    if (addCalls() != 1) @panic("wrong number of calls");
}
