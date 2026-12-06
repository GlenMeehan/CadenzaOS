// src/kernel/address_space.zig

const bm = @import("bitmap.zig");
const memory = @import("memory.zig");
const bi = @import("boot_info.zig");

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

    // Read current CR3 to get the kernel's active PML4 physical address dynamically
    const kernel_cr3 = bi.get().page_table_base & PAGE_MASK;
    if (kernel_cr3 == 0) return error.NoKernelPml4;
    const kernel_pml4 = @as([*]volatile u64, @ptrFromInt(memory.physToVirt(kernel_cr3)));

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
