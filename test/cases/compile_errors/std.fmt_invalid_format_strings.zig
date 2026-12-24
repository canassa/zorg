const print = @import("std").debug.print;

export fn missingOpening() void {
    print("0123456789 0123456789 0123456789 0123456789 0123456789 012345678}", .{});
}

export fn missingClosing() void {
    print("0123456789 0123456789 0123456789 0123456789 0123456789 012345678{d", .{1});
}

export fn tooFewArguments() void {
    print("{d} {{}} {d}", .{1});
}

export fn unusedArgument() void {
    print("0123456789 0123456789 0123456789 0123456789 0123456789 0123456789 {{}}", .{1});
}

export fn unknownName() void {
    print("{[a]d} {[b]d}", .{ .a = 1 });
}

// error
//
// :?:?: error: missing opening {
// :?:?: error: missing closing }
// :?:?: error: no argument with name 'b'
// :?:?: error: too few arguments
// :?:?: error: unused argument in '0123456789 0123456789 0123456789 0123456789 0123456789 0123456789 {{}}'
