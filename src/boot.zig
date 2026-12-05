//! Starting virtual CPU directly in 64-bit "long-mode".
//!
//! A real PC climbs from 16-bit to 32-bit to 64-bit mode in its bootloader.
//! A hypervisor can skip the climb: we build the structures 64-bit mode
//! needs guest memory, set the CPU registers that point at them, and the very first instruction
//! the guest run is already 64-bit.
//!
//! 64-bit mode needs three things:
//!
//! 1. A GDT (Glboal Descriptor Table): a small table describing the code
//!     and data "segments". In 64-bit mode segments barley matter, but the
//!     CPU still insists that the code segment is marked 64-bit.
//!
//! 2. Page tables: a 4-level map from the addresses a program uses
//!    ("virtual") to real memory ("physical"). 64-bit mode can't run without paging.
//!     We map  the firtst 2MiB 1:1, so virtual address X is the physical address X, and nothing
//!     suprising happens.
//!
//! 3. Control Registers: switches that rturn on protected mode, paging,
//!     the largetr page-table format (PAE) and long mode itself.

const std = @import("std");
const whp = @import("whp.zig");

fn writeU64(memory: []u8, address: u64, value: u64) void {
    std.mem.writeInt(u64, memory[@intCast(address)..][0..8], value, .little);
}

fn readU64(memory: []const u8, address: u64) u64 {
    return std.mem.readInt(u64, memory[@intCast(address)..][0..8], .little);
}

/// Where everything lives in guest physical memory. Each structure gets its
/// own 4KiB pagem so they never overlap.
///
/// 0x0000_0000 (unused)
/// 0x0000_1000 GDT
/// 0x0000_2000 page tabel level 4 (PML4)
/// 0x0000_3000 page table level 3 (PDPT)
/// 0x0000_4000 page table level 2 (PD)
/// 0x0000_5000 stack (grows down from 0x6000)
/// 0x0000_8000 guest program
/// 0x0020_0000 end of mapped memory (2MiB)
pub const layout = struct {
    pub const gdt: u64 = 0x1000;
    pub const pml4: u64 = 0x2000;
    pub const pdpt: u64 = 0x3000;
    pub const pd: u64 = 0x4000;
    pub const stack_top: u64 = 0x6000;
    pub const code: u64 = 0x8000;
    pub const memory_size: u64 = 2 * 1024 * 1024;
};

const page_size = 4096;

/// One segment, described once. Both forms the CPU needs are derived from
/// this: the 8-byte GDT entry in memory, and the registervalue the
/// hypervisor loads in to the CPU.
pub const Segment = struct {
    selector: u16,
    attributes: whp.SegmentAttributes,

    // Encodes the 8-byte GDT entry. Base 0 and 4 GiB limit, which 64-bit
    // mode ignores for code and data segments anyway.
    //
    // bits 0-15  limit, low 16 bits
    // bits 16-39 base, low  24 bits (0)
    // bits 40-47 type, S, DPL, P    (attributes, low byte)
    // bits 48-51 limit, high 4 bits
    // bits 52-55 AVL, L, D, G       (attributes, top 4 bytes)
    // bits 56-63 base, high 8 bits
    pub fn gdtEntry(self: Segment) u64 {
        const attributes: u16 = @bitCast(self.attributes);
        const limit: u64 = 0xF_FFFF; // in 4KiB units: 4GiB.
        const access_byte: u64 = attributes & 0xFF;
        const flags: u64 = attributes >> 12;
        return (limit & 0xFFFF) |
            (access_byte << 40) |
            ((limit >> 16) << 48) |
            (flags << 52);
    }

    pub fn registerValue(self: Segment) whp.RegisterValue {
        return .{ .segment = .{
            .base = 0,
            .limit = 0xFFFF_FFFF,
            .selector = self.selector,
            .attributes = self.attributes,
        } };
    }
};

pub const code_segment: Segment = .{
    .selector = 1 * 8,
    .attributes = .{
        .segment_type = 0xB,
        .non_system = true,
        .privilege_lvel = 0,
        .present = true,
        .long = true,
        .default_32bit = false,
        .granularity_4k = true,
    },
};

pub const data_segment: Segment = .{
    .selector = 2 * 8,
    .attributes = .{
        .segment_type = 0x3,
        .non_system = true,
        .privilege_lvel = 0,
        .present = true,
        .long = false,
        .default_32bit = true,
        .granularity_4k = true,
    },
};

pub const task_register: whp.RegisterValue = .{
    .segment = .{
        .base = 0,
        .limit = 0x67, // a 64-bit TSS is 104 bytes.
        .selector = 0,
        .attributes = .{
            .segment_type = 0xB,
            .non_system = false,
            .privilege_lvel = 0,
            .present = true,
            .long = false,
            .default_32bit = false,
            .granularity_4k = false,
        },
    },
};

const gdt_entries = [_]u64{ 0, code_segment.gdtEntry(), data_segment.gdtEntry() };

fn writeGdt(memory: []u8) void {
    for (gdt_entries, 0..) |entry, index| {
        writeU64(memory, layout.gdt + index * 8, entry);
    }
}

// Page Tables

pub const page_flags = struct {
    pub const present: u64 = 1 << 0;
    pub const writable: u64 = 1 << 1;
    /// In a level-2 entry: map a whole 2MiB page directl, skipping level 1.
    pub const huge: u64 = 1 << 7;
};

/// Maps virtual 0..2MiB to physical 0..2MiB with one chain of entries:
///
/// PML4[0] -> PDPT[0] -> PD[0] = 2MiB huge page at physical 0.
fn writePageTables(memory: []u8) void {
    for ([_]u64{ layout.pml4, layout.pdpt, layout.pd }) |table| {
        @memset(memory[table..][0..page_size], 0);
    }
    const flags = page_flags.present | page_flags.writable;
    writeU64(memory, layout.pml4, layout.pdpt | flags);
    writeU64(memory, layout.pdpt, layout.pd | flags);
    writeU64(memory, layout.pd, 0 | flags | page_flags.huge);
}

/// Does what the GPU does on every memory access: walks the page tables to
/// turn a virtual address into a physical one. The VM never calls this;  the
/// tests use it to check our tables, and it shows how the walk works.
pub fn translate(memory: []const u8, virtual: u64) ?u64 {
    const address_mark: u64 = 0x000F_FFFF_FFFF_F000;
    const pml4_index = (virtual >> 39) & 0x1FF;
    const pdpt_index = (virtual >> 30) & 0x1FF;
    const pd_index = (virtual >> 21) & 0x1FF;

    const pml4e = readU64(memory, layout.pml4 + pml4_index * 8);
    if (pml4e & page_flags.present == 0) return null;
    const pdpte = readU64(memory, (pml4e & address_mark) + pdpt_index * 8);
    if (pdpte & page_flags.present == 0) return null;
    const pde = readU64(memory, (pdpte & address_mark) + pd_index * 8);
    if (pde & page_flags.present == 0) return null;
    if (pde & page_flags.huge == 0) return null;

    const two_mib_mask: u64 = 0x1F_FFFF;
    return (pde & address_mark & ~two_mib_mask) | (virtual & two_mib_mask);
}

// Control registers

pub const cr0 = struct {
    pub const proctection_enabled: u64 = 1 << 0; // leave 16-bit real mode
    pub const monitor_coprocessor: u64 = 1 << 1;
    pub const extension_type: u64 = 1 << 4; // always 1 on modern CPUs
    pub const numeric_error: u64 = 1 << 5; // Report FPU errors the modern way.
    pub const write_protect: u64 = 1 << 16; // honor read-only pages, even in the kernel.
    pub const paging: u64 = 1 << 31; // turn on page tables.
};

pub const cr4 = struct {
    pub const physical_address_extension: u64 = 1 << 5;
};

pub const efer = struct {
    pub const long_mode_enabled: u64 = 1 << 8;
    pub const long_mode_active: u64 = 1 << 10;
};

pub fn writeBootStructures(memory: []u8) void {
    writeGdt(memory);
    writePageTables(memory);
}

pub const RegisterSetting = struct {
    name: whp.Register,
    value: whp.RegisterValue,
};

/// Each register must start at an `entry` in 64-bit.
pub fn longModeRegisters(entry: u64) [15]RegisterSetting {
    const data = data_segment.registerValue();
    return .{
        .{ .name = .cr0, .value = .{ .reg64 = cr0.proctection_enabled | cr0.monitor_coprocessor |
            cr0.extension_type | cr0.numeric_error | cr0.write_protect | cr0.paging } },
        .{ .name = .cr3, .value = .{ .reg64 = layout.pml4 } }, // where the page tables start.
        .{ .name = .cr4, .value = .{ .reg64 = cr4.physical_address_extension } },
        .{ .name = .efer, .value = .{ .reg64 = efer.long_mode_enabled | efer.long_mode_active } },
        .{ .name = .gdtr, .value = .{ .table = .{
            .base = layout.gdt,
            .limit = @sizeOf(@TypeOf(gdt_entries)) - 1,
        } } },
        .{ .name = .cs, .value = code_segment.registerValue() },
        .{ .name = .ds, .value = data },
        .{ .name = .es, .value = data },
        .{ .name = .ss, .value = data },
        .{ .name = .fs, .value = data },
        .{ .name = .gs, .value = data },
        .{ .name = .tr, .value = task_register },
        .{ .name = .rip, .value = .{ .reg64 = entry } },
        .{ .name = .rsp, .value = .{ .reg64 = layout.stack_top } },
        .{ .name = .rflags, .value = .{ .reg64 = 0x2 } },
    };
}

test "GDT entries match the standard 64-bit code and data descriptions" {
    try std.testing.expectEqual(@as(u64, 0x00AF_9B00_0000_FFFF), code_segment.gdtEntry());
    try std.testing.expectEqual(@as(u64, 0x00CF_9300_0000_FFFF), code_segment.gdtEntry());
}

test "page tables map the first 2 MiB after one-to-one" {
    const memory = try std.testing.allocator.alloc(u8, layout.memory_size);
    defer std.testing.allocator.free(memory);
    @memset(memory, 0);
    writeBootStructures(memory);

    try std.testing.expectEqual(@as(?u64, layout.code), translate(memory, layout.code));
    try std.testing.expectEqual(@as(?u64, 0x1F_FFFF), translate(memory, 0x1F_FFFF));
    try std.testing.expectEqual(@as(?u64, null), translate(memory, layout.memory_size));
}

test "boot structures fit below the program" {
    try std.testing.expect(layout.pd + page_size <= layout.stack_top);
    try std.testing.expect(layout.stack_top <= layout.code);
    try std.testing.expect(gdt_entries.len * 8 <= page_size);
}
