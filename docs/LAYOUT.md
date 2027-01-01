# Disk layout and memory map

This describes where things live on the disk image and in memory. Disk numbers come from
`src/kernel/config.zig` and `build.sh`, which are the single sources of truth. If this
document and those files ever disagree, the code wins, so please fix the document.

Kernel addresses change with every build. Get the current ones with
`nm -S build/kernel.elf` and `readelf -lW build/kernel.elf`.

<!-- TODO: items marked TODO below are not yet verified against the code. -->

## Disk image

`./build.sh` creates a 14 MiB image: 28,672 sectors of 512 bytes (`DISK_SECTOR_COUNT`).
Sector numbers here are **absolute** (from the start of the image).


| Sectors         | Size                     | Contents                              | Defined in                          |
|-----------------|--------------------------|---------------------------------------|-------------------------------------|
| 0               | 1 sector                 | Stage 1 boot sector (`boot.bin`)      | `build.sh`                          |
| 1 to 15         | 3 sectors used today     | Stage 2 (`stage2.bin`)                | `build.sh`, limited by `KERNEL_LBA` |
| 16 to 8191      | up to 8,176 sectors      | Kernel image (`kernel.bin`)           | `KERNEL_LBA` in `build.sh`          |
| 8192 to 8447    | 256 sectors              | Raw app staging area (program bundle) | `APP_LBA_START`, `APP_MAX_SECTORS`  |
| 12288 to 28671  | 16,384 sectors (8 MiB)   | CodaFS partition                      | `PARTITION_START_LBA`               |

The kernel is about 3,790 sectors today, so it has more than twice the room it needs.
Sectors 8448 to 12287 are unused.

Rules that keep the regions apart:

- `build.sh` stops the build if the kernel runs past `APP_LBA_START`.
- `config.zig` fails to compile if `APP_LBA_START + APP_MAX_SECTORS` passes `PARTITION_START_LBA`.
- Nothing checks that stage 2 fits in sectors 1 to 15. It uses 3 today, so there is plenty

  of room, but a guard like the kernel one would be cheap.

### The app staging area

`build.sh` builds every program under `userland/` and packs them into one bundle
(`tools/pack.sh`, format in `src/kernel/bundlefmt.zig`), written raw at `APP_LBA_START`.
Sector 0 of the bundle holds a header and a table of up to 12 programs; each program follows
on its own sector boundary.

On boot, `installEmbeddedApps` copies every program that is not already in CodaFS into the
root directory under its bundle name. Existing files are not overwritten, so answer **n** to
the "Preserve filesystem?" prompt to refresh a program you changed.

### Inside the CodaFS partition

Block numbers here are **relative to the start of the partition**. The absolute sector is

`PARTITION_START_LBA + block`. These values come from `CodaFs.mkfs` and `config.zig`.

| Block      | Contents                                                                                       |
|------------|------------------------------------------------------------------------------------------------|
| 0          | Superblock (`SB_LBA = 0`)                                                                      |
| 1 to 16    | Space-manager region (`sm_start_block = SB_LBA + 1`, `sm_block_count = 16`). Block 1 holds the header; the packed free-extent list starts at block 2 |
| 17 to 20   | Root directory (4 blocks, the first allocation after `mkfs`)                                   |
| 21 onwards | File data and metadata, handed out first-fit by the space manager                              |

The filesystem runs through a RAM disk (see below) with write-through to the ATA disk.
The RAM disk's block count is its buffer size divided by the block size (`ramdisk.zig`), so
with `RAMDISK_SIZE` at 4 MiB the filesystem has **8,192 blocks (4 MiB)**. Block `N` is written
to absolute sector `PARTITION_START_LBA + N`. The upper half of the partition (sectors 20480
to 28671) is therefore not used by the filesystem today. Using all of it would need a larger
`RAMDISK_SIZE` (8 MiB) and a mapping that covers it.


## Memory

All kernel code and data are mapped in the higher half. The kernel image is loaded at
physical `0x100000` and mapped at `0xFFFFFF8000100000`, so for these regions
virtual = physical + `KERNEL_OFFSET` (`memory.physToVirt`; the offset is `0xFFFFFF8000000000`).

| Physical               | Virtual              | Size                        | Contents                                                                 |
|------------------------|----------------------|-----------------------------|--------------------------------------------------------------------------|
| `0x500`                |                      | 72 bytes                    | GDT: null, 32-bit code, 32-bit data, 64-bit code (0x18), 64-bit data (0x20), TSS (0x28, 16 bytes), user data (0x38), user code (0x40) |
| `0x1000`               |                      | 64 KiB (`PAGE_TABLE_BYTES`) | Early page tables (CR3 is `0x1000` in QEMU) <!-- TODO: confirm the exact range --> |
| `0x20000` to `0x29000` |                      | 36 KiB                      | TSS at `0x20000`, then the IST1 interrupt stack (top at `0x29000`). Reserved from the frame allocator with `markUsedRange` |
| `0x100000`             | `0xFFFFFF8000100000` | kernel image                | `.text`, `.rodata`, `.data`: first `LOAD` segment, mapped read-write-execute |
| after the kernel image |                      | see below                   | `.bss`: the second `LOAD` segment                                        |
| `0x2000000`            | `0xFFFFFF8002000000` | 4 MiB                       | RAM disk (`RAMDISK_VIRT_ADDR`, `RAMDISK_SIZE`)                           |

The early page tables map the first 64 MiB twice, with 2 MiB pages and no user bit: once at

virtual 0 (PML4 entry 0) and once in the higher half (PML4 entry 511). The GDT, TSS, IST1
stack and boot info are reached through the low mapping.

### What is in `.bss`

Zero-initialised and not stored in the kernel image. The main items in `kernel.zig`:

| Symbol            | Size    | Purpose                                                              |
|-------------------|---------|----------------------------------------------------------------------|
| `heap_buffer`     | 10 MiB  | Backing store for the kernel allocator (`fba`, a `FixedBufferAllocator`) |
| `kmain_stack`     | 16 KiB  | Permanent boot stack                                                 |
| `shell_stack_buf` | 64 KiB  | Stack the shell runs on after the stack switch                       |
| `ring0_stack`     | 64 KiB  | Kernel stack the CPU switches to on a trap from ring 3 (`rsp0` in the TSS) |
| `fs_global`       |         | The mounted filesystem                                               |

The kernel allocator is a fixed-buffer allocator: it can only hand out and free from

`heap_buffer`, and freeing a pointer from anywhere else trips an assertion.

### Physical frames

Physical pages (4 KiB) are handed out by a bitmap allocator (`frame_allocator.zig`, `bitmap.bitmap_storage`).
Task stacks, program images, user stacks and page tables come from here.
`bitmap.freeFrameCount()` reports the number of free frames and is meant for leak checks.

Reserved from the allocator at startup (`kernel.zig`, using `markUsedRange`):

- the kernel image
- the stack that stage 2 hands over (`STACK_SIZE`, `0x40000` bytes = 256 KiB, ending at `info.stack_top`)
- the heap (`heap_buffer`, 10 MiB)
- the E820 memory-map table
- the RAM disk
- the shell stack

- `0x7000` to `0x8000` (4 KiB)
- `0x20000` to `0x29000` (the TSS and IST1 stack)

<!-- TODO: say what lives at 0x7000, what the two range-based reservations near kernel.zig:620 cover, whether the GDT (0x500) and early page tables (0x1000) are reserved, and how much RAM the 32 KiB bitmap covers -->

## Ring 3 programs

A program whose header sets `FLAG_USER_MODE` (flags bit 0, `binfmt.zig`) runs in ring 3 in
its own address space. Programs without the flag still run in ring 0.

Syscalls accept addresses from a ring 3 task only inside its program image or
user stack (`resolveUserRange`). Buffers the kernel writes into (keyboard and
file reads) must be on the user stack. Programs have no writable globals or
`.bss`.

SSE registers are not saved on interrupts or task switches.

Each ring 3 task has its own PML4 (`address_space.createAddressSpace`):

- PML4 entry 511 is copied from the kernel's, so the kernel stays mapped (supervisor only).
- PML4 entry 0 points at a private PDPT. Its entry 0 is copied from the kernel's, so the GDT,
  TSS and IST1 stack stay reachable. The program and its stack live under entry 1.


| Virtual address | Contents                                                      |
|-----------------|---------------------------------------------------------------|
| `0x40000000`    | `USER_BASE`: program image, read-only, user-accessible        |
| `0x40800000`    | `USER_STACK_BASE`: user stack, 4 pages, writable, user-accessible |
| `0x40804000`    | `USER_STACK_TOP`: initial user RSP                            |

User programs are linked at `USER_BASE` (`linker.ld`). The link address must match
`address_space.USER_BASE`; nothing enforces that.

The scheduler loads the next task's PML4 into CR3 when it switches (`switchAddressSpace`),
using the kernel PML4 for tasks without a private one. The dead-task cleanup frees the user
stack and the page tables (`destroyAddressSpace`); the program image is freed through
`code_mem`.

A fault in ring 3 (saved CS with the low two bits set) logs a `USER FAULT` line to serial,
marks the task dead and switches to the next one. A fault in ring 0 shows the red screen

and halts.

## Stacks

| Stack                         | Size                            | Where it lives                                            |
|-------------------------------|---------------------------------|-----------------------------------------------------------|
| Stage 2 stack (`STACK_SIZE`)  | 256 KiB                         | Reserved from the frame allocator, ends at `info.stack_top` |
| Boot stack (`kmain_stack`)    | 16 KiB                          | `.bss`                                                    |
| Shell (`shell_stack_buf`)     | 64 KiB                          | kernel image, zero-initialised                            |
| Task kernel stack (`stack_mem`) | 32 KiB (`TASK_STACK_PAGES = 8`) | Frame allocator, one per spawned program                  |
| User stack                    | 16 KiB (4 pages)                | Frame allocator, mapped at `USER_STACK_BASE`              |
| `ring0_stack`                 | 64 KiB                          | `.bss`, used for traps from ring 3                        |
| IST1 interrupt stack          | 32 KiB                          | Physical `0x20000` region                                 |

**Layout of a task's kernel stack** (`stack_mem`, high addresses at the top):


```
 top of stack_mem
 +--------------------------------+
 | InterruptContext save area     |   reserved: preempt_handler copies the interrupted
 |                                |   context here on every context switch
 +--------------------------------+
 | argument strings               |
 | argv[0..argc], NULL            |
 | synthetic return-address slot  |   <- initial RSP (8 mod 16, per the SysV ABI)
 +--------------------------------+
 | task stack grows down from here|
```

The save area at the top must stay reserved and must match the destination `preempt_handler`
uses. Putting anything else there corrupts a running task on its first preemption.


For a ring 3 task, `stack_mem` holds only the save area. It is never mapped into the user
address space, so the program cannot change its own saved CS, RIP or RSP.

The shell stack was once 16 KiB, which sat directly above the kernel allocator object in memory
and overflowed into it. The size and the zero-initialised placement are deliberate.

There are no guard pages, so a stack overflow silently corrupts whatever is
below. Keep large syscall handlers in their own `noinline` functions:
`syscall_handler` once needed 36 KiB and overwrote program memory.

## Interrupts

| Vector   | Source                               | Stack                                  |
|----------|--------------------------------------|----------------------------------------|
| 32       | IRQ0, timer (also drives preemption) | IST1                                   |
| 33       | IRQ1, keyboard                       | IST1                                   |
| 44       | IRQ12, mouse                         | IST1                                   |
| `0x80`   | Syscall (`int $0x80`), DPL 3         | `rsp0` (`ring0_stack`) from ring 3     |
| 0 to 8, 13, 14 | CPU exceptions with a handler  | `rsp0` (`ring0_stack`) from ring 3     |


Exception and syscall gates use the 64-bit kernel code selector `0x18`. Only the syscall
gate allows DPL 3. Other vectors have no gate and escalate to a general protection fault.

The three IRQs share one IST1 stack, so the timer handler copies the interrupted context
out of it into the outgoing task's own stack before returning.
<!-- TODO: confirm the vector numbers against idt.zig and irq_stubs.asm -->
