//! A section with a thread-local variable cannot contain other variables, whichever comes first.
const options = @import("options");

threadlocal var tls: u32 linksection("sec") = 1;
var normal: u32 linksection("sec") = 1;

comptime {
    if (options.tls_first) {
        _ = &tls;
        _ = &normal;
    } else {
        _ = &normal;
        _ = &tls;
    }
}

pub fn main() void {}
