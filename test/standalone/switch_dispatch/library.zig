const switches = @import("switches.zig");

export fn runSwitches(is_absolute: bool) bool {
    switches.run(if (is_absolute) .absolute else .relative) catch return false;
    return true;
}
