//! Every layout below mirrors winhvplatformdefs.h. The `comptime` blocks at
//! the bottom make the compiler check the sizes against Microsoft's
//! C_ASSERTs, so a typo here becomes a build error instead of a crash.
//! Handwritten be nice!

const std = @import("std");

///Windows Error code. Negative means failure.
pub const HRESULT = i32;

/// Opaque handle to a WM ("partition" in Hyper-V terms);
pub const Partition = *opaque {};

pub const CapabilityCode = enum(u32) {
    hypervisor_present = 0x0000_0000,
    _,
};

pub const PartitionProperty = enum(u32) {
    processor_count = 0x0000_1fff,
    _,
};

pub const MapGpaFlags = struct {
    pub const read: u32 = 0x1;
    pub const write: u32 = 0x2;
    pub const execute: u32 = 0x4;
};

/// The x64 registers we touch. WHP has hundreds more.
pub const Register = enum(u32) {
    rax = 0x00,
    rdx = 0x02,
    rsp = 0x04,
    rsi = 0x06,
    rip = 0x10,
    rflags = 0x11,
    // Segment registers
    es = 0x12,
    cs = 0x13,
    ss = 0x14,
    ds = 0x15,
    fs = 0x16,
    gs = 0x17,
    // Task register and descriptor table registers.
    tr = 0x19,
    gdtr = 0x1B,
    // Control registers: they switch CPU modes and features on and off.
    cr0 = 0x1C,
    cr3 = 0x1E,
    cr4 = 0x1F,
    // Extended Feature Enable Register: hold the "long mode" switch.
    efer = 0x2001,
    _,
};

/// The attribute bits of a segment, as the hypervisor stores them.
/// These are the same bits as in a GDT entry (see `boot.zig`), packed into,
/// 16 bits. `packed struct` lets us name each bit instead of using masks as layed out here: https://learn.microsoft.com/en-us/virtualization/hyper-v-on-windows/tlfs/datatypes/hv_x64_segment_register.
pub const SegmentAttributes = packed struct(u16) {
    /// For code: 0xB = execute/read. For data: 0x3 = read/write, accessed.
    segment_type: u4,
    /// true for code and data segments, false for system segments.
    non_system: bool,
    /// Privilege level: 0 = kernel, 3 = user.
    privilege_lvel: u2,
    present: bool,
    reserved: u4 = 0,
    available: bool = false,
    /// Code segment runs 64-bit instructions.
    long: bool,
    /// 32 bit default operand size. Must be false when `long` is true.
    default_32bit: bool,
    /// Limit counts 4 KiB pages instrea of bytes.
    granularity_4k: bool,
};

/// A segment register as see by the hypervisor (base, limit, selector
/// and packed attribute bits).
pub const SegmentRegister = extern struct {
    base: u64,
    limit: u32,
    selector: u16,
    attributes: SegmentAttributes,
};

/// Where a descriptor table (such as GDT) lives in guest memory.
pub const TableRegister = extern struct {
    pad: [3]u16 = .{ 0, 0, 0 },
    /// Size of the table in bytes, minus one.
    limit: u16,
    base: u64,
};

/// One register value. Always 16 bytes and 16-byte aligned.
pub const RegisterValue = extern union {
    reg128: [16]u8 align(16),
    reg64: u64,
    reg32: u32,
    reg16: u16,
    reg8: u8,
    segment: SegmentRegister,
    table: TableRegister,
};

// ----------------------------------------------
// VM exists: why WHvRunVirtualProcessor returned
// ----------------------------------------------

pub const ExitReason = enum(u32) {
    none = 0x0000_0000,
    memory_access = 0x0000_0001,
    x64_io_port_access = 0x0000_0002,
    unrecoverable_exception = 0x0000_0004,
    invalid_vp_register_value = 0x0000_0005,
    x64_interrupt_window = 0x0000_0006,
    x64_halt = 0x000_0008,
    x64_msr_access = 0x000_1000,
    exception = 0x0000_1002,
    canceled = 0x0000_2001,
    _,
};

/// CPU state captured at every exit.
pub const VpExitContext = extern struct {
    execution_state: u16,
    /// Low 4 bits: length of the instruction that caused the exit.
    /// High 4 bits: CR8.
    instruction_lenght_and_cr8: u8,
    reserved: u8,
    reserved2: u32,
    cs: SegmentRegister,
    rip: u64,
    rflags: u64,

    pub fn instructionLength(self: VpExitContext) u4 {
        return @truncate(self.instruction_lenght_and_cr8);
    }
};

/// Details of an `in`/`out` instruction the guest executed.
pub const IoPortAccessContext = extern struct {
    instruction_byte_count: u8,
    reserved: [3]u8,
    instruction_bytes: [16]u8,
    /// Bit 0: is_write. Bits 1-3: access size in bytes.
    access_info: u32,
    port_number: u16,
    reserved2: [3]u16,
    rax: u64,
    rcx: u64,
    rsi: u64,
    rdi: u64,
    ds: SegmentRegister,
    es: SegmentRegister,

    pub fn isWrite(self: IoPortAccessContext) bool {
        return self.access_info & 1 == 1;
    }

    pub fn accessSize(self: IoPortAccessContext) u3 {
        return @truncate(self.access_info >> 1);
    }

    pub fn isStringOp(self: IoPortAccessContext) bool {
        return self.access_info & (1 << 4) != 0;
    }
};

pub const MemoryAccessContext = extern struct {
    instruction_byte_count: u8,
    reserved: [3]u8,
    instruction_bytes: [16]u8,
    access_info: u32,
    gpa: u64,
    gva: u64,
};

pub const RunVpExitContext = extern struct {
    exit_reason: ExitReason,
    reserved: u32,
    vp_context: VpExitContext,
    details: extern union {
        io_port_access: IoPortAccessContext,
        memory_access: MemoryAccessContext,
        raw: [22]u64,
    },
};

// ---------------------------------------------------------------------------
// The functions we use from WinHvPlatform.dll
// ---------------------------------------------------------------------------

/// Each field name is the exact name the DLL exports. `load` walks these
/// fields at compile time and looks each one up, so adding a WHP function
/// is a one-line change here.
pub const Api = struct {
    WHvGetCapability: *const fn (
        code: CapabilityCode,
        buffer: *anyopaque,
        buffer_size: u32,
        written_size: ?*u32,
    ) callconv(.winapi) HRESULT,

    WHvCreatePartition: *const fn (partition: *Partition) callconv(.winapi) HRESULT,

    WHvSetupPartition: *const fn (partition: Partition) callconv(.winapi) HRESULT,

    WHvDeletePartition: *const fn (partition: Partition) callconv(.winapi) HRESULT,

    WHvSetPartitionProperty: *const fn (
        partition: Partition,
        code: PartitionProperty,
        buffer: *const anyopaque,
        buffer_size: u32,
    ) callconv(.winapi) HRESULT,

    WHvMapGpaRange: *const fn (
        partition: Partition,
        source: *anyopaque,
        guest_address: u64,
        size: u64,
        flags: u32,
    ) callconv(.winapi) HRESULT,

    WHvCreateVirtualProcessor: *const fn (
        partition: Partition,
        vp_index: u32,
        flags: u32,
    ) callconv(.winapi) HRESULT,

    WHvDeleteVirtualProcessor: *const fn (partition: Partition, vp_index: u32) callconv(.winapi) HRESULT,

    WHvRunVirtualProcessor: *const fn (
        partition: Partition,
        vp_index: u32,
        exit_context: *RunVpExitContext,
        exit_context_size: u32,
    ) callconv(.winapi) HRESULT,

    WHvCancelRunVirtualProcessor: *const fn (
        partition: Partition,
        vp_index: u32,
        flags: u32,
    ) callconv(.winapi) HRESULT,

    WHvGetVirtualProcessorRegisters: *const fn (
        partition: Partition,
        vp_index: u32,
        names: [*]const Register,
        count: u32,
        values: [*]RegisterValue,
    ) callconv(.winapi) HRESULT,

    WHvSetVirtualProcessorRegisters: *const fn (
        partition: Partition,
        vp_index: u32,
        names: [*]const Register,
        count: u32,
        values: [*]const RegisterValue,
    ) callconv(.winapi) HRESULT,
};

pub const LoadError = error{ WhpNotInstalled, WhpFunctionMissing };

/// Loads WinHvPlatform.dll from System32 and resolves every function in `Api`.
pub fn load() LoadError!Api {
    const dll_name = std.unicode.utf8ToUtf16LeStringLiteral("WinHvPlatform.dll");
    const module = kernel32.LoadLibraryExW(dll_name, null, kernel32.LOAD_LIBRARY_SEARCH) orelse
        return error.WhpNotInstalled;

    var api: Api = undefined;
    inline for (@typeInfo(Api).@"struct".field_names) |name| {
        const proc = kernel32.GetProcAddress(module, name) orelse
            return error.WhpFunctionMissing;
        @field(api, name) = @ptrCast(@alignCast(proc));
    }
    return api;
}

/// Turns a failed HRESULT into a Zig error, printing which call failed.
pub fn check(hr: HRESULT, comptime what: []const u8) error{WhpCallFailed}!void {
    if (hr >= 0) return;
    const code: u32 = @bitCast(hr);
    std.debug.print("error: {s} failed with HRESULT 0x{x:0>8}\n", .{ what, code });
    return error.WhpCallFailed;
}

// ---------------------------------------------------------------------------
// The few kernel32 functions we need. Declared by hand: no C headers, no libc.
// ---------------------------------------------------------------------------

pub const kernel32 = struct {
    pub const LOAD_LIBRARY_SEARCH: u32 = 0x0000_0800;
    pub const MEM_COMMIT: u32 = 0x0000_1000;
    pub const MEM_RESERVE: u32 = 0x0000_2000;
    pub const MEM_RELEASE: u32 = 0x0000_8000;
    pub const PAGE_READWRITE: u32 = 0x04;

    pub extern "kernel32" fn LoadLibraryExW(
        name: [*:0]const u16,
        reserved: ?*anyopaque,
        flags: u32,
    ) callconv(.winapi) ?*anyopaque;

    pub extern "kernel32" fn GetProcAddress(
        module: *anyopaque,
        name: [*:0]const u8,
    ) callconv(.winapi) ?*const anyopaque;

    pub extern "kernel32" fn VirtualAlloc(
        address: ?*anyopaque,
        size: usize,
        allocation_type: u32,
        protect: u32,
    ) callconv(.winapi) ?*anyopaque;

    pub extern "kernel32" fn VirtualFree(
        address: *anyopaque,
        size: usize,
        free_type: u32,
    ) callconv(.winapi) c_int;
};

// ---------------------------------------------------------------------------
// Layout checks, copied from the C_ASSERTs in winhvplatformdefs.h
// ---------------------------------------------------------------------------

comptime {
    std.debug.assert(@sizeOf(SegmentRegister) == 16);
    std.debug.assert(@sizeOf(TableRegister) == 16);
    std.debug.assert(@sizeOf(RegisterValue) == 16);
    std.debug.assert(@alignOf(RegisterValue) == 16);
    std.debug.assert(@sizeOf(VpExitContext) == 40);
    std.debug.assert(@sizeOf(IoPortAccessContext) == 96);
    std.debug.assert(@sizeOf(MemoryAccessContext) == 40);
    std.debug.assert(@sizeOf(RunVpExitContext) == 224);
    std.debug.assert(@offsetOf(RunVpExitContext, "details") == 48);
}
