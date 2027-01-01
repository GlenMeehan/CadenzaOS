// src/kernel/scheduler.zig
//
// Cooperative and preemptive task scheduling support.
//
// Responsibilities:
//   • Track runnable and suspended tasks
//   • Maintain task execution contexts
//   • Perform task switching
//   • Manage scheduler timing state
//   • Allocate per-task execution stacks
//
const std = @import("std");
const config = @import("config.zig");
const bm = @import("bitmap.zig");
const memory = @import("memory.zig");
const vga = @import("vga.zig");
const conv = @import("convert.zig");
const serial = @import("drivers/serial.zig");
const keyboard = @import("inputs/keyboard.zig");
const address_space = @import("address_space.zig");
const fs_access = @import("fs_access.zig");
const fb = @import("framebuffer.zig");

/// Physical scratch page used by the binary loader and task-launch
/// infrastructure.
const SCRATCH_PAGE_PHYS: usize = 0x7000;

/// Number of pages reserved for each task stack.
///
/// 8 pages = 32 KiB.
const TASK_STACK_PAGES: usize = 8;

/// Maximum number of command-line arguments passed to a task.
pub const MAX_ARGS: usize = 8;

/// Maximum combined argument storage size, including NUL terminators.
pub const MAX_ARG_BYTES: usize = 512;

/// Buffer for syscall 9 - READ
var read_scratch: [4096]u8 = undefined;

/// Scheduler-visible task states.
pub const TaskState = enum {
    /// Ready to run and eligible for scheduling.
    Ready,

    /// Currently executing on the processor.
    Running,

    /// Temporarily blocked until a wake condition is satisfied.
    Suspended,

    /// Task has terminated and may be cleaned up.
    Dead,
};

/// Register layout preserved during a cooperative context switch.
///
/// The stack is arranged to match the expectations of the low-level
/// task-switch assembly routine.
pub const TaskContext = packed struct {
    r15: u64,
    r14: u64,
    r13: u64,
    r12: u64,
    r11: u64,
    r10: u64,
    r9: u64,
    r8: u64,
    rbp: u64,
    rdi: u64,
    rsi: u64,
    rdx: u64,
    rcx: u64,
    rbx: u64,
    rax: u64,
    rip: u64,
};

/// Complete processor state captured during an interrupt-driven
/// context switch.
///
/// Layout must match the combined state created by:
///   • The software interrupt entry stub
///   • The CPU-generated interrupt frame
///   • The iretq return path
pub const InterruptContext = packed struct {

    // Registers saved explicitly by the interrupt-entry assembly.
    //
    // Fields are ordered according to their final memory layout,
    // not their push order within the assembly handler.
    rax: u64,
    rbx: u64,
    rcx: u64,
    rdx: u64,
    rsi: u64,
    rdi: u64,
    rbp: u64,
    r8: u64,
    r9: u64,
    r10: u64,
    r11: u64,
    r12: u64,
    r13: u64,
    r14: u64,
    r15: u64,

    // Hardware interrupt frame pushed automatically by the CPU.
    rip: u64,
    cs: u64,
    rflags: u64,
    rsp: u64,
    ss: u64,
};

/// One open file in a task's descriptor table.
pub const OpenFile = struct {
    in_use: bool = false,
    meta_lba: u64 = 0, // where the file's metadata lives
    size: u64 = 0, // file size in bytes
    offset: u64 = 0, // current read position
};

pub const MAX_FDS: usize = 4;

/// Scheduler-owned task record.
pub const Task = struct {
    /// Unique task identifier.
    id: usize,

    /// Saved stack pointer used during task restoration.
    stack_ptr: usize,

    /// Current scheduler state.
    state: TaskState,

    /// Tick value at which a suspended task becomes runnable.
    wake_tick: u64 = 0,

    /// Backing memory for the task stack.
    stack_mem: ?[]u8 = null,

    /// Backing memory for dynamically loaded task code.
    code_mem: ?[]u8 = null,

    /// Physical location of the loaded executable image.
    code_phys: usize = 0,

    /// Physical address of this task's PML4 (0 = uses the kernel's tables).
    pml4_phys: usize = 0,

    /// Physical start and frame count of the user stack (0 = none).
    user_stack_phys: usize = 0,
    user_stack_frames: usize = 0,
};

/// Resolve a task-supplied address range into a kernel-virtual slice.
///
/// The whole range [addr, addr + len) must lie inside memory owned by
/// the task, otherwise null is returned. `len` must be non-zero; callers
/// handle the empty case themselves.
///
/// Accepted forms, checked in this order:
///   1. Physical address inside the loaded code image
///   2. Higher-half virtual address inside the loaded code image
///   3. Address inside the program's user mapping (USER_BASE + offset)
///   4. Bare offset into the loaded code image (programs are linked at 0)
///   5. Higher-half virtual address inside the task stack, below the
///      reserved interrupt-context save area
///
/// Tasks with no loaded code image are kernel-created tasks. They keep
/// the legacy behaviour (address treated as physical) because they are
/// trusted and their pointers are not described by a code region.
/// TODO: tighten this once kernel tasks stop using syscalls.
pub fn resolveUserRange(task: *const Task, addr: usize, len: usize) ?[]u8 {
    if (len == 0) return null;
    if (resolveUserStack(task, addr, len)) |b| return b;

    // Reject ranges that wrap around the address space.
    const end = std.math.add(usize, addr, len) catch return null;

    // Ring 3 tasks may only name their user mappings.
    // The user stack was already checked above.
    if (task.pml4_phys != 0) {
        const code = task.code_mem orelse return null;
        const user_end = std.math.add(usize, address_space.USER_BASE, code.len) catch return null;
        if (addr < address_space.USER_BASE or end > user_end) return null;
        const off = addr - address_space.USER_BASE;
        return code.ptr[off .. off + len];
    }

    if (task.code_mem) |code| {
        if (task.code_phys != 0) {
            if (addr >= task.code_phys and end <= task.code_phys + code.len) {
                const off = addr - task.code_phys;
                return code.ptr[off .. off + len];
            }
        }

        const virt_base = @intFromPtr(code.ptr);

        if (addr >= virt_base and end <= virt_base + code.len) {
            const off = addr - virt_base;
            return code.ptr[off .. off + len];
        }

        const user_end = std.math.add(usize, address_space.USER_BASE, code.len) catch return null;
        if (addr >= address_space.USER_BASE and end <= user_end) {
            const off = addr - address_space.USER_BASE;
            return code.ptr[off .. off + len];
        }

        if (end <= code.len) {
            return code.ptr[addr..end];
        }
    }

    if (task.stack_mem) |stack| {
        const base = @intFromPtr(stack.ptr);
        const save_area =
            (base + stack.len - @sizeOf(InterruptContext)) & ~@as(usize, 15);

        if (addr >= base and end <= save_area) {
            const off = addr - base;
            return stack.ptr[off .. off + len];
        }
    }

    if (task.code_mem == null) {
        const virt = memory.physToVirt(addr);
        return @as([*]u8, @ptrFromInt(virt))[0..len];
    }

    return null;
}

/// The kernel's view of a range on the ring 3 user stack, or null.
fn resolveUserStack(task: *const Task, addr: usize, len: usize) ?[]u8 {
    if (task.user_stack_frames == 0) return null;

    const end = std.math.add(usize, addr, len) catch return null;
    const base = address_space.USER_STACK_BASE;
    if (addr < base or end > base + task.user_stack_frames * 4096) return null;

    const virt = memory.physToVirt(task.user_stack_phys + (addr - base));
    return @as([*]u8, @ptrFromInt(virt))[0..len];
}

/// Like resolveUserRange, but only returns memory the task may write to.
/// For ring 3 tasks that is currently just the user stack.
fn resolveUserWritable(task: *const Task, addr: usize, len: usize) ?[]u8 {
    if (len == 0) return null;
    if (task.pml4_phys == 0) return resolveUserRange(task, addr, len);
    return resolveUserStack(task, addr, len);
}

pub const Scheduler = struct {
    /// Scheduler task table.
    tasks: [config.scheduler.max_tasks]?Task,

    /// Index of the currently running task.
    current_task_idx: usize,

    /// Enables timer-driven task preemption.
    yield_enabled: bool,

    /// Global scheduler tick counter.
    ticks: u64 = 0,

    /// Allocator used for scheduler-owned resources.
    allocator: ?std.mem.Allocator = null,

    extern fn switch_tasks(old_stack: *usize, new_stack: usize) callconv(.c) void;

    /// Create an empty scheduler instance.
    ///
    /// No tasks are created automatically; task slots begin in an
    /// unused state and must be populated explicitly.
    pub fn init(allocator: std.mem.Allocator) Scheduler {
        return Scheduler{
            .tasks = @splat(null),
            .current_task_idx = 0,
            .yield_enabled = false,
            .allocator = allocator,
        };
    }

    /// Register the currently executing thread as a scheduler-managed
    /// task.
    ///
    /// This is primarily used during early boot to transition the
    /// initial kernel execution context into the scheduler's task
    /// model without performing an immediate context switch.
    pub fn registerCurrentThreadAsTask(self: *Scheduler, slot: usize, id: usize) void {
        const phys_addr =
            bm.allocContiguous(TASK_STACK_PAGES) orelse @panic("OutOfMemory allocating shell stack");

        const virt_addr = memory.physToVirt(phys_addr);

        const stack_buf =
            @as([*]u8, @ptrFromInt(virt_addr))[0 .. bm.PAGE_SIZE * TASK_STACK_PAGES];

        @memset(stack_buf, 0);

        self.tasks[slot] = Task{
            .id = id,

            // The initial stack pointer is captured when the task is
            // first preempted or explicitly switched.
            .stack_ptr = 0,

            .state = .Running,
            .wake_tick = 0,
            .stack_mem = stack_buf,
            .code_mem = null,
            .code_phys = 0,
        };
        clearFds(slot);
    }

    /// Create and register a new scheduler-managed task.
    ///
    /// A dedicated stack is allocated, an initial interrupt context is
    /// constructed, optional command-line arguments are copied onto the
    /// stack, and the task is inserted into the scheduler.
    ///
    /// Returns the assigned task-slot index on success.
    pub fn registerDynamicTask(
        self: *Scheduler,
        entry_point: *const fn () callconv(.c) void,
        code_mem: ?[]u8,
        code_phys: usize,
        args: []const []const u8,
    ) !usize {

        // Validate argument limits before allocating any resources.
        if (args.len > MAX_ARGS) return error.TooManyArgs;

        var arg_bytes: usize = 0;
        for (args) |a| arg_bytes += a.len + 1;

        if (arg_bytes > MAX_ARG_BYTES) return error.ArgsTooLong;

        // Locate the first unused task slot.
        var slot: ?usize = null;

        for (0..self.tasks.len) |i| {
            if (self.tasks[i] == null) {
                slot = i;
                break;
            }
        }

        if (slot == null) return error.NoTaskSlotsAvailable;

        // Assign a unique task identifier.
        const id = self.nextId();

        // Allocate a dedicated task stack from contiguous physical
        // memory to avoid heap fragmentation.
        const phys_addr =
            bm.allocContiguous(TASK_STACK_PAGES) orelse return error.OutOfMemory;

        const virt_addr = memory.physToVirt(phys_addr);

        const stack_buf =
            @as([*]u8, @ptrFromInt(virt_addr))[0 .. bm.PAGE_SIZE * TASK_STACK_PAGES];

        // Clear any data left behind by previous users of the memory.
        @memset(stack_buf, 0);

        // ---------------------------------------------------------------------
        //  INITIAL STACK LAYOUT
        // ---------------------------------------------------------------------
        //
        // High addresses
        //
        //   [InterruptContext save area]
        //   [Argument strings]
        //   [argv array]
        //   [Synthetic return-address slot]
        //       ^
        //       Initial RSP
        //
        // Low addresses
        //
        // The interrupt save area must remain reserved because every
        // preemptive context switch stores processor state there.
        //

        const stack_top = @intFromPtr(stack_buf.ptr) + stack_buf.len;

        // Reserved interrupt-context save area.
        //
        // Must remain consistent with the destination used by the
        // preemption handler.
        const save_area =
            (stack_top - @sizeOf(InterruptContext)) & ~@as(usize, 15);

        var cursor: usize = save_area;

        var str_addrs: [MAX_ARGS]usize = undefined;

        // Copy argument strings onto the task stack in reverse order
        // so their final addresses remain stable.
        var k: usize = args.len;

        while (k > 0) {
            k -= 1;

            const a = args[k];

            cursor -= a.len + 1;

            const dst = @as([*]u8, @ptrFromInt(cursor));

            @memcpy(dst[0..a.len], a);
            dst[a.len] = 0;

            str_addrs[k] = cursor;
        }

        // Construct the argv pointer array.
        cursor &= ~@as(usize, 15);

        cursor -= (args.len + 1) * @sizeOf(usize);
        cursor &= ~@as(usize, 15);

        const argv_addr = cursor;

        const argv = @as([*]usize, @ptrFromInt(argv_addr));

        for (0..args.len) |j| {
            argv[j] = str_addrs[j];
        }

        argv[args.len] = 0;

        // System V AMD64 ABI:
        //
        // Function entry expects RSP ≡ 8 (mod 16), matching the state
        // that would exist after a normal CALL instruction pushes a
        // return address.
        const entry_rsp = argv_addr - 8;

        // The initial saved context occupies the reserved interrupt
        // save area at the top of the stack.
        const initial_sp = save_area;

        const context_ptr = @as(*InterruptContext, @ptrFromInt(initial_sp));

        const info = @typeInfo(InterruptContext).@"struct";
        inline for (info.field_names) |name| {
            @field(context_ptr, name) = 0;
        }

        // Construct the machine state that will be restored when the
        // task executes for the first time.
        context_ptr.rip = @intFromPtr(entry_point);
        context_ptr.cs = 0x18; // Kernel code segment
        context_ptr.rflags = 0x202; // Interrupts enabled
        context_ptr.rsp = entry_rsp;
        context_ptr.ss = 0x10; // Kernel data segment

        // Pass argc/argv using the standard x86_64 System V calling
        // convention.
        context_ptr.rdi = args.len; // argc
        context_ptr.rsi = argv_addr; // argv

        // Register the task with the scheduler.
        self.tasks[slot.?] = Task{
            .id = id,
            .stack_ptr = initial_sp,
            .state = .Ready,
            .wake_tick = 0,
            .stack_mem = stack_buf,
            .code_mem = code_mem,
            .code_phys = code_phys,
        };
        clearFds(slot.?);
        return slot.?;
    }

    /// Create a task that will run in ring 3 in its own address space.
    ///
    /// The caller creates the address space (createAddressSpace), maps the
    /// program (mapUserImage) and the user stack (mapUserStack) first, and
    /// passes the results in.
    ///
    /// Ownership: the caller owns pml4_phys and the user stack frames. If this
    /// function returns an error, the caller must free them
    /// (destroyAddressSpace and bm.freeContiguous). On success they belong to
    /// the task and are freed when it dies.
    ///
    /// code_mem must be the virtual (higher-half) slice of the program frames,
    /// not a physical address.
    ///
    /// stack_mem is the kernel-side save area for this task. It is not mapped
    /// into the user address space and must never get PAGE_USER.
    ///
    /// argv is not supported yet: rdi and rsi are 0 when the program starts.
    pub fn registerUserTask(
        self: *Scheduler,
        code_mem: []u8,
        code_phys: usize,
        entry_offset: usize,
        pml4_phys: usize,
        user_stack_phys: usize,
        user_stack_frames: usize,
    ) !usize {
        // 1. Locate the first unused task slot.
        var slot: ?usize = null;

        for (0..self.tasks.len) |i| {
            if (self.tasks[i] == null) {
                slot = i;
                break;
            }
        }

        if (slot == null) return error.NoTaskSlotsAvailable;

        const id = self.nextId();

        // 2. Allocate and zero a kernel-side stack_mem.
        const phys_addr =
            bm.allocContiguous(TASK_STACK_PAGES) orelse return error.OutOfMemory;
        errdefer bm.freeContiguous(phys_addr, TASK_STACK_PAGES);

        const virt_addr = memory.physToVirt(phys_addr);

        const stack_buf =
            @as([*]u8, @ptrFromInt(virt_addr))[0 .. bm.PAGE_SIZE * TASK_STACK_PAGES];

        @memset(stack_buf, 0);

        // 3. Build the initial InterruptContext frame at the save area.
        const stack_top = @intFromPtr(stack_buf.ptr) + stack_buf.len;
        const save_area =
            (stack_top - @sizeOf(InterruptContext)) & ~@as(usize, 15);
        const initial_sp = save_area;

        const context_ptr = @as(*InterruptContext, @ptrFromInt(initial_sp));

        const info = @typeInfo(InterruptContext).@"struct";
        inline for (info.field_names) |name| {
            @field(context_ptr, name) = 0;
        }

        // User code is mapped at address_space.USER_BASE + entry_offset,
        // and user stack grows down from address_space.USER_STACK_TOP.
        context_ptr.rip = address_space.USER_BASE + entry_offset;
        context_ptr.cs = address_space.USER_CS; // user code, DPL 3
        context_ptr.rflags = 0x202; // Interrupts enabled (IF=1)
        context_ptr.rsp = address_space.USER_STACK_TOP;
        context_ptr.ss = address_space.USER_SS; // user data, DPL 3

        // 4. Register the Task with the new user address space and stack fields.
        self.tasks[slot.?] = Task{
            .id = id,
            .stack_ptr = initial_sp,
            .state = .Ready,
            .wake_tick = 0,
            .stack_mem = stack_buf,
            .code_mem = code_mem,
            .code_phys = code_phys,
            .pml4_phys = pml4_phys,
            .user_stack_phys = user_stack_phys,
            .user_stack_frames = user_stack_frames,
        };
        clearFds(slot.?);
        return slot.?;
    }

    /// Generate the next scheduler task identifier.
    ///
    /// IDs are assigned monotonically and are never reused. Gaps may
    /// appear when tasks terminate, which is acceptable for the current
    /// scheduler design.
    pub fn nextId(self: *Scheduler) usize {
        var max_id: usize = 0;

        for (self.tasks) |maybe_task| {
            if (maybe_task) |t| {
                if (t.id > max_id) max_id = t.id;
            }
        }

        return max_id + 1;
    }

    /// Locate a task by its unique identifier.
    ///
    /// Returns a pointer to the task record, or null if no matching
    /// task exists.
    pub fn findTaskById(self: *Scheduler, id: usize) ?*Task {
        for (&self.tasks) |*maybe_task| {
            if (maybe_task.*) |*t| {
                if (t.id == id) return t;
            }
        }

        return null;
    }

    /// Report whether the task with the given id still exists and has
    /// not terminated.
    ///
    /// Dead tasks count as not alive even before the cleanup pass in
    /// preempt_handler has released their slot.
    pub fn isAlive(self: *Scheduler, id: usize) bool {
        if (self.findTaskById(id)) |t| {
            return t.state != .Dead;
        }

        return false;
    }

    /// Select the next task to execute.
    ///
    /// The scheduler uses a simple round-robin policy, cycling through
    /// task slots and selecting the next runnable task.
    ///
    /// Suspended tasks whose wake time has expired are automatically
    /// returned to the Ready state before task selection occurs.
    pub fn pickNextTask(self: *Scheduler) usize {

        // Wake any sleeping tasks whose timeout has elapsed.
        for (&self.tasks) |*maybe_task| {
            if (maybe_task.*) |*t| {
                if (t.state == .Suspended and self.ticks >= t.wake_tick) {
                    t.state = .Ready;
                }
            }
        }

        // Search for the next runnable task using round-robin ordering.
        //
        // Both Ready and Running tasks are considered runnable.
        var next_idx = (self.current_task_idx + 1) % self.tasks.len;

        while (next_idx != self.current_task_idx) {
            if (self.tasks[next_idx]) |t| {
                if (t.state == .Ready or t.state == .Running) {
                    return next_idx;
                }
            }

            next_idx = (next_idx + 1) % self.tasks.len;
        }

        // Continue running the current task if it remains runnable.
        if (self.tasks[self.current_task_idx]) |curr| {
            if (curr.state == .Running or curr.state == .Ready) {
                return self.current_task_idx;
            }
        }

        // Final fallback: return to Task 0.
        return 0;
    }

    /// Timer-preemption entry point invoked by the IRQ0 assembly stub.
    ///
    /// Receives the interrupted task context, performs scheduling
    /// decisions, saves the outgoing context, and returns the stack
    /// pointer of the task that should execute next.
    pub export fn preempt_handler(interrupted_stack_ptr: usize) usize {

        // Scheduler preemption can be temporarily disabled during
        // critical boot and system-initialisation phases.
        if (!manager.yield_enabled) return interrupted_stack_ptr;

        // ---------------------------------------------------------------------
        //  TASK CLEANUP
        // ---------------------------------------------------------------------
        //
        // Reclaim resources owned by tasks that have terminated since
        // the previous scheduling cycle.
        //

        for (0..manager.tasks.len) |i| {
            if (manager.tasks[i]) |t| {
                if (t.state == .Dead) {
                    clearFds(i);
                    if (t.stack_mem) |mem_slice| {
                        const phys =
                            memory.virtToPhys(@intFromPtr(mem_slice.ptr));

                        bm.freeContiguous(
                            phys,
                            mem_slice.len / bm.PAGE_SIZE,
                        );
                    }

                    if (t.code_mem) |code_slice| {
                        const phys =
                            memory.virtToPhys(@intFromPtr(code_slice.ptr));

                        const frame_count =
                            (code_slice.len + bm.PAGE_SIZE - 1) / bm.PAGE_SIZE;

                        bm.freeContiguous(phys, frame_count);
                    }

                    if (t.user_stack_frames != 0) {
                        bm.freeContiguous(t.user_stack_phys, t.user_stack_frames);
                    }

                    if (t.pml4_phys != 0) {
                        switchCr3IfNeeded(memory.kernel_pml4_phys);
                        address_space.destroyAddressSpace(t.pml4_phys);
                    }
                    manager.tasks[i] = null;
                    clearFds(i);
                }
            }
        }

        const next_idx = manager.pickNextTask();

        // No task change required.
        if (next_idx == manager.current_task_idx) {
            return interrupted_stack_ptr;
        }

        const current_old = manager.current_task_idx;

        // ---------------------------------------------------------------------
        //  INITIAL SHELL CONTEXT NORMALISATION
        // ---------------------------------------------------------------------
        //
        // The bootstrap shell task may inherit segment values that are
        // unsuitable for long-term scheduling. Ensure the first saved
        // interrupt frame contains valid kernel selectors.
        //

        if (current_old == 0 and interrupted_stack_ptr != 0) {
            const frame =
                @as(*InterruptContext, @ptrFromInt(interrupted_stack_ptr));

            if (frame.ss == 0) {
                frame.ss = 0x10;
                frame.cs = 0x18;
            }
        }

        // ---------------------------------------------------------------------
        //  SAVE OUTGOING TASK CONTEXT
        // ---------------------------------------------------------------------

        if (manager.tasks[current_old]) |*curr| {
            if (curr.state == .Running) {
                curr.state = .Ready;
            }

            if (curr.stack_mem) |mem| {
                const ctx_size = @sizeOf(InterruptContext);

                const raw_dest =
                    @intFromPtr(mem.ptr) + mem.len - ctx_size;

                const dest_addr =
                    raw_dest & ~@as(usize, 15);

                const dest: [*]u8 =
                    @ptrFromInt(dest_addr);

                const src: [*]const u8 =
                    @ptrFromInt(interrupted_stack_ptr);

                // Preserve the complete interrupt frame so the task
                // can later resume exactly where it was interrupted.
                @memcpy(dest[0..ctx_size], src[0..ctx_size]);

                curr.stack_ptr = dest_addr;
            } else {

                // Fallback path used when no dedicated stack storage
                // is associated with the task.
                curr.stack_ptr = interrupted_stack_ptr;
            }
        }

        // ---------------------------------------------------------------------
        //  ACTIVATE NEXT TASK
        // ---------------------------------------------------------------------
        const next_ptr = &manager.tasks[next_idx].?;
        switchAddressSpace(next_ptr);
        manager.current_task_idx = next_idx;
        manager.tasks[next_idx].?.state = .Running;

        // Scheduler trace output for task-switch debugging.
        // it writes to the serial stream from the timer interrupt, which can
        // land in the middle of a program's own output.
        if (config.debug_sched_trace) {
            var dbuf: [16]u8 = undefined;
            var dbuf2: [16]u8 = undefined;
            var dbuf3: [16]u8 = undefined;
            var line: [80]u8 = undefined;

            const msg = std.fmt.bufPrint(
                &line,
                "SW from={s} to={s} sp=0x{s}\n",
                .{
                    conv.toHex(u64, current_old, &dbuf),
                    conv.toHex(u64, next_idx, &dbuf2),
                    conv.toHex(
                        u64,
                        manager.tasks[next_idx].?.stack_ptr,
                        &dbuf3,
                    ),
                },
            ) catch "SW: fmt error\n";

            serial.writeString(msg);
        }
        // Return the saved context of the task that should resume.
        return manager.tasks[next_idx].?.stack_ptr;
    }
    // -----------------------------------------------------------------
    // SYSCALL 8 - OPEN FILE FUNCTION call from switcher function
    // -----------------------------------------------------------------
    //
    // Opens a file and returns a descriptor for the current task.
    //
    // Parameters:
    //   rdi = pointer to the path string in user space
    //   rsi = path length in bytes (1..64)
    //
    // Returns:
    //   rax = file descriptor (index into open_files),
    //         or 0xFFFFFFFFFFFFFFFF on error:
    //           - rsi out of range
    //           - rdi does not point to a valid user range
    //           - path contains '/' or '..'
    //           - file not found or is a directory
    //           - no free descriptor (the table has MAX_FDS entries)
    //
    // Only files in the root directory are supported for now. Names containing
    // '/' or '..' are rejected, so a program cannot name a subdirectory or
    // walk upwards.
    noinline fn sysOpen(ctx: *InterruptContext) void {
        const len: usize = ctx.rsi;
        if (len == 0 or len > 64) {
            ctx.rax = std.math.maxInt(u64);
            return;
        }

        var path_buf: [64]u8 = undefined;
        {
            if (manager.tasks[manager.current_task_idx]) |*t| {
                if (resolveUserRange(t, ctx.rdi, len)) |user_slice| {
                    @memcpy(path_buf[0..len], user_slice);
                } else {
                    ctx.rax = std.math.maxInt(u64);
                    return;
                }
            } else {
                ctx.rax = std.math.maxInt(u64);
                return;
            }
        }

        const path = path_buf[0..len];
        if (std.mem.indexOfScalar(u8, path, '/') != null or std.mem.indexOf(u8, path, "..") != null) {
            ctx.rax = std.math.maxInt(u64);
            return;
        }

        // Get the filesystem and an allocator
        const fs = fs_access.fs orelse {
            ctx.rax = std.math.maxInt(u64);
            return;
        };
        const alloc = fs_access.allocator();

        // Find the file
        const entry = fs.findFile(alloc, fs.superblock.root_dir_extent_start, path) catch {
            ctx.rax = std.math.maxInt(u64);
            return;
        };

        // Read its metadata and reject directories
        const meta = fs.readFileMeta(alloc, entry.meta_extent.start_block) catch {
            ctx.rax = std.math.maxInt(u64);
            return;
        };
        if (meta.file_type != .File) {
            ctx.rax = std.math.maxInt(u64);
            return;
        }

        // Fill the first free slot in open_files[manager.current_task_idx]
        const row = &open_files[manager.current_task_idx];
        for (row, 0..) |*f, i| {
            if (!f.in_use) {
                f.* = .{
                    .in_use = true,
                    .meta_lba = entry.meta_extent.start_block,
                    .size = meta.size_bytes,
                    .offset = 0,
                };
                ctx.rax = i;
                return;
            }
        }
        ctx.rax = std.math.maxInt(u64); // table full
    }

    // -----------------------------------------------------------------
    // SYSCALL 9 - READ FILE - call from switcher function
    // -----------------------------------------------------------------
    //
    // Reads bytes from an open file descriptor into a user buffer.
    //
    // Parameters:
    //   rdi = file descriptor (index into open_files)
    //   rsi = destination buffer address in user space
    //   rdx = maximum number of bytes to read
    //
    // Returns:
    //   rax = number of bytes read (0 on EOF or len == 0),
    //         or 0xFFFFFFFFFFFFFFFF on error
    //
    noinline fn sysRead(ctx: *InterruptContext) void {
        const fd: usize = @intCast(ctx.rdi);
        if (fd >= MAX_FDS) {
            ctx.rax = std.math.maxInt(u64);
            return;
        }

        const entry = &open_files[manager.current_task_idx][fd];
        if (!entry.in_use) {
            ctx.rax = std.math.maxInt(u64);
            return;
        }

        const len: usize = @intCast(ctx.rdx);
        if (len == 0) {
            ctx.rax = 0;
            return;
        }

        const user_buf: []u8 = blk: {
            if (manager.tasks[manager.current_task_idx]) |*t| {
                if (resolveUserWritable(t, ctx.rsi, len)) |b| {
                    break :blk b;
                }
            }
            ctx.rax = std.math.maxInt(u64);
            return;
        };

        if (entry.offset >= entry.size) {
            ctx.rax = 0;
            return;
        }

        const fs = fs_access.fs orelse {
            ctx.rax = std.math.maxInt(u64);
            return;
        };
        const alloc = fs_access.allocator();

        const meta = fs.readFileMeta(alloc, entry.meta_lba) catch {
            ctx.rax = std.math.maxInt(u64);
            return;
        };

        // Walk `meta` extents to map `entry.offset / block_size` to a block address.
        const block_size: usize = fs.superblock.block_size;
        if (block_size == 0 or block_size > read_scratch.len) {
            ctx.rax = std.math.maxInt(u64);
            return;
        }
        var target_block_idx: u64 = entry.offset / block_size;
        var phys_block: ?u64 = null;

        const extent_count = @min(meta.extent_count, meta.extents.len);
        for (meta.extents[0..extent_count]) |ext| {
            if (target_block_idx < ext.block_count) {
                phys_block = ext.start_block + target_block_idx;
                break;
            }
            target_block_idx -= ext.block_count;
        }

        const block_lba = phys_block orelse {
            ctx.rax = std.math.maxInt(u64);
            return;
        };

        const block_size_usize: usize = @intCast(block_size);

        _ = fs.readBlocksWithTelemetry(block_lba, read_scratch[0..block_size_usize]) catch {
            ctx.rax = std.math.maxInt(u64);
            return;
        };

        const block_offset: usize = @intCast(entry.offset % block_size);
        const remaining_in_block: usize = block_size - block_offset;
        const remaining_in_file: usize = @intCast(entry.size - entry.offset);
        const to_copy: usize = @min(len, @min(remaining_in_block, remaining_in_file));

        @memcpy(user_buf[0..to_copy], read_scratch[block_offset .. block_offset + to_copy]);
        entry.offset += to_copy;

        ctx.rax = @as(u64, to_copy);
    }
    // -----------------------------------------------------------------
    // SYSCALL 10 - CLOSE FILE - call from switcher function
    // -----------------------------------------------------------------
    //
    // Closes an open file descriptor for the current task.
    //
    // Parameters:
    //   rdi = file descriptor (index into open_files)
    //
    // Returns:
    //   rax = 0 on success,
    //         or 0xFFFFFFFFFFFFFFFF on error:
    //           - fd >= MAX_FDS
    //           - fd is not currently in use
    //
    noinline fn sysClose(ctx: *InterruptContext) void {
        const fd: usize = @intCast(ctx.rdi);

        if (fd >= MAX_FDS) {
            ctx.rax = std.math.maxInt(u64);
            return;
        }

        const entry = &open_files[manager.current_task_idx][fd];
        if (!entry.in_use) {
            ctx.rax = std.math.maxInt(u64);
            return;
        }

        entry.* = .{};
        ctx.rax = 0;
    }
    // -----------------------------------------------------------------
    // SYSCALL 11 - DRAW IMAGE - call from switcher function
    // -----------------------------------------------------------------
    //
    // Draws a raw 24-bit RGB image buffer onto the framebuffer at
    // the requested position, clipping to screen bounds.
    //
    // Parameters:
    //   rdi = x coordinate on screen
    //   rsi = y coordinate on screen
    //   rdx = image width in pixels
    //   r10 = image height in pixels
    //   r8  = pointer to packed RGB byte buffer
    //   r9  = byte length of buffer
    //
    // Returns:
    //   rax = 0 on success,
    //         or error / ignored on invalid arguments:
    //           - zero width or height
    //           - dimension or byte-length overflow / too small
    //           - invalid or out-of-range user pointer
    noinline fn sysDrawImage(ctx: *InterruptContext) void {
        ctx.rax = std.math.maxInt(u64);
        const x: u32 = @truncate(ctx.rdi);
        const y: u32 = @truncate(ctx.rsi);
        const w: u32 = @truncate(ctx.rdx);
        const h: u32 = @truncate(ctx.r10);
        const ptr: u64 = ctx.r8;
        const len: usize = @intCast(ctx.r9);

        if (w == 0 or h == 0) return;

        const px_mul = @mulWithOverflow(@as(usize, w), @as(usize, h));
        if (px_mul[1] != 0) return;
        const req_bytes = @mulWithOverflow(px_mul[0], @as(usize, 3));
        if (req_bytes[1] != 0 or len < req_bytes[0]) return;

        //const end_add = @addWithOverflow(ptr, @as(u64, len));
        //if (end_add[1] != 0) return;

        if (manager.tasks[manager.current_task_idx]) |*t| {
            if (resolveUserRange(t, ptr, len)) |slice| {
                fb.drawImage(x, y, w, h, slice);
                ctx.rax = 0;
            }
        }
    }
    /// System-call dispatcher for interrupt vector 0x80.
    ///
    /// Receives a saved interrupt context, performs the requested
    /// service, updates registers as necessary, and returns the
    /// context that execution should resume with.
    ///
    /// Return values are communicated through the saved register state
    /// within the interrupt context, following normal calling
    /// convention expectations.
    pub export fn syscall_handler(stack_ptr: usize) usize {
        const ctx = @as(*InterruptContext, @ptrFromInt(stack_ptr));

        switch (ctx.rax) {

            // -----------------------------------------------------------------
            //  SYSCALL 0 - EXIT
            // -----------------------------------------------------------------
            //
            // Mark the current task as terminated and immediately
            // transfer execution to another runnable task.
            //
            // Resource cleanup is deferred until the scheduler's
            // normal cleanup pass during a later timer interrupt.
            //
            0 => {
                if (manager.tasks[manager.current_task_idx]) |*t| {
                    t.state = .Dead;
                }

                const next_idx = manager.pickNextTask();
                const next_ptr = &manager.tasks[next_idx].?;
                switchAddressSpace(next_ptr);
                manager.current_task_idx = next_idx;
                manager.tasks[next_idx].?.state = .Running;

                return manager.tasks[next_idx].?.stack_ptr;
            },

            // -----------------------------------------------------------------
            //  SYSCALL 1 - PRINT_STRING
            // -----------------------------------------------------------------
            //
            // Parameters:
            //   rdi = buffer address
            //   rsi = buffer length
            //   rdx = VGA colour attribute
            //
            // Outputs a string to the kernel display subsystem.
            //
            1 => {
                const len: usize = ctx.rsi;

                // Nothing to print for an empty buffer.
                if (len == 0) return stack_ptr;

                // Bounds-check the whole range [rdi, rdi + len) against
                // the calling task's own memory. A bad range is dropped
                // and nothing is printed. rax is deliberately left
                // untouched: the user-side wrapper does not declare it
                // as an output, so changing it would corrupt the caller.
                const buf: []u8 = blk: {
                    if (manager.tasks[manager.current_task_idx]) |*t| {
                        if (resolveUserRange(t, ctx.rdi, len)) |b| {
                            break :blk b;
                        }
                    }

                    serial.writeString("SYS1: rejected bad buffer\n");

                    return stack_ptr;
                };

                const colour: u8 =
                    if (ctx.rdx == 0)
                        0x0F
                    else
                        @truncate(ctx.rdx);

                const fg: u8 = colour & 0x0F;
                const bg: u8 = (colour >> 4) & 0x0F;

                vga.writeString(buf, fg, bg);

                return stack_ptr;
            },
            // -----------------------------------------------------------------
            //  SYSCALL 2 - GET_SCRATCH_BYTE
            // -----------------------------------------------------------------
            //
            // Parameters:
            //   rdi = scratch-page offset
            //
            // Returns:
            //   rax = byte value
            //
            2 => {
                const offset = ctx.rdi;

                if (offset < 4096) {
                    const scratch_virt =
                        memory.physToVirt(SCRATCH_PAGE_PHYS + offset);

                    const val =
                        @as(*volatile u8, @ptrFromInt(scratch_virt)).*;

                    ctx.rax = val;
                }

                return stack_ptr;
            },

            // -----------------------------------------------------------------
            //  SYSCALL 3 - SET_SCRATCH_BYTE
            // -----------------------------------------------------------------
            //
            // Parameters:
            //   rdi = scratch-page offset
            //   rsi = value
            //
            3 => {
                const offset = ctx.rdi;
                const value: u8 = @truncate(ctx.rsi);

                if (offset < 4096) {
                    const scratch_virt =
                        memory.physToVirt(SCRATCH_PAGE_PHYS + offset);

                    @as(
                        *volatile u8,
                        @ptrFromInt(scratch_virt),
                    ).* = value;
                }

                return stack_ptr;
            },

            // -----------------------------------------------------------------
            //  SYSCALL 4 - PRINT_CHAR
            // -----------------------------------------------------------------
            //
            // Parameters:
            //   rdi = character
            //   rsi = colour
            //
            // Outputs a character followed by a newline.
            //
            4 => {
                const char: u8 = @truncate(ctx.rdi);

                const colour: u8 =
                    if (ctx.rsi == 0)
                        0x0F
                    else
                        @truncate(ctx.rsi);

                const fg: u8 = colour & 0x0F;
                const bg: u8 = (colour >> 4) & 0x0F;

                const buf = [1]u8{char};
                vga.writeString(&buf, fg, bg);

                const newline = [1]u8{'\n'};
                vga.writeString(&newline, fg, bg);

                return stack_ptr;
            },

            // -----------------------------------------------------------------
            //  SYSCALL 5 - INCREMENT_SCRATCH_BYTE
            // -----------------------------------------------------------------
            //
            // Parameters:
            //   rdi = scratch-page offset
            //   rsi = increment amount
            //
            // Returns:
            //   rax = updated value
            //
            5 => {
                const offset = ctx.rdi;

                if (offset < 4096) {
                    const scratch_virt =
                        memory.physToVirt(SCRATCH_PAGE_PHYS + offset);

                    const ptr =
                        @as(*volatile u8, @ptrFromInt(scratch_virt));

                    const new_val =
                        ptr.* +% @as(u8, @truncate(ctx.rsi));

                    ptr.* = new_val;
                    ctx.rax = new_val;
                }

                return stack_ptr;
            },

            // -----------------------------------------------------------------
            //  SYSCALL 6 - READ
            // -----------------------------------------------------------------
            //
            // Non-blocking read from the keyboard queue.
            //
            // Parameters:
            //   rdi = destination buffer address
            //   rsi = buffer capacity in bytes
            //
            // Returns:
            //   rax = number of bytes stored (0 if no input is waiting),
            //         or 0xFFFFFFFFFFFFFFFF if the buffer is not valid
            //
            // A program that wants to wait for input loops on read and
            // yield (syscall 7). Blocking inside an interrupt gate would
            // need wait queues, which the scheduler does not have yet.
            //
            6 => {
                const len: usize = ctx.rsi;

                if (len == 0) {
                    ctx.rax = 0;
                    return stack_ptr;
                }

                const buf: []u8 = blk: {
                    if (manager.tasks[manager.current_task_idx]) |*t| {
                        if (resolveUserWritable(t, ctx.rdi, len)) |b| {
                            break :blk b;
                        }
                    }

                    ctx.rax = std.math.maxInt(u64);
                    return stack_ptr;
                };

                var n: usize = 0;

                while (n < buf.len) {
                    const ch = keyboard.readChar() orelse break;
                    buf[n] = ch;
                    n += 1;
                }

                ctx.rax = @as(u64, n);

                return stack_ptr;
            },

            // -----------------------------------------------------------------
            //  SYSCALL 7 - YIELD
            // -----------------------------------------------------------------
            //
            // Give up the rest of the time slice. This is exactly what a
            // timer tick does, so the task's context is saved and the next
            // runnable task is chosen by preempt_handler.
            //
            7 => {
                return Scheduler.preempt_handler(stack_ptr);
            },

            // -----------------------------------------------------------------
            // SYSCALL 8 - OPEN FILE
            // -----------------------------------------------------------------
            //
            8 => {
                sysOpen(ctx);
                return stack_ptr;
            },
            // -----------------------------------------------------------------
            // SYSCALL 9 - READ FILE
            // -----------------------------------------------------------------
            9 => {
                sysRead(ctx);
                return stack_ptr;
            },
            // -----------------------------------------------------------------
            // SYSCALL 10 - CLOSE FILE
            // -----------------------------------------------------------------
            10 => {
                sysClose(ctx);
                return stack_ptr;
            },
            // -----------------------------------------------------------------
            // SYSCALL 11 - DRAW IMAGE
            // -----------------------------------------------------------------
            //
            11 => {
                sysDrawImage(ctx);
                return stack_ptr;
            },
            // Unknown syscall.
            //
            // Ignored safely to preserve system stability.
            else => {
                return stack_ptr;
            },
        }
    }
};

// -----------------------------------------------------------------------------
//  GLOBAL SCHEDULER INSTANCE
// -----------------------------------------------------------------------------

/// Singleton scheduler manager used by the kernel.
///
/// Initialised during boot and referenced by interrupt handlers,
/// task-management code, and system-call dispatch.
pub var manager: Scheduler = undefined;

/// Open files, indexed by task slot (the index into manager.tasks).
var open_files: [config.scheduler.max_tasks][MAX_FDS]OpenFile = @splat(@splat(.{}));

/// Switch the active address space to match `task` if needed.
///
/// Uses `task.pml4_phys` when non-zero, otherwise falls back to the kernel's
/// boot page table base (`memory.kernel_pml4_phys`). Masks out lower bits
/// with `memory.PAGE_MASK` before comparing against the current `CR3` so
/// redundant TLB flushes are avoided.
pub fn switchAddressSpace(task: *const Task) void {
    const target = if (task.pml4_phys != 0)
        task.pml4_phys
    else
        memory.kernel_pml4_phys;

    switchCr3IfNeeded(target);
}

/// Mark the current task .Dead and switch to the next runnable task.
/// Returns the next task's saved stack pointer.
pub fn killCurrentUserTask() usize {
    if (manager.tasks[manager.current_task_idx]) |*curr_task| {
        curr_task.state = .Dead;
    }

    const next_idx = manager.pickNextTask();
    const next_task = &(manager.tasks[next_idx].?);

    switchAddressSpace(next_task);

    manager.current_task_idx = next_idx;
    next_task.state = .Running;

    return next_task.stack_ptr;
}

// -----------------------------------------------------------------------------
//  HELPER COMPARES readCr3 & PAGE_MASK
// -----------------------------------------------------------------------------

/// load cr3 if it differs from the current value; ignores 0
fn switchCr3IfNeeded(target_pml4: usize) void {
    if (target_pml4 == 0) {
        serial.writeString("cr3: no target PML4\n");
        return;
    }

    const current = memory.readCr3();
    if ((target_pml4 & memory.PAGE_MASK) != (current & memory.PAGE_MASK)) {
        memory.writeCr3(target_pml4);
    }
}

/// Mark every descriptor of a task slot as closed.
pub fn clearFds(slot: usize) void {
    open_files[slot] = @splat(.{});
}
