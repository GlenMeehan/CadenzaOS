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
        \\.short 0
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

    const p: *volatile u8 = @ptrFromInt(0xFFFFFF8000000000);
    _ = p.*;

    exitTask();
}
