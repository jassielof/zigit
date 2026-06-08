const std = @import("std");

// TODO: This shouldn't be used, I/O should be passed explicitly just like allocators.
/// Process-wide I/O handle for library code that is not passed `std.process.Init.io`.
pub fn defaultIo() std.Io {
    return std.Io.Threaded.global_single_threaded.io();
}
