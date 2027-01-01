//src/kernel/fs_access.zig

const std = @import("std");
const CodaFs = @import("fs/coda_fs.zig").CodaFs;

pub var fs: ?*CodaFs = null;

var buf: [8192]u8 = undefined;
var fba = std.heap.FixedBufferAllocator.init(&buf);

/// Allocator for filesystem calls made from syscalls. Reset before each use.
pub fn allocator() std.mem.Allocator {
    fba.reset();
    return fba.allocator();
}
