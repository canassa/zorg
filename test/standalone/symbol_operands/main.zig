const std = @import("std");
const access = @import("access.zig");
const has_library = @import("options").has_library;

const library = struct {
    extern var library_words: [16]u64;
    extern fn libraryCheck(index: usize) c_int;
};

noinline fn storeInLibrary(index: usize) void {
    library.library_words[index] = index + 100;
    library.library_words[index + 1] = 7;
}

noinline fn loadFromLibrary(index: usize) u64 {
    return library.library_words[index] + library.library_words[3];
}

pub fn main() !void {
    var index: usize = 5;
    _ = &index;
    while (index < 9) : (index += 1) {
        try access.check(index);
        if (has_library) {
            if (loadFromLibrary(index + 2) != 10) return error.LibraryLoad;
            storeInLibrary(index);
            if (loadFromLibrary(index) != index + 105) return error.LibraryStore;
            if (library.libraryCheck(index) != 0) return error.LibraryCheck;
        }
    }
}
