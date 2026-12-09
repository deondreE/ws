//! Starting a virtual CPU directly in 64-bit "long mode".
//!
//! A real PC climbs from 16-bit to 32-bit to 64-bit mode in its bootloader.
//! A hypervisor can skip that climb: we build the structures 64-bit mode
//! needs in guest memory, set the CPU registers that point at them, and the
//! very first instruction the guest runs is already 64-bit.
//!
//! 64-bit mode needs three things:
//!
//!   1. A GDT (Global Descriptor Table): a small table describing the code
//!      and data "segments". In 64-bit mode segments barely matter, but the
//!      CPU still insists that the code segment is marked 64-bit.
//!
//!   2. Page tables: a 4-level map from the addresses a program uses
//!      ("virtual") to real memory ("physical"). 64-bit mode can't run
//!      without paging. We map the first 4 GiB 1:1, so virtual address X is
//!      physical address X, and nothing surprising happens.
//!
//!   3. Control registers: switches that turn on protected mode, paging,
//!      the larger page-table format (PAE) and long mode itself.
//!
//! Linux's 64-bit boot protocol asks for exactly this state, plus two
//! details we follow everywhere: code segment selector 0x10, data segment
//! selector 0x18.
//! See bottom of file for license information

const std = @import("std");
const whp = @import("whp.zig");

/// Where everything lives in guest physical memory. Each structure gets its
/// own 4 KiB page, so they can never overlap.
///
///   0x0000_1000  GDT
///   0x0000_2000  page table level 4 (PML4)
///   0x0000_3000  page table level 3 (PDPT)
///   0x0000_4000  page tables level 2 (PD), one per GiB, four pages
///   0x0000_8000  stack (grows down from 0x9000)
///   0x0000_9000  Linux "zero page" (boot settings), see linux.zig
///   0x0000_A000  built-in guest program, see guest.zig
///   0x0002_0000  Linux command line
///   0x0100_0000  Linux kernel (16 MiB), see linux.zig
///   0xC000_0000  most RAM a VM can have (3 GiB), see `max_memory`
///   0x1_0000_0000 end of the identity-mapped range (4 GiB)
///
/// Changed in 0.4: one PD mapped 1 GiB, which capped guests at 1 GiB of
/// RAM. Four PDs map 4 GiB, so the structures after them moved up.
pub const layout = struct {
    pub const gdt: u64 = 0x1000;
    pub const pml4: u64 = 0x2000;
    pub const pdpt: u64 = 0x3000;
    pub const pd: u64 = 0x4000;
    pub const pd_count = 4;
    pub const stack_top: u64 = 0x9000;
    pub const zero_page: u64 = 0x9000;
    pub const code: u64 = 0xA000;
    pub const cmdline: u64 = 0x2_0000;
    /// The page tables map this much, whatever the VM's RAM size.
    pub const identity_mapped: u64 = pd_count * 1024 * 1024 * 1024;
    /// The most RAM a VM gets. On a PC the top of the first 4 GiB belongs
    /// to devices (the local APIC sits at 0xFEE0_0000), so RAM stops at
    /// 3 GiB. More would have to continue above 4 GiB.
    pub const max_memory: u64 = 3 * 1024 * 1024 * 1024;
    /// RAM for the small built-in programs.
    pub const program_memory_size: u64 = 2 * 1024 * 1024;
};

const page_size = 4096;

// ---------------------------------------------------------------------------
// 1. Segments and the GDT
// ---------------------------------------------------------------------------

/// One segment, described once. Both forms the CPU needs are derived from
/// this: the 8-byte GDT entry in memory, and the register value the
/// hypervisor loads into the CPU.
pub const Segment = struct {
    /// Byte offset of this segment's entry in the GDT (index * 8).
    selector: u16,
    attributes: whp.SegmentAttributes,

    /// Encodes the 8-byte GDT entry. Base 0 and a 4 GiB limit, which 64-bit
    /// mode ignores for code and data segments anyway.
    ///
    ///   bits  0-15  limit, low 16 bits
    ///   bits 16-39  base, low 24 bits         (0)
    ///   bits 40-47  type, S, DPL, P           (attributes, low byte)
    ///   bits 48-51  limit, high 4 bits
    ///   bits 52-55  AVL, L, D, G              (attributes, top 4 bits)
    ///   bits 56-63  base, high 8 bits         (0)
    pub fn gdtEntry(self: Segment) u64 {
        const attributes: u16 = @bitCast(self.attributes);
        const limit: u64 = 0xF_FFFF; // in 4 KiB units: 4 GiB
        const access_byte: u64 = attributes & 0xFF;
        const flags: u64 = attributes >> 12;
        return (limit & 0xFFFF) |
            (access_byte << 40) |
            ((limit >> 16) << 48) |
            (flags << 52);
    }

    /// The same segment as the hypervisor's register value.
    pub fn registerValue(self: Segment) whp.RegisterValue {
        return .{ .segment = .{
            .base = 0,
            .limit = 0xFFFF_FFFF,
            .selector = self.selector,
            .attributes = self.attributes,
        } };
    }
};

/// GDT entry 2, selector 0x10: Linux's __BOOT_CS.
pub const code_segment: Segment = .{
    .selector = 2 * 8,
    .attributes = .{
        .segment_type = 0xB, // execute + read, accessed
        .non_system = true,
        .privilege_level = 0,
        .present = true,
        .long = true, // the bit that makes this a 64-bit code segment
        .default_32bit = false,
        .granularity_4k = true,
    },
};

/// GDT entry 3, selector 0x18: Linux's __BOOT_DS.
pub const data_segment: Segment = .{
    .selector = 3 * 8,
    .attributes = .{
        .segment_type = 0x3, // read + write, accessed
        .non_system = true,
        .privilege_level = 0,
        .present = true,
        .long = false,
        .default_32bit = true,
        .granularity_4k = true,
    },
};

/// The task register. 64-bit mode never switches tasks, but the CPU still
/// refuses to run unless TR describes a present 64-bit TSS (task-state
/// segment). We only load the register; the guest never touches the TSS.
const task_register: whp.RegisterValue = .{
    .segment = .{
        .base = 0,
        .limit = 0x67, // a 64-bit TSS is 104 bytes
        .selector = 0,
        .attributes = .{
            .segment_type = 0xB, // 64-bit TSS, busy
            .non_system = false, // a system segment, not code or data
            .privilege_level = 0,
            .present = true,
            .long = false,
            .default_32bit = false,
            .granularity_4k = false,
        },
    },
};

/// Entry 0 must be the empty "null" descriptor. Entry 1 is unused, so the
/// code and data segments land on the selectors Linux expects.
const gdt_entries = [_]u64{ 0, 0, code_segment.gdtEntry(), data_segment.gdtEntry() };

fn writeGdt(memory: []u8) void {
    for (gdt_entries, 0..) |entry, index| {
        writeU64(memory, layout.gdt + index * 8, entry);
    }
}

// ---------------------------------------------------------------------------
// 2. Page tables
// ---------------------------------------------------------------------------

/// Bits in a page-table entry. The rest of an entry is the physical address
/// of the next table (or of the memory itself, for a huge page).
pub const page_flags = struct {
    pub const present: u64 = 1 << 0;
    pub const writable: u64 = 1 << 1;
    /// In a level-2 entry: map a whole 2 MiB page directly, skipping level 1.
    pub const huge: u64 = 1 << 7;
};

const huge_page_size: u64 = 2 * 1024 * 1024;

/// Maps virtual 0..4 GiB to physical 0..4 GiB:
///
///   PML4[0] -> PDPT[0..3] -> 4 PDs of 512 entries, each a 2 MiB huge page
///
/// Mapping more than the VM has is fine: the guest only uses addresses the
/// memory map says are RAM, and touching anything else causes a VM exit.
fn writePageTables(memory: []u8) void {
    for ([_]u64{ layout.pml4, layout.pdpt }) |table| {
        @memset(memory[@intCast(table)..][0..page_size], 0);
    }
    const flags = page_flags.present | page_flags.writable;
    writeU64(memory, layout.pml4, layout.pdpt | flags);
    for (0..layout.pd_count) |gib| {
        const pd = layout.pd + gib * page_size;
        writeU64(memory, layout.pdpt + gib * 8, pd | flags);
        for (0..512) |i| {
            const physical = (gib * 512 + i) * huge_page_size;
            writeU64(memory, pd + i * 8, physical | flags | page_flags.huge);
        }
    }
}

/// Does what the CPU does on every memory access: walks the page tables to
/// turn a virtual address into a physical one. The VM never calls this; the
/// tests use it to check our tables, and it shows how the walk works.
pub fn translate(memory: []const u8, virtual: u64) ?u64 {
    const address_mask: u64 = 0x000F_FFFF_FFFF_F000;
    // Each level is indexed by 9 bits of the virtual address.
    const pml4_index = (virtual >> 39) & 0x1FF;
    const pdpt_index = (virtual >> 30) & 0x1FF;
    const pd_index = (virtual >> 21) & 0x1FF;

    const pml4e = readU64(memory, layout.pml4 + pml4_index * 8);
    if (pml4e & page_flags.present == 0) return null;
    const pdpte = readU64(memory, (pml4e & address_mask) + pdpt_index * 8);
    if (pdpte & page_flags.present == 0) return null;
    const pde = readU64(memory, (pdpte & address_mask) + pd_index * 8);
    if (pde & page_flags.present == 0) return null;
    if (pde & page_flags.huge == 0) return null; // we only use 2 MiB pages

    const offset_mask = huge_page_size - 1;
    return (pde & address_mask & ~offset_mask) | (virtual & offset_mask);
}

// ---------------------------------------------------------------------------
// 3. Control registers
// ---------------------------------------------------------------------------

pub const cr0 = struct {
    pub const protection_enable: u64 = 1 << 0; // leave 16-bit real mode
    pub const monitor_coprocessor: u64 = 1 << 1;
    pub const extension_type: u64 = 1 << 4; // always 1 on modern CPUs
    pub const numeric_error: u64 = 1 << 5; // report FPU errors the modern way
    pub const write_protect: u64 = 1 << 16; // honor read-only pages, even in the kernel
    pub const paging: u64 = 1 << 31; // turn on page tables
};

pub const cr4 = struct {
    pub const physical_address_extension: u64 = 1 << 5; // 64-bit page-table entries
};

pub const efer = struct {
    pub const long_mode_enable: u64 = 1 << 8; // request 64-bit mode
    pub const long_mode_active: u64 = 1 << 10; // set by the CPU once it's in 64-bit mode
};

pub const rflags = struct {
    pub const always_one: u64 = 1 << 1;
    pub const interrupts_enabled: u64 = 1 << 9;
};

// ---------------------------------------------------------------------------
// Putting it together
// ---------------------------------------------------------------------------

/// Writes the GDT and page tables into guest memory.
pub fn writeBootStructures(memory: []u8) void {
    writeGdt(memory);
    writePageTables(memory);
}

pub const RegisterSetting = struct {
    name: whp.Register,
    value: whp.RegisterValue,
};

pub const Start = struct {
    /// Address of the first instruction.
    entry: u64,
    /// Handed to the guest in RSI. Linux expects its zero page address here.
    rsi: u64 = 0,
};

/// Every register the CPU needs to start in 64-bit mode. Interrupts start
/// disabled, as the Linux boot protocol requires.
pub fn longModeRegisters(start: Start) [16]RegisterSetting {
    const data = data_segment.registerValue();
    return .{
        .{ .name = .cr0, .value = .{ .reg64 = cr0.protection_enable | cr0.monitor_coprocessor |
            cr0.extension_type | cr0.numeric_error | cr0.write_protect | cr0.paging } },
        .{ .name = .cr3, .value = .{ .reg64 = layout.pml4 } }, // where the page tables start
        .{ .name = .cr4, .value = .{ .reg64 = cr4.physical_address_extension } },
        .{ .name = .efer, .value = .{ .reg64 = efer.long_mode_enable | efer.long_mode_active } },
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
        .{ .name = .rip, .value = .{ .reg64 = start.entry } },
        .{ .name = .rsi, .value = .{ .reg64 = start.rsi } },
        .{ .name = .rsp, .value = .{ .reg64 = layout.stack_top } },
        .{ .name = .rflags, .value = .{ .reg64 = rflags.always_one } },
    };
}

// ---------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------

fn writeU64(memory: []u8, address: u64, value: u64) void {
    std.mem.writeInt(u64, memory[@intCast(address)..][0..8], value, .little);
}

fn readU64(memory: []const u8, address: u64) u64 {
    return std.mem.readInt(u64, memory[@intCast(address)..][0..8], .little);
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "GDT entries match the standard 64-bit code and data descriptors" {
    // The values every 64-bit kernel uses, as found in OS-development references.
    try std.testing.expectEqual(@as(u64, 0x00AF_9B00_0000_FFFF), code_segment.gdtEntry());
    try std.testing.expectEqual(@as(u64, 0x00CF_9300_0000_FFFF), data_segment.gdtEntry());
}

test "selectors match the Linux 64-bit boot protocol" {
    try std.testing.expectEqual(@as(u16, 0x10), code_segment.selector); // __BOOT_CS
    try std.testing.expectEqual(@as(u16, 0x18), data_segment.selector); // __BOOT_DS
}

test "page tables map the first 4 GiB one-to-one" {
    const memory = try std.testing.allocator.alloc(u8, layout.program_memory_size);
    defer std.testing.allocator.free(memory);
    @memset(memory, 0);
    writeBootStructures(memory);

    try std.testing.expectEqual(@as(?u64, layout.code), translate(memory, layout.code));
    try std.testing.expectEqual(@as(?u64, 0x0123_4567), translate(memory, 0x0123_4567));
    try std.testing.expectEqual(@as(?u64, 0x8765_4321), translate(memory, 0x8765_4321)); // in the third GiB
    try std.testing.expectEqual(@as(?u64, 0xFEE0_0000), translate(memory, 0xFEE0_0000)); // local APIC
    const last = layout.identity_mapped - 1;
    try std.testing.expectEqual(@as(?u64, last), translate(memory, last));
    try std.testing.expectEqual(@as(?u64, null), translate(memory, layout.identity_mapped));
}

test "boot structures don't overlap" {
    try std.testing.expect(layout.pd + layout.pd_count * page_size + page_size <= layout.stack_top);
    try std.testing.expect(layout.stack_top <= layout.zero_page);
    try std.testing.expect(layout.zero_page + page_size <= layout.cmdline);
    try std.testing.expect(layout.zero_page + page_size <= layout.code);
    try std.testing.expect(gdt_entries.len * 8 <= page_size);
}

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
