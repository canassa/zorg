const options = @import("options");

extern fn runSwitches(is_absolute: bool) bool;

pub fn main() !void {
    try @import("switches.zig").run(if (options.is_absolute) .absolute else .relative);
    if (options.has_library and !runSwitches(options.is_library_absolute)) return error.LibraryFailed;
}
