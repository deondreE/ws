//! Loading a Linux kernel with the 64-bit boot protocol.
//!
//! A kernel file ("bzImage", usually called vmlinuz) has two parts:
//!
//!   [ boot sector + setup code ][ protected-mode kernel ..................... ]
//!     (setup_sects+1) * 512 bytes   compressed Linux plus its decompressor
//!
//! The first part is 16-bit code for old BIOS bootloaders. We skip it, but
//! it contains the "setup header" at offset 0x1F1: a table describing the
//! kernel, which the bootloader reads and fills in.
//!
//! The 64-bit boot protocol (Documentation/arch/x86/boot.rst) then asks us to:
//!
//!   1. load the protected-mode kernel into memory
//!   2. fill in a 4 KiB "zero page" (struct boot_params) with the setup
//!      header, a pointer to the command line, and a memory map (e820)
//!   3. start the CPU in 64-bit mode with GDT selectors 0x10/0x18
//!      (boot.zig does that), interrupts off, RSI = zero page address,
//!      at the kernel's load address + 0x200
//!
//! From there Linux decompresses itself and boots.

const std = @import("std");
const boot = @import("boot.zig");

/// Offsets inside the setup header. They are the same in the kernel file and
/// in the zero page, because the header is copied there byte for byte.
const header = struct {
    const start = 0x1F1;
    const setup_sects = 0x1F1; // u8: size of the 16-bit part, in 512-byte sectors, minus one
    const boot_flag = 0x1FE; // u16: 0xAA55
    const jump = 0x200; // 2 bytes; the second one says where the header ends
    const magic = 0x202; // "HdrS"
    const version = 0x206; // u16: boot protocol version, e.g. 0x020F = 2.15
    const type_of_loader = 0x210; // u8: which bootloader we are
    const ramdisk_image = 0x218; // u32: where the initramfs is (new in 0.3)
    const ramdisk_size = 0x21C; // u32: how big it is
    const initrd_addr_max = 0x22C; // u32: highest address the initramfs may end at
    const cmd_line_ptr = 0x228; // u32: address of the command line
    const relocatable_kernel = 0x234; // u8: can be loaded at other addresses
    const xloadflags = 0x236; // u16: bit 0 = has the 64-bit entry point
    const cmdline_size = 0x238; // u32: longest command line, excluding the 0
    const pref_address = 0x258; // u64: where the kernel would like to be loaded
    const init_size = 0x260; // u32: memory the kernel needs to decompress and start
};

/// Offsets in the zero page outside the setup header.
const zero_page = struct {
    const size = 4096;
    const ext_ramdisk_image = 0x0C0; // u32: high 32 bits of the initramfs address
    const ext_ramdisk_size = 0x0C4; // u32: high 32 bits of its size
    const ext_cmd_line_ptr = 0x0C8; // u32: high 32 bits of the command-line address
    const e820_entries = 0x1E8; // u8: number of memory-map entries
    const e820_table = 0x2D0; // array of 20-byte entries
};

const minimum_version = 0x020C; // 2.12: first version with the 64-bit entry point
const xlf_kernel_64: u16 = 1 << 0;
const loader_id_undefined: u8 = 0xFF; // "an unregistered bootloader", as the protocol asks
const entry_offset_64 = 0x200;
const default_load_address: u64 = 0x10_0000; // 1 MiB, for kernels that can't move

/// A sensible default: send everything to the serial console, start as
/// early as possible, and avoid hardware ws doesn't imitate yet.
pub const default_cmdline =
    "console=ttyS0 " ++ // the kernel log goes to COM1
    "earlyprintk=serial,ttyS0,115200 " ++ // ...including the earliest messages
    "nokaslr " ++ // load at a predictable address
    "noapic " ++ // no I/O APIC (the board-level interrupt router) yet
    "i8042.nokbd i8042.noaux " ++ // no PS/2 keyboard or mouse: don't probe for them
    "lpj=5000000 " ++ // skip delay-loop calibration
    "tsc=reliable " ++ // trust the CPU's timestamp counter
    "panic=-1 reboot=t"; // on panic, reset the CPU at once so ws can report it

/// Added when running a command (new in 0.4): only emergencies from the
/// kernel, so the terminal shows the command's own output, like Docker.
pub const quiet_option = "quiet loglevel=1";

/// Added when the hypervisor can't imitate the local APIC, so Linux
/// doesn't go looking for one.
pub const no_local_apic_option = "nolapic";

/// Added with the CPU's timestamp-counter speed in kHz (new in 0.3).
///
/// Linux normally measures that speed against the PC timer chip, but its
/// measurement expects each read of the timer to take a few microseconds.
/// In a VM every read is a trip out of the guest to ws and back, so the
/// measurement fails ("tsc: Unable to calibrate against PIT"). The
/// hypervisor knows the speed, so ws passes it on. Kernels from mid-2020
/// onward (5.8+) understand this option; older ones ignore it.
pub const tsc_option = "tsc_early_khz=";

pub const ParseError = error{
    FileTooSmall,
    NotABzImage,
    ProtocolTooOld,
    No64BitEntryPoint,
};

/// What we learn from the kernel file before loading it.
pub const Kernel = struct {
    file: []const u8,
    version: u16,
    /// Byte range of the setup header in the file.
    header_end: usize,
    /// Where the protected-mode kernel starts in the file.
    kernel_offset: usize,
    relocatable: bool,
    pref_address: u64,
    init_size: u32,
    initrd_addr_max: u32,
    cmdline_size: u32,

    pub fn protectedModeKernel(self: Kernel) []const u8 {
        return self.file[self.kernel_offset..];
    }

    /// Where we'll put the protected-mode kernel.
    pub fn loadAddress(self: Kernel) u64 {
        return if (self.relocatable) self.pref_address else default_load_address;
    }

    /// RAM the VM needs: the kernel plus the room it decompresses into.
    pub fn memoryNeeded(self: Kernel) u64 {
        const image_size = self.protectedModeKernel().len;
        return self.loadAddress() + @max(self.init_size, image_size);
    }

    pub fn versionMajor(self: Kernel) u8 {
        return @truncate(self.version >> 8);
    }

    pub fn versionMinor(self: Kernel) u8 {
        return @truncate(self.version);
    }
};

/// Reads and checks the setup header.
pub fn parse(file: []const u8) ParseError!Kernel {
    if (file.len < header.init_size + 4) return error.FileTooSmall;
    if (read(u16, file, header.boot_flag) != 0xAA55) return error.NotABzImage;
    if (!std.mem.eql(u8, file[header.magic..][0..4], "HdrS")) return error.NotABzImage;

    const version = read(u16, file, header.version);
    if (version < minimum_version) return error.ProtocolTooOld;
    if (read(u16, file, header.xloadflags) & xlf_kernel_64 == 0) return error.No64BitEntryPoint;

    // A setup_sects of 0 means 4, for historical reasons.
    var setup_sects: usize = file[header.setup_sects];
    if (setup_sects == 0) setup_sects = 4;
    const kernel_offset = (setup_sects + 1) * 512;
    if (kernel_offset >= file.len) return error.FileTooSmall;

    return .{
        .file = file,
        .version = version,
        .header_end = header.magic + @as(usize, file[header.jump + 1]),
        .kernel_offset = kernel_offset,
        .relocatable = file[header.relocatable_kernel] != 0,
        .pref_address = read(u64, file, header.pref_address),
        .init_size = read(u32, file, header.init_size),
        .initrd_addr_max = read(u32, file, header.initrd_addr_max),
        .cmdline_size = read(u32, file, header.cmdline_size),
    };
}

pub const LoadError = error{ NotEnoughMemory, CommandLineTooLong };

pub const LoadOptions = struct {
    cmdline: []const u8,
    /// A startup file system (initramfs.zig builds one), or null for none.
    initrd: ?[]const u8 = null,
    /// Or one the caller already put in guest memory, at an address from
    /// `initrdAddress` (0.4.3: --copy reads cached files straight there).
    initrd_placed: ?Placed = null,
};

pub const Placed = struct { address: u64, size: u64 };

/// One region of the memory map we give Linux.
pub const MemoryRegion = struct {
    start: u64,
    size: u64,
    kind: enum(u32) { ram = 1, reserved = 2 },
};

/// The memory map, as a PC BIOS would report it: RAM below the legacy
/// 640 KiB limit, a hole for old video and BIOS memory, then RAM from
/// 1 MiB to the end.
pub fn memoryMap(memory_size: u64) [2]MemoryRegion {
    const low_ram_end = 0x9_FC00; // where a PC's extended BIOS data area starts
    const high_ram_start = 0x10_0000;
    return .{
        .{ .start = 0, .size = low_ram_end, .kind = .ram },
        .{ .start = high_ram_start, .size = memory_size - high_ram_start, .kind = .ram },
    };
}

/// Loads `kernel` into guest memory with `cmdline`, and returns where and
/// how to start the CPU.
pub fn load(memory: []u8, kernel: Kernel, options: LoadOptions) LoadError!boot.Start {
    const cmdline = options.cmdline;
    if (kernel.memoryNeeded() > memory.len) return error.NotEnoughMemory;
    if (cmdline.len > kernel.cmdline_size) return error.CommandLineTooLong;

    // 1. The protected-mode kernel.
    const load_address = kernel.loadAddress();
    const image = kernel.protectedModeKernel();
    @memcpy(memory[@intCast(load_address)..][0..image.len], image);

    // 2. The command line, 0-terminated.
    const cmdline_dest = memory[@intCast(boot.layout.cmdline)..][0 .. cmdline.len + 1];
    @memcpy(cmdline_dest[0..cmdline.len], cmdline);
    cmdline_dest[cmdline.len] = 0;

    // 3. The zero page: all zeros, then the setup header copied from the
    //    file, then the fields a bootloader fills in.
    const page = memory[@intCast(boot.layout.zero_page)..][0..zero_page.size];
    @memset(page, 0);
    @memcpy(page[header.start..kernel.header_end], kernel.file[header.start..kernel.header_end]);

    page[header.type_of_loader] = loader_id_undefined;
    write(u32, page, header.cmd_line_ptr, @truncate(boot.layout.cmdline));
    write(u32, page, zero_page.ext_cmd_line_ptr, @truncate(boot.layout.cmdline >> 32));

    const regions = memoryMap(memory.len);
    page[zero_page.e820_entries] = regions.len;
    for (regions, 0..) |region, i| {
        const entry = zero_page.e820_table + i * 20;
        write(u64, page, entry, region.start);
        write(u64, page, entry + 8, region.size);
        write(u32, page, entry + 16, @backingInt(region.kind));
    }

    // 4. The initramfs, if any: as high in RAM as allowed, out of the way of
    //    the kernel as it decompresses itself.
    if (options.initrd) |initrd| {
        const address = try initrdAddress(memory.len, kernel, initrd.len);
        @memcpy(memory[@intCast(address)..][0..initrd.len], initrd);
        write(u32, page, header.ramdisk_image, @truncate(address));
        write(u32, page, header.ramdisk_size, @truncate(initrd.len));
        write(u32, page, zero_page.ext_ramdisk_image, @truncate(address >> 32));
        write(u32, page, zero_page.ext_ramdisk_size, @truncate(@as(u64, initrd.len) >> 32));
    }

    if (options.initrd_placed) |placed| {
        write(u32, page, header.ramdisk_image, @truncate(placed.address));
        write(u32, page, header.ramdisk_size, @truncate(placed.size));
        write(u32, page, zero_page.ext_ramdisk_image, @truncate(placed.address >> 32));
        write(u32, page, zero_page.ext_ramdisk_size, @truncate(placed.size >> 32));
    }

    // 5. Where the CPU starts.
    return .{ .entry = load_address + entry_offset_64, .rsi = boot.layout.zero_page };
}

/// Where to put an initramfs of `size` bytes: the highest page-aligned
/// address where it ends below both the end of RAM and the kernel's
/// `initrd_addr_max` limit, and above the kernel's working area.
pub fn initrdAddress(memory_size: usize, kernel: Kernel, size: usize) LoadError!u64 {
    const limit = @min(@as(u64, memory_size), @as(u64, kernel.initrd_addr_max) + 1);
    if (size > limit) return error.NotEnoughMemory;
    const address = std.mem.alignBackward(u64, limit - size, 4096);
    if (address < kernel.memoryNeeded()) return error.NotEnoughMemory;
    return address;
}

fn read(comptime T: type, bytes: []const u8, offset: usize) T {
    return std.mem.readInt(T, bytes[offset..][0..@sizeOf(T)], .little);
}

fn write(comptime T: type, bytes: []u8, offset: usize, value: T) void {
    std.mem.writeInt(T, bytes[offset..][0..@sizeOf(T)], value, .little);
}

// ---------------------------------------------------------------------------
// Tests, using a fake kernel file with just a setup header.
// ---------------------------------------------------------------------------

fn fakeKernel(allocator: std.mem.Allocator) ![]u8 {
    const file = try allocator.alloc(u8, 8 * 512);
    @memset(file, 0);
    file[header.setup_sects] = 4;
    write(u16, file, header.boot_flag, 0xAA55);
    file[header.jump] = 0xEB;
    file[header.jump + 1] = 0x6A; // header ends at 0x202 + 0x6A = 0x26C
    @memcpy(file[header.magic..][0..4], "HdrS");
    write(u16, file, header.version, 0x020F);
    file[header.relocatable_kernel] = 1;
    write(u16, file, header.xloadflags, 0x7F);
    write(u32, file, header.cmdline_size, 0x7FF);
    write(u64, file, header.pref_address, 0x100_0000);
    write(u32, file, header.init_size, 0x40_0000);
    write(u32, file, header.initrd_addr_max, 0x7FFF_FFFF);
    file[5 * 512] = 0x90; // first byte of the "protected-mode kernel"
    return file;
}

test "parse reads the setup header" {
    const file = try fakeKernel(std.testing.allocator);
    defer std.testing.allocator.free(file);
    const kernel = try parse(file);
    try std.testing.expectEqual(@as(u8, 2), kernel.versionMajor());
    try std.testing.expectEqual(@as(u8, 15), kernel.versionMinor());
    try std.testing.expectEqual(@as(usize, 5 * 512), kernel.kernel_offset);
    try std.testing.expectEqual(@as(usize, 0x26C), kernel.header_end);
    try std.testing.expectEqual(@as(u64, 0x100_0000), kernel.loadAddress());
}

test "parse rejects files that aren't kernels" {
    var junk: [4096]u8 = @splat(0);
    try std.testing.expectError(error.NotABzImage, parse(&junk));
}

test "load fills in the zero page" {
    const file = try fakeKernel(std.testing.allocator);
    defer std.testing.allocator.free(file);
    const kernel = try parse(file);

    const memory = try std.testing.allocator.alloc(u8, 32 * 1024 * 1024);
    defer std.testing.allocator.free(memory);
    @memset(memory, 0);

    const start = try load(memory, kernel, .{ .cmdline = "console=ttyS0", .initrd = "INITRD" });
    try std.testing.expectEqual(@as(u64, 0x100_0200), start.entry);
    try std.testing.expectEqual(boot.layout.zero_page, start.rsi);

    const page = memory[boot.layout.zero_page..][0..zero_page.size];
    try std.testing.expectEqualStrings("HdrS", page[header.magic..][0..4]);
    try std.testing.expectEqual(loader_id_undefined, page[header.type_of_loader]);
    try std.testing.expectEqual(@as(u32, boot.layout.cmdline), read(u32, page, header.cmd_line_ptr));
    try std.testing.expectEqual(@as(u8, 2), page[zero_page.e820_entries]);
    try std.testing.expectEqual(@as(u64, 0x10_0000), read(u64, page, zero_page.e820_table + 20));
    try std.testing.expectEqualStrings("console=ttyS0", std.mem.sliceTo(memory[boot.layout.cmdline..], 0));
    try std.testing.expectEqual(@as(u8, 0x90), memory[0x100_0000]);

    // The initramfs sits at the top of the 32 MiB, page-aligned.
    const initrd_at = read(u32, page, header.ramdisk_image);
    try std.testing.expectEqual(@as(u32, 32 * 1024 * 1024 - 4096), initrd_at);
    try std.testing.expectEqual(@as(u32, 6), read(u32, page, header.ramdisk_size));
    try std.testing.expectEqualStrings("INITRD", memory[initrd_at..][0..6]);
}

test "load refuses a VM that's too small" {
    const file = try fakeKernel(std.testing.allocator);
    defer std.testing.allocator.free(file);
    const kernel = try parse(file);
    var memory: [64 * 1024]u8 = undefined;
    try std.testing.expectError(error.NotEnoughMemory, load(&memory, kernel, .{ .cmdline = "" }));
}

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
