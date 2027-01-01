# 🎹 CadenzaOS

> *An experiment in kernel-level behavioural security: an operating system that learns how you work.*

![CadenzaOS logo](logo_small.png)

[![smoke](https://github.com/GlenMeehan/CadenzaOS/actions/workflows/smoke.yml/badge.svg)](https://github.com/GlenMeehan/CadenzaOS/actions/workflows/smoke.yml)
[![release](https://img.shields.io/github/v/release/GlenMeehan/CadenzaOS)](https://github.com/GlenMeehan/CadenzaOS/releases)
[![licence](https://img.shields.io/github/license/GlenMeehan/CadenzaOS)](LICENSE)
[![Reddit](https://img.shields.io/badge/Reddit-r%2FCadenzaOS-FF4500?logo=reddit&logoColor=white)](https://www.reddit.com/user/Impossible_Cod9831/)

CadenzaOS is a 64-bit operating system built from scratch in Zig 0.17.1, for bare-metal x86-64 hardware. It is not a Unix clone or a teaching exercise in the traditional sense: CadenzaOS is an exploration of what an OS looks like when behavioural intelligence is a first-class kernel concern rather than a bolt-on application layer.

The kernel observes and models user and program behaviour in real time, flags anomalies, and adapts its policy to what "normal" looks like for a given deployment. The long-term goal is an OS where the kernel itself is the first line of defence. Today it observes and flags; it cannot yet contain a misbehaving program (see the status section below).

## 📍 Status and limitations

CadenzaOS is an early research project. Please read this before you try it.

- **QEMU:** boots to the shell. Every push is built from a clean checkout, and CI runs the smoke test in QEMU.
- **Demo video** (recorded in QEMU; the OS also boots on a Dell OptiPlex 3020): https://youtube.com/watch?v=LTsystljoQM
- **Real hardware:** it boots to the shell on one tested machine, a Dell OptiPlex 3020 (legacy BIOS, SATA controller set to ATA/IDE mode in the BIOS). AHCI mode and UEFI are not supported. The Dell's keyboard is a USB keyboard; the kernel ignores the spurious second keyboard interrupt that machine raises. It has not been tested on any other hardware, so treat QEMU as the supported way to run CadenzaOS. See [docs/REAL_HARDWARE.md](docs/REAL_HARDWARE.md) for how to run it on a real machine.
- **Partial memory protection:** programs that opt in run in ring 3 in their own address space, and a fault kills only that program. Other programs still run in ring 0 and can overwrite kernel memory. The behavioural-security features observe and flag, but do not yet contain anything.
- **Small syscall surface:** Programs can exit, print, read the keyboard, yield, read files in the root directory and draw images. There is no process API yet.
- **Floating point:** SSE registers are not saved on interrupts or task switches, so programs that use floating point may compute wrong values.

## ✨ What makes CadenzaOS different

Most operating systems treat security as something you add on top: antivirus software, firewalls, sandboxes. CadenzaOS aims to treat it as something built in from the ground up:

- **The Conductor:** a kernel-level state machine that monitors command velocity, I/O latency, and system rhythm, shifting between Optimal, Discordant, and Critical states in real time.
- **The Composer:** a Markov chain engine that learns your command sequences and uses that model to detect anomalous behaviour. If a sequence of commands looks statistically unusual for this user on this system, the kernel notices.
- **Modern APIC architecture:** interrupt processing through the Local APIC (LAPIC) and I/O APIC, with runtime feature-flag fallbacks to the legacy 8259 PIC.
- **Policy-aware superblock:** the filesystem itself carries a policy mode (ADMIN, DEV, GAMING) that governs how aggressively the Conductor responds to anomalies.
- **Behavioural syscall tracking (planned):** the syscall gateway is the natural point to extend this model from user commands to program behaviour: which syscalls does a program normally make, in what sequence, with what frequency?

This positions CadenzaOS as a research platform and proof of concept for adaptive security at the kernel level, particularly for constrained-use deployments (kiosk systems, industrial terminals, secure workstations) where the set of normal operations is well defined and deviations are meaningful signals.

See [PRINCIPLES.md](PRINCIPLES.md) for the values the project is built on.

## 🚀 Current capabilities

The following work today in QEMU (and, except where noted, on the Dell):

### Boot, APIC and hardware
- Custom two-stage bootloader (`boot.asm` → `stage2.asm`) with E820 memory mapping
- Long mode transition with identity-mapped and higher-half page tables
- Local APIC and I/O APIC interrupt pipeline with 8259 PIC runtime fallback option
- Dedicated interrupt stack (TSS / IST) for timer, keyboard and mouse interrupts
- ATA PIO disk driver (read/write, LBA28), which finds a native-mode IDE controller through PCI and otherwise uses the legacy ports
- PS/2 keyboard and mouse packet drivers with scan code translation and packet parsing
- VGA text mode driver (80×25) and VESA framebuffer driver (32bpp)
- Serial port output (COM1, 38400 baud) mirrored alongside VGA/framebuffer
- Physical frame allocator (`frame_allocator.zig`) and page manager (`page_allocator.zig`) with explicit reserved ranges for all kernel structures

### Filesystem: CodaFS
- Custom extent-based filesystem with persistent superblock, space manager, and directory tree
- Survives reboots: write-through to ATA via RAM disk backing
- Full directory support: nested directories, extent-based file growth
- Commands: `ls`, `cd`, `mkdir`, `touch`, `edit`, `cat`, `stat`, `del`, `mv`, `rename`, `df`

### Shell and terminal
- Predictive ghost-text completion via Markov chain (`composer.dat` persisted in `sys/`)
- Command history navigation
- Velocity entropy monitoring: high-speed command input triggers policy-based responses
- Anomaly detection: statistically unusual command sequences prompt confirmation
- Real-time uptime display (MM:SS) and disk usage reporting via the kernel vitals monitor

### Multitasking and programs
- Preemptive multitasking via APIC / IRQ0 timer with full InterruptContext save/restore
- Dynamic task spawning (`spawn <program> [args...]`) and clean task exit, with the task's memory and scheduler slot reclaimed on exit. A disk program runs in the foreground: the shell waits until it exits, so the program receives the keyboard input.
- External programs: flat binaries built separately, stored in CodaFS, and loaded as tasks at runtime. Each begins with a 16-byte header (magic, version, entry offset, image size) that the kernel validates before running anything
- Command-line arguments: up to 8 arguments / 512 bytes, passed as argc in rdi and argv in rsi
- Syscall interface (`int $0x80`, number in rax):
  - 0: EXIT
  - 1: PRINT_STRING (pointer + length + colour; the whole buffer must lie inside the calling task's own memory, otherwise nothing is printed)
  - 2: GET_SCRATCH_BYTE (persistent cross-spawn scratch page)
  - 3: SET_SCRATCH_BYTE
  - 4: PRINT_CHAR
  - 5: INCREMENT_SCRATCH_BYTE (atomic read-modify-write)
  - 6: READ (buffer pointer + capacity; returns the number of bytes stored in rax, 0 if no key is waiting, or all ones if the buffer is rejected; never blocks)
  - 7: YIELD (give up the rest of the time slice)
  - 8: OPEN_FILE (Opens a file and returns a descriptor for the current task)
  - 9: READ_FILE (Reads bytes from an open file descriptor into a user buffer)
  - 10: CLOSE_FILE (Closes an open file descriptor for the current task)
  - 11: DRAW_IMAGE (Draws a raw 24-bit RGB image buffer onto the framebuffer at the requested position, clipping to screen bounds)  
- Ring 3 programs can only pass addresses in their own image or stack, and read buffers must be on the stack.

## 🛠 Building

### Requirements

See [DEPENDENCIES.md](DEPENDENCIES.md) for the full list, install commands and tested versions. In short:

| Tool | Version | Notes |
|------|---------|-------|
| Zig | 0.17.1 exactly | Other versions will not compile |
| NASM | tested with 2.x and 3.02 | Bootloader and IRQ assembly stubs |
| GNU binutils (as, ld, objcopy, readelf) | tested with 2.42 and 2.46 | Kernel linking |
| QEMU | tested with 10.2.2 | `qemu-system-x86_64` |

Zig 0.17.1 can be downloaded from [ziglang.org/download](https://ziglang.org/download/). Put it on your PATH, or point the build at it with `export ZIG=/path/to/zig`.

### Build and run

```bash
git clone https://github.com/GlenMeehan/CadenzaOS.git
cd CadenzaOS
./build.sh
```

`./build.sh` assembles the bootloader, compiles the kernel and the demo programs, links everything, creates a 14MB disk image, and launches QEMU. You should see the splash screen followed by a `Cadenza />` prompt.

```bash
# Run without rebuilding (preserves filesystem state)
./build.sh run

# Wipe the disk image and start fresh
./build.sh clean && ./build.sh

# Non-interactive build, no QEMU (used by CI and the smoke test)
./build.sh ci
```

When an existing disk image is found, `./build.sh` asks whether to preserve the filesystem. Answer `n` after changing a program, because CodaFS keeps its old copy otherwise.

### Smoke test

```bash
./build.sh ci && ./tests/smoke.sh
```

Boots the image headless in QEMU, types commands into the shell, and checks the results (program arguments, file commands, keyboard input for programs). CI runs the same check on every push.

### Monitor serial output

Serial output (all kernel and shell text) is mirrored to `serial.log`:

```bash
tail -f serial.log
```

### Programs

Programs live in `userland/`, one directory per program (`<name>.zig` plus `linker.ld`). `./build.sh` builds every one, packs them into a single bundle, and stages it on the disk image. The kernel installs each into CodaFS on the first boot of a fresh image. The demo programs are:

- `crash`: tests the ring 3 path with a program that will fail.
- `fractals`: draws a 320×200 Mandelbrot set.
- `hello`: a minimal example.
- `kbecho`: reads the keyboard with the read and yield syscalls.
- `prog1`: prints its arguments and uses the scratch page.
- `readtest`: tests open, read and close from ring 3.


Run one from the shell:

```
spawn prog1 hello world
```

For the program format (header layout, entry point, argument convention) see `src/kernel/binfmt.zig`.

## 🏗 Project structure

```
CadenzaOS/
├── build.sh              build script (./build.sh, ./build.sh ci, ./build.sh run)
├── linker.ld             kernel linker script
├── src/
│   ├── boot/boot.asm     stage 1 bootloader (MBR)
│   ├── stage2/stage2.asm stage 2: E820, VBE, long mode, loads the kernel
│   └── kernel/           the kernel (Zig)
│       ├── drivers/      ata.zig, mouse.zig, serial.zig
│       ├── fs/           CodaFS, block devices, binary loader
│       ├── inputs/       keyboard handling
│       ├── ui/           prompt
│       └── ...           memory, scheduler, shell, syscalls, PCI, APIC and more
├── userland/             demo programs: crash, fractals, hello, kbecho, prog1, readtest 
├── tools/pack.sh         packs the programs into the disk bundle
├── tests/smoke.sh        headless QEMU smoke test used by CI
├── docs/                 LAYOUT.md, REAL_HARDWARE.md, RELEASE_NOTES.md and design notes
└── *.md                  README, ROADMAP, CONTRIBUTING, SECURITY, GOVERNANCE, PRINCIPLES
```

## 🗺 Roadmap

Detailed OS-level planning lives in [ROADMAP.md](ROADMAP.md). The phases below are the overview.

### ✅ Phase 1: Foundation
- Custom BIOS bootloader (two-stage, E820, long mode)
- Physical frame allocator and page management
- ATA PIO disk driver and serial debugging setup

### ✅ Phase 2: Filesystem
- CodaFS custom filesystem with extents and persistence
- Write-through RAM disk backing to ATA
- Full directory tree and file operations

### ✅ Phase 3: Shell and intelligence
- Interactive shell with command history
- The Conductor: behavioural state machine with policy modes
- The Composer: Markov chain prediction with ghost-text completion
- Velocity entropy monitoring and anomaly detection

### ✅ Phase 4: Multitasking and binaries
- Preemptive multitasking via IRQ timer with context switching
- External program loading and execution from CodaFS, with a validated program header
- Command-line arguments for programs
- Syscall interface (`int $0x80`) for kernel services
- Clean task exit and physical frame reclamation

### ✅ Phase 5: Display and modern interrupts
- VESA framebuffer driver (32bpp) with bitmap font renderer
- Migration to Local APIC and I/O APIC for timer, keyboard, and mouse interrupts
- Dedicated interrupt stack via the TSS
- Legacy 8259 PIC fallback support via config flags
- Modular input handling (`inputs/` and `ui/` subsystems)

### 🔄 Phase 6: Interactive UI, mouse driver and real hardware (current)
- Stateful PS/2 mouse driver with screen coordinate clamping
- Mouse-driven text selection, highlighting, and clipboard buffer
- Terminal paste functionality via PS/2 injection
- ✅VESA mode hardware compatibility and rendering performance
- ✅Reach the shell on real hardware (OptiPlex 3020), booting from the internal disk

### 📋 Phase 7: Behavioural security
- Extend modelling from command sequences to per-program syscall patterns
- "Safe mode": anomalous programs suspended pending operator review
- Richer Conductor states and policy responses
- Formal documentation of the behavioural security model

### 🔄 Phase 8: Privilege separation
- ✅Per-task virtual address spaces
- Ring 3 user mode with enforced privilege boundary
- Proper syscall gate (SYSCALL/SYSRET or privilege-checked interrupts)
- Memory protection between tasks

### 🔭 Phase 9: Ecosystem
- Graphical desktop environment leveraging VESA framebuffer and mouse drivers
- Package/binary management for installing programs into CodaFS
- Network stack (minimal, educational)
- Extended syscall suite: file writing, IPC, timer events (file reading and keyboard input already work)

## 🤝 Contributing

CadenzaOS welcomes contributions, at every level of experience. Please read [CONTRIBUTING.md](CONTRIBUTING.md) before submitting a pull request, and note that all contributions require a DCO sign-off (`Signed-off-by:` in every commit, which `git commit -s` adds for you). See [PRINCIPLES.md](PRINCIPLES.md) for the values behind the project, and [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) for how we treat each other.

The project is in bootstrap phase; see [GOVERNANCE.md](GOVERNANCE.md) for the full governance model. All pull requests are reviewed by the project lead before merging.

See [ACCESSIBILITY.md](ACCESSIBILITY.md) for the current accessibility status.

## 📜 Licence

Apache License 2.0. See [LICENSE](LICENSE) for the full text.

## 👤 Author

Glen Meehan, Project Lead · [GitHub profile](https://github.com/GlenMeehan)

Built with Zig · Runs on bare metal · No runtime dependencies

**How this project is built.** The code is written by the maintainer. Claude has drafted some kernel changes (for example the PCI-based ATA driver, the LAPIC timer calibration and the keyboard fix), which the maintainer reviewed, integrated and tested. AI tools are used for documentation drafting, GitHub project management and code review (Claude) and commenting (Copilot). The comments are deliberately thorough so that tools such as DeepWiki can index the code for wiki page generation. Every change is built, smoke-tested, and tested on real hardware by the maintainer. Socials are composed with the support of Gemini.

[![Ask DeepWiki](https://deepwiki.com/badge.svg)](https://deepwiki.com/GlenMeehan/CadenzaOS)
