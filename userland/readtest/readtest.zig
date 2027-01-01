pub fn panic(_: []const u8, _: ?*anyopaque, _: ?usize) noreturn {
    while (true) {}
}

const FAILED: u64 = 0xFFFFFFFFFFFFFFFF;

fn syscall(n: u64, a: u64, b: u64, c: u64) u64 {
    return asm volatile ("int $0x80"
        : [ret] "={rax}" (-> u64),
        : [n] "{rax}" (n),
          [a] "{rdi}" (a),
          [b] "{rsi}" (b),
          [c] "{rdx}" (c),
        : .{ .memory = true });
}

fn print(msg: []const u8) void {
    _ = syscall(1, @intFromPtr(msg.ptr), msg.len, 0x0B);
}

fn exitTask() noreturn {
    _ = syscall(0, 0, 0, 0);
    while (true) {}
}

fn fail(msg: []const u8) noreturn {
    print(msg);
    exitTask();
}

// Header flags = 1 selects ring 3.
comptime {
    asm (
        \\.section .header,"a",@progbits
        \\.long 0x505A4443
        \\.short 1
        \\.short 1
        \\.long _entry_offset
        \\.long _image_size
        \\.previous
    );
}

export fn _start() callconv(.c) void {
    const name = "readtest";
    const fd = syscall(8, @intFromPtr(name.ptr), name.len, 0);
    if (fd == FAILED) fail("readtest: open failed\n");

    // Reading into the code image must be refused.
    if (syscall(9, fd, @intFromPtr(name.ptr), 1) != FAILED)
        fail("readtest: wrote to code\n");

    var buf: [16]u8 = undefined;
    var total: usize = 0;
    while (true) {
        const n = syscall(9, fd, @intFromPtr(&buf), buf.len);
        if (n == FAILED) fail("readtest: read failed\n");
        if (n == 0) break;
        if (total == 0) {
            if (n < 4) fail("readtest: short read\n");
            print(buf[0..4]); // header magic: CDZP
            print("\n");
        }
        total += n;
    }
    if (total == 0) fail("readtest: empty file\n");

    if (syscall(10, fd, 0, 0) != 0) fail("readtest: close failed\n");
    if (syscall(10, fd, 0, 0) != FAILED) fail("readtest: double close\n");

    print("readtest: PASS\n");
    exitTask();
}
