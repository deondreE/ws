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
    "lpj=5000000 " ++ // skip delay-loop calibration
    "tsc=reliable " ++ // trust the CPU's timestamp counter
    "panic=-1 reboot=t"; // on panic, reset the CPU at once so ws can report it

/// Added when the hypervisor can't imitate the local APIC, so Linux
/// doesn't go looking for one.
pub const no_local_apic_option = "nolapic";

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
        .cmdline_size = read(u32, file, header.cmdline_size),
    };
}

pub const LoadError = error{ NotEnoughMemory, CommandLineTooLong };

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
pub fn load(memory: []u8, kernel: Kernel, cmdline: []const u8) LoadError!boot.Start {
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

    // 4. Where the CPU starts.
    return .{ .entry = load_address + entry_offset_64, .rsi = boot.layout.zero_page };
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

    const start = try load(memory, kernel, "console=ttyS0");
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
}

test "load refuses a VM that's too small" {
    const file = try fakeKernel(std.testing.allocator);
    defer std.testing.allocator.free(file);
    const kernel = try parse(file);
    var memory: [64 * 1024]u8 = undefined;
    try std.testing.expectError(error.NotEnoughMemory, load(&memory, kernel, ""));
}
