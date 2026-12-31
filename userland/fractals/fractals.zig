const std = @import("std");

pub fn panic(msg: []const u8, error_return_trace: ?*anyopaque, ret_addr: ?usize) noreturn {
    _ = msg;
    _ = error_return_trace;
    _ = ret_addr;
    while (true) {}
}

// Program header matching CadenzaOS kernel binfmt.zig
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

// -----------------------------------------------------------------------------
//  SYSCALL HELPERS
// -----------------------------------------------------------------------------

const COLOUR: u64 = 0x0B;

fn printString(msg: []const u8, colour: u64) void {
    asm volatile (
        \\ int $0x80
        :
        : [rax] "{rax}" (@as(u64, 1)),
          [rdi] "{rdi}" (@as(u64, @intFromPtr(msg.ptr))),
          [rsi] "{rsi}" (@as(u64, msg.len)),
          [rdx] "{rdx}" (colour),
    );
}

fn printChar(char: u64, colour: u64) void {
    asm volatile (
        \\ int $0x80
        :
        : [rax] "{rax}" (@as(u64, 4)),
          [rdi] "{rdi}" (char),
          [rsi] "{rsi}" (colour),
    );
}

fn drawImage(x: u64, y: u64, width: u64, height: u64, data: []const u8) u64 {
    var ret: u64 = undefined;
    asm volatile (
        \\ int $0x80
        : [ret] "={rax}" (ret),
        : [sys] "{rax}" (@as(u64, 11)),
          [x] "{rdi}" (x),
          [y] "{rsi}" (y),
          [w] "{rdx}" (width),
          [h] "{r10}" (height),
          [ptr] "{r8}" (@as(u64, @intFromPtr(data.ptr))),
          [len] "{r9}" (@as(u64, data.len)),
        : .{ .memory = true, .rcx = true, .r11 = true });
    return ret;
}

fn exitTask() noreturn {
    asm volatile (
        \\ int $0x80
        :
        : [rax] "{rax}" (@as(u64, 0)),
    );
    while (true) asm volatile ("hlt");
}

// -----------------------------------------------------------------------------
//  PROGRAM ENTRY
// -----------------------------------------------------------------------------

export fn _start(argc: u64, argv: [*]const [*:0]const u8) callconv(.c) void {
    _ = argc;
    _ = argv;

    // Read the CS register to check current privilege level
    var cs: u16 = 0;
    asm volatile ("mov %%cs, %[ret]"
        : [ret] "=r" (cs),
    );
    const ring = cs & 0b11;

    printString("Fractals starting in Ring: ", COLOUR);
    printChar('0' + @as(u64, ring), COLOUR);
    printString("\n", COLOUR);

    // 100 pixels * 3 bytes (R, G, B) = 300 bytes for a 1-pixel-tall row
    const width: u64 = 100;
    const height: u64 = 1;
    var red_row: [300]u8 = undefined;

    var px: usize = 0;
    while (px < 100) : (px += 1) {
        red_row[px * 3 + 0] = 255;
        red_row[px * 3 + 1] = 0;
        red_row[px * 3 + 2] = 0;
    }

    // 1. Short red line at x = 100, y = 400
    const rc1 = drawImage(100, 400, width, height, red_row[0..]);
    if (rc1 != 0) {
        printString("drawImage (100, 400) rejected\n", COLOUR);
    }

    // 2. Clipped red line near right edge at x = 1000, y = 400
    const rc2 = drawImage(770, 400, width, height, red_row[0..]);
    if (rc2 != 0) {
        printString("drawImage (770, 400) rejected\n", COLOUR);
    }

    // Placeholder for your Mandelbrot loop...
    printString("Mandelbrot calculation complete!\n", COLOUR);

    exitTask();
}
