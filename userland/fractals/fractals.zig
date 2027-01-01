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
//  MANDELBROT & PALETTE HELPERS
// -----------------------------------------------------------------------------

const IMG_W: usize = 320;
const IMG_H: usize = 200;
const MAX_ITER: u32 = 64;
const ORIGIN_X: u64 = 100;
const ORIGIN_Y: u64 = 100;

const Palette = enum {
    default,
    ember,
    ocean,
    emerald,
};

//const ACTIVE_PALETTE: Palette = .ocean;
const ACTIVE_PALETTE: Palette = .ember;
//const ACTIVE_PALETTE: Palette = .emerald;
//const ACTIVE_PALETTE: Palette = .default;

fn mandelbrotIter(cr: f64, ci: f64) u32 {
    var zr: f64 = 0.0;
    var zi: f64 = 0.0;
    var iter: u32 = 0;

    while (iter < MAX_ITER) : (iter += 1) {
        const zr2 = zr * zr;
        const zi2 = zi * zi;
        if (zr2 + zi2 > 4.0) break;

        zi = 2.0 * zr * zi + ci;
        zr = zr2 - zi2 + cr;
    }

    return iter;
}

fn iterToRgb(iter: u32, palette: Palette) [3]u8 {
    if (iter >= MAX_ITER) {
        return .{ 0, 0, 0 };
    }

    const t: f64 = @as(f64, @floatFromInt(iter)) / @as(f64, @floatFromInt(MAX_ITER));

    return switch (palette) {
        .default => .{
            @intFromFloat(@min(255.0, 9.0 * (1.0 - t) * t * t * t * 255.0)),
            @intFromFloat(@min(255.0, 15.0 * (1.0 - t) * (1.0 - t) * t * t * 255.0)),
            @intFromFloat(@min(255.0, 8.5 * (1.0 - t) * (1.0 - t) * (1.0 - t) * t * 255.0)),
        },
        .ember => .{
            @intFromFloat(@min(255.0, (0.35 + 0.65 * t) * 255.0)),
            @intFromFloat(@min(255.0, t * t * 180.0)),
            @intFromFloat(@min(255.0, t * t * t * 90.0)),
        },
        .ocean => .{
            @intFromFloat(@min(255.0, t * t * 80.0)),
            @intFromFloat(@min(255.0, (0.2 + 0.8 * t) * 190.0)),
            @intFromFloat(@min(255.0, (0.4 + 0.6 * t) * 255.0)),
        },
        .emerald => .{
            @intFromFloat(@min(255.0, t * t * 90.0)),
            @intFromFloat(@min(255.0, (0.3 + 0.7 * t) * 240.0)),
            @intFromFloat(@min(255.0, t * 140.0)),
        },
    };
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

    var row_buf: [IMG_W * 3]u8 = undefined;

    const min_re: f64 = -2.2;
    const max_re: f64 = 1.0;
    const min_im: f64 = -1.1;
    const max_im: f64 = 1.1;

    var py: usize = 0;
    while (py < IMG_H) : (py += 1) {
        const fy: f64 = @as(f64, @floatFromInt(py)) / @as(f64, @floatFromInt(IMG_H - 1));
        const ci: f64 = min_im + fy * (max_im - min_im);

        var px: usize = 0;
        while (px < IMG_W) : (px += 1) {
            const fx: f64 = @as(f64, @floatFromInt(px)) / @as(f64, @floatFromInt(IMG_W - 1));
            const cr: f64 = min_re + fx * (max_re - min_re);

            const rgb = iterToRgb(mandelbrotIter(cr, ci), ACTIVE_PALETTE);
            row_buf[px * 3 + 0] = rgb[0];
            row_buf[px * 3 + 1] = rgb[1];
            row_buf[px * 3 + 2] = rgb[2];
        }

        const rc = drawImage(
            ORIGIN_X,
            ORIGIN_Y + @as(u64, py),
            @as(u64, IMG_W),
            1,
            row_buf[0..],
        );
        if (rc != 0) {
            printString("drawImage row rejected\n", COLOUR);
            break;
        }
    }

    printString("Mandelbrot calculation complete!\n", COLOUR);

    exitTask();
}
