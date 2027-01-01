// src/kernel/address_space.zig

const bm = @import("bitmap.zig");
const memory = @import("memory.zig");

// Constants for x86_64 page table flags and physical address masking
const PAGE_PRESENT = memory.PAGE_PRESENT;
const PAGE_WRITABLE = memory.PAGE_WRITABLE;
const PAGE_USER = memory.PAGE_USER;
const PAGE_MASK = memory.PAGE_MASK;

/// Creates a new isolated address space for a userland process.
/// Returns the physical address of the newly allocated PML4 table.
pub fn createAddressSpace() !usize {
    // 1. Create new PML4 for spawned task allocate one frame and zero it
    const pml4_phys = bm.allocFrame() orelse return error.OutOfMemory;
    errdefer bm.freeFrame(pml4_phys); // Prevent leak if subsequent allocation fails

    const pml4_virt = @as([*]volatile u64, @ptrFromInt(memory.physToVirt(pml4_phys)));
    @memset(pml4_virt[0..512], 0);

    // Kernel PML4 physical address from boot info,
    // independent of which cr3 is saved at boot in memory.kernel_pml4_phys.
    const kernel_pml4_phys = memory.kernel_pml4_phys & PAGE_MASK;
    if (kernel_pml4_phys == 0) return error.NoKernelPml4;
    const kernel_pml4 = @as([*]volatile u64, @ptrFromInt(memory.physToVirt(kernel_pml4_phys)));

    // 2. Read the kernel's PML4 and copy its entry 511 into the new PML4, both point at the same PDPT
    pml4_virt[511] = kernel_pml4[511];

    // 3. Create a private entry point, copy the kernel's PDPT entry into the new entry point
    const pdpt_phys = bm.allocFrame() orelse return error.OutOfMemory;
    errdefer bm.freeFrame(pdpt_phys); // Prevent leak if we fail mid-setup

    const pdpt_virt = @as([*]volatile u64, @ptrFromInt(memory.physToVirt(pdpt_phys)));
    @memset(pdpt_virt[0..512], 0);

    // Find the existing kernel PDPT address from kernel PML4's entry 0
    const kernel_pdpt_phys = kernel_pml4[0] & PAGE_MASK;
    const kernel_pdpt = @as([*]volatile u64, @ptrFromInt(memory.physToVirt(kernel_pdpt_phys)));

    // Copy the kernel PDPT's entry 0 into the new PDPT's entry 0
    pdpt_virt[0] = kernel_pdpt[0];

    // Link the new PML4's entry 0 to the new PDPT with User and Write permissions enabled
    pml4_virt[0] = pdpt_phys | PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;

    return pml4_phys;
}

pub const USER_BASE: usize = 0x40000000;
pub const USER_CS: u64 = 0x43;
pub const USER_SS: u64 = 0x3B;

/// Maps `code_frames` contiguous physical frames starting at `code_phys`
/// into the user address space starting at `USER_BASE`.
pub fn mapUserImage(pml4_phys: usize, code_phys: usize, code_frames: usize) !void {
    if (code_frames == 0) return;

    const flags: u64 = PAGE_PRESENT | PAGE_USER;
    var mapped_count: usize = 0;

    var i: usize = 0;
    while (i < code_frames) : (i += 1) {
        const offset = i * bm.PAGE_SIZE;
        try memory.mapPage(
            pml4_phys,
            USER_BASE + offset,
            code_phys + offset,
            flags,
        );
        mapped_count += 1;
    }
}

pub const USER_STACK_BASE: usize = 0x40800000;
pub const USER_STACK_FRAMES: usize = 4;
pub const USER_STACK_TOP: usize = USER_STACK_BASE + USER_STACK_FRAMES * 4096;

/// Allocates `USER_STACK_FRAMES` contiguous physical frames and maps them
/// into the user address space starting at `USER_STACK_BASE`.
/// Returns the physical base address of the allocated stack frames.
pub fn mapUserStack(pml4_phys: usize) !usize {
    const stack_phys = bm.allocContiguous(USER_STACK_FRAMES) orelse return error.OutOfMemory;
    const flags: u64 = PAGE_PRESENT | PAGE_WRITABLE | PAGE_USER;

    //Zero frames first
    const stack_virt = @as([*]u8, @ptrFromInt(memory.physToVirt(stack_phys)));
    @memset(stack_virt[0 .. USER_STACK_FRAMES * bm.PAGE_SIZE], 0);

    var i: usize = 0;
    while (i < USER_STACK_FRAMES) : (i += 1) {
        const offset = i * bm.PAGE_SIZE;
        memory.mapPage(
            pml4_phys,
            USER_STACK_BASE + offset,
            stack_phys + offset,
            flags,
        ) catch |err| {
            bm.freeContiguous(stack_phys, USER_STACK_FRAMES);
            return err;
        };
    }

    return stack_phys;
}

/// Frees the page-table frames of a process address space (PML4, private
/// PDPT, page directories, page tables). Shared kernel tables are left alone.
/// Leaf frames (program code, user stack) are NOT freed here: the task owns them.
pub fn destroyAddressSpace(pml4_phys: usize) void {
    const pml4 = @as([*]volatile u64, @ptrFromInt(memory.physToVirt(pml4_phys)));

    // PML4[0] -> private PDPT. PML4[511] is shared with the kernel: never touch it.
    if ((pml4[0] & PAGE_PRESENT) != 0) {
        const pdpt_phys = pml4[0] & PAGE_MASK;
        const pdpt = @as([*]volatile u64, @ptrFromInt(memory.physToVirt(pdpt_phys)));

        // Index 0 is the shared kernel PD: skip it. Start at 1.
        var i: usize = 1;
        while (i < 512) : (i += 1) {
            const pdpt_entry = pdpt[i];
            if ((pdpt_entry & PAGE_PRESENT) != 0 and (pdpt_entry & (1 << 7)) == 0) {
                const pd_phys = pdpt_entry & PAGE_MASK;
                const pd = @as([*]volatile u64, @ptrFromInt(memory.physToVirt(pd_phys)));

                var j: usize = 0;
                while (j < 512) : (j += 1) {
                    const pd_entry = pd[j];
                    if ((pd_entry & PAGE_PRESENT) != 0 and (pd_entry & (1 << 7)) == 0) {
                        bm.freeFrame(pd_entry & PAGE_MASK);
                    }
                }
                // Free the Page Directory (PD) frame itself
                bm.freeFrame(pd_phys);
            }
        }
        // Free the process-private PDPT frame itself
        bm.freeFrame(pdpt_phys);
    }

    // Free the PML4 frame itself
    bm.freeFrame(pml4_phys);
}
