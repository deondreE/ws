//! Minimal bindings for the Windows Hypervisor Platform (WHP).
//!
//! WHP is the hypervisor API built into Windows. It lives in
//! WinHvPlatform.dll, which only exists when the optional Windows feature
//! "Windows Hypervisor Platform" is turned on. So instead of linking the DLL
//! at build time (which would make ws.exe refuse to start without it), we
//! load it at run time and print a helpful message if it's missing.
//!
//! Every layout below mirrors winhvplatformdefs.h. The `comptime` blocks at
//! the bottom make the compiler check the sizes against Microsoft's
//! C_ASSERTs, so a typo here becomes a build error instead of a crash.

const std = @import("std");
const kernel32 = @import("kernel32.zig");

pub const HRESULT = i32;

pub const Partition = *opaque {};

pub const CapabilityCode = enum(u32) {
    hypervisor_present = 0x0000_0000,
    /// A 64-bit set of feature flags; see `Features`.
    features = 0x0000_0001,
    /// How fast the guest's timestamp counter (TSC) ticks, in Hz.
    processor_clock_frequency = 0x0000_1004,
    _,
};

pub const PartitionProperty = enum(u32) {
    processor_count = 0x0000_1fff,
    /// Let the hypervisor imitate each CPU's local interrupt controller.
    local_apic_emulation_mode = 0x0000_1005,
    _,
};

/// The first bits of the `features` capability (WHV_CAPABILITY_FEATURES).
pub const Features = packed struct(u64) {
    partial_unmap: bool,
    local_apic_emulation: bool,
    xsave: bool,
    dirty_page_tracking: bool,
    rest: u60,
};

/// Which interrupt controller the hypervisor imitates for each CPU.
pub const LocalApicMode = enum(u32) {
    none = 0,
    /// The classic local APIC, reached through memory at 0xFEE00000.
    xapic = 1,
    x2apic = 2,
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
    // Task register and descriptor table registers
    tr = 0x19,
    gdtr = 0x1B,
    // Control registers: they switch CPU modes and features on and off
    cr0 = 0x1C,
    cr3 = 0x1E,
    cr4 = 0x1F,
    // Extended Feature Enable Register: holds the "long mode" switch
    efer = 0x2001,
    // Interrupt delivery (new in 0.3)
    /// Without the hypervisor's local APIC: the interrupt to deliver next.
    pending_interruption = 0x8000_0000,
    /// With the local APIC: an interrupt to hand to the CPU as soon as it can take one.
    pending_event = 0x8000_0002,
    /// Ask for an `x64_interrupt_window` exit when the CPU can take one.
    deliverability_notifications = 0x8000_0004,
    /// Wether the CPU is asleep in `hlt` (see `Activity State`).
    internal_activity_state = 0x8000_0005,
    _,
};

/// The attribute bits of a segment, as the hypervisor stores them.
pub const SegmentAttributes = packed struct(u16) {
    /// For code: 0xB = execute/read, accessed. For data: 0x3 = read/write, accessed.
    segment_type: u4,
    /// true for code and data segments, false for system segments.
    non_system: bool,
    /// Privilege level: 0 = kernel, 3 = user.
    privilege_level: u2,
    present: bool,
    reserved: u4 = 0,
    available: bool = false,
    /// Code segment runs 64-bit instructions.
    long: bool,
    /// 32-bit default operand size. Must be false when `long` is true.
    default_32bit: bool,
    /// Limit counts 4 KiB pages instead of bytes.
    granularity_4k: bool,
};

/// A segment register as seen by the hypervisor.
pub const SegmentRegister = extern struct {
    base: u64,
    limit: u32,
    selector: u16,
    attributes: SegmentAttributes,
};

/// Where a descriptor table (such as the GDT) lives in guest memory.
pub const TableRegister = extern struct {
    pad: [3]u16 = .{ 0, 0, 0 },
    /// Size of the table in bytes, minus one.
    limit: u16,
    base: u64,
};

/// A value for the `pending_event` register: deliver interrupt `vector`
/// as if the classic interrupt controller (8259 PIC) had signalled it
pub fn extIntEvent(vector: u8) RegisterValue {
    const event_pending: u64 = 1;
    const type_ext_int: u64 = 5; // WHvX64PendingEventExtInt
    return low64(event_pending | (type_ext_int << 1) | (@as(u64, vector) << 8));
}

/// A value for the `pending_interruption` register (used when the local
/// APIC is off): deliver external interrupt `vector`.
pub fn pendingInterruption(vector: u8) RegisterValue {
    const pending: u64 = 1; // type 0 = external interrupt
    return low64(pending | (@as(u64, vector) << 16));
}

/// The `internal_acitivity_state` register (WHV_INTERNAL_ACTIVITY_REGISTER)
pub const ActivityState = packed struct(u64) {
    startup_suspend: bool,
    /// The CPU executed `hlt` and sleeps until an interrupt wakes it.
    halt_suspend: bool,
    idle_startup: bool,
    reserved: u61,
};

pub fn interruptNotification() RegisterValue {
    return low64(1 << 1);
}

/// A 128-bit register value with `value` in the low half and zeros above,
/// for registers whose upper half is reserved.
pub fn low64(value: u64) RegisterValue {
    var result: RegisterValue = .{ .reg128 = @splat(0) };
    result.reg64 = value;
    return result;
}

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

pub const ExitReason = enum(u32) {
    none = 0x0000_0000,
    memory_access = 0x0000_0001,
    x64_io_port_access = 0x0000_0002,
    unrecoverable_exception = 0x0000_0004,
    invalid_vp_register_value = 0x0000_0005,
    unsupported_feature = 0x0000_0006,
    x64_interrupt_window = 0x0000_0007,
    x64_halt = 0x0000_0008,
    /// Only seen with level-triggered interrupts we inject; ws injects none.
    x64_apic_eoi = 0x0000_0009,
    x64_msr_access = 0x0000_1000,
    x64_cpuid = 0x0000_1001,
    exception = 0x0000_1002,
    canceled = 0x0000_2001,
    _,
};

/// CPU state captured at every exit.
pub const VpExitContext = extern struct {
    execution_state: u16,
    /// Low 4 bits: length of the instruction that caused the exit.
    /// High 4 bits: CR8.
    instruction_length_and_cr8: u8,
    reserved: u8,
    reserved2: u32,
    cs: SegmentRegister,
    rip: u64,
    rflags: u64,

    pub fn instructionLength(self: VpExitContext) u4 {
        return @truncate(self.instruction_length_and_cr8);
    }

    /// An interrupt we handed over hasn't been delivered yet.
    pub fn interruptionPending(self: VpExitContext) bool {
        return self.execution_state & (1 << 6) != 0;
    }
};

/// Details of an `in`/`out` instruction the guest executed.
pub const IoPortAccessContext = extern struct {
    instruction_byte_count: u8,
    reserved: [3]u8,
    instruction_bytes: [16]u8,
    /// Bit 0: is_write. Bits 1-3: access size in bytes. Bit 4: string op.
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

    /// `ins`/`outs`: copies a block between memory and the port.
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

    WHvDeleteVirtualProcessor: *const fn (
        partition: Partition,
        vp_index: u32,
    ) callconv(.winapi) HRESULT,

    WHvRunVirtualProcessor: *const fn (
        partition: Partition,
        vp_index: u32,
        exit_context: *RunVpExitContext,
        exit_context_size: u32,
    ) callconv(.winapi) HRESULT,

    /// Safe to call from another thread: makes a running
    /// WHvRunVirtualProcessor return with exit reason `canceled`.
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
    const module = kernel32.LoadLibraryExW(dll_name, null, kernel32.LOAD_LIBRARY_SEARCH_SYSTEM32) orelse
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
/// Asks the hypervisor how fast the guest's timestamp counter runs (Hz).
pub fn processorClockFrequency(api: *const Api) error{WhpCallFailed}!u64 {
    var hz: u64 = 0;
    try check(api.WHvGetCapability(.processor_clock_frequency, &hz, @sizeOf(u64), null), "WHvGetCapability(clock frequency)");
    return hz;
}

/// Asks the hypervisor which optional features it has.
pub fn features(api: *const Api) error{WhpCallFailed}!Features {
    var value: Features = @bitCast(@as(u64, 0));
    try check(api.WHvGetCapability(.features, &value, @sizeOf(Features), null), "WHvGetCapability(features)");
    return value;
}

pub fn check(hr: HRESULT, comptime what: []const u8) error{WhpCallFailed}!void {
    if (hr >= 0) return;
    const code: u32 = @bitCast(hr);
    std.debug.print("error: {s} failed with HRESULT 0x{x:0>8}\n", .{ what, code });
    return error.WhpCallFailed;
}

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
    std.debug.assert(@as(u64, @bitCast(ActivityState{ .startup_suspend = false, .halt_suspend = true, .idle_startup = false, .reserved = 0 })) == 2);
}

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
