//! A tiny virtual machine monitor (VMM) on top of WHP.
//!
//! The lifecycle of every VM, however big, is the same five steps:
//!   1. create a partition (an empty VM)
//!   2. give it memory (host pages mapped at guest physical addresses)
//!   3. create a virtual CPU and set its registers
//!   4. run the CPU until it exits, handle the exit, repeat
//!   5. tear everything down

const std = @import("std");
const boot = @import("boot.zig");
const whp = @import("whp.zig");

pub const Vm = struct {
    api: *const whp.Api,
    partition: whp.Partition,
    memory: []u8,

    const vp_index = 0;

    /// Steps 1-3: an empty VMwith `memory_size` bytes of RAM and one CPU.
    pub fn create(api: *const whp.Api, memory_size: usize) !Vm {
        // Partition
        var partition: whp.Partition = undefined;
        try whp.check(api.WHvCreatePartition(&partition), "WHvCreatePartition");
        errdefer _ = api.WHvDeletePartition(partition);

        const cpu_count: u32 = 1;
        try whp.check(api.WHvSetPartitionProperty(partition, .processor_count, &cpu_count, @sizeOf(u32)), "WHvSetPartitionProperty(processor_count)");
        try whp.check(api.WHvSetupPartition(partition), "WHvSetupPartition");

        const raw = whp.kernel32.VirtualAlloc(
            null,
            memory_size,
            whp.kernel32.MEM_COUNT | whp.kernel32.MEM_RESERVE,
            whp.kernel32.PAGE_READWRITE,
        ) orelse return error.OutOfMemory;
        errdefer _ = whp.kernel32.VirtualFree(raw, 0, whp.kernel32.MEM_RELEASE);

        try whp.check(api.WHvMapGpaRange(partition, raw, 0, memory_size, whp.MapGpaFlags.read | whp.MapGpaFlags.write | whp.MapGpaFlags.execute), "WHvMapGpaRange");

        try whp.check(api.WHvCreateVirtualProcessor(partition, vp_index, 0), "WHvCreateVirtualProcessor");

        const bytes: [*]u8 = @ptrCast(raw);
        return .{ .api = api, .partition = partition, .memory = bytes[0..memory_size] };
    }

    pub fn destroy(self: *Vm) void {
        _ = self.api.WHvDeleteVirtualProcessor(self.partition, vp_index);
        _ = self.api.WHvDeletePartition(self.partition);
        _ = whp.kernel32.VirtualFree(self.memory.ptr, 0, whp.kernel32.MEM_RELEASE);
        self.* = undefined;
    }

    /// Copies bytes into guest memory at a guest physical address.
    pub fn load(self: *Vm, guest_address: usize, bytes: []const u8) void {
        @memcpy(self.memory[guest_address..][0..bytes.len], bytes);
    }

    /// Points the CPU at `entry` in 16-bit real mode, with all segments at 0.
    pub fn setEntryPoint(self: *Vm, entry: u16) !void {
        // A fresh CPU starts like a pC at power-on: CS points at the BIOS
        // near the top of 4 GiB. We read the segment registers, keep their
        // attribute bits, and move them to address 0.
        const segments = [_]whp.Register{ .cs, .ds, .es, .ss };
        var values: [segments.len]whp.RegisterValue = undefined;
        try whp.check(self.api.WHvGetVirtualProcessorRegisters(self.partition, vp_index, &segments, segments.len, &values), "WHvGetVirtualProcessorRegisters");
        for (&values) |*value| {
            value.segment.base = 0;
            value.segment.selector = 0;
        }

        try whp.check(self.api.WHvSetVirtualProcessorRegisters(
            self.partition,
            vp_index,
            &segments,
            segments.len,
            &values,
        ), "WHvSetVirtualProcessorRegisters");

        try self.setRegister(.rip, entry);
        try self.setRegister(.rflags, 0x2); // bit 1 always set on x86
        try self.setRegister(.rsp, 0xFFF0);
    }

    pub fn setRegisters(self: *Vm, settings: []const boot.RegisterSetting) !void {
        const max = 32;
        std.debug.assert(settings.len <= max);
        var names: [max]whp.Register = undefined;
        var values: [max]whp.RegisterValue = undefined;
        for (settings, 0..) |setting, i| {
            names[i] = setting.name;
            values[i] = setting.value;
        }
        try whp.check(self.api.WHvSetVirtualProcessorRegisters(
            self.partition,
            vp_index,
            &names,
            @intCast(settings.len),
            &values,
        ), "WHvSetVirtualProcessorRegisters");
    }

    pub fn setRegister(self: *Vm, name: whp.Register, value: u64) !void {
        const names = [_]whp.Register{name};
        const values = [_]whp.RegisterValue{.{ .reg64 = value }};
        try whp.check(self.api.WHvSetVirtualProcessorRegisters(
            self.partition,
            vp_index,
            &names,
            1,
            &values,
        ), "WHvSetVirtualProcessorRegisters");
    }

    pub fn getRegister(self: *Vm, name: whp.Register) !u64 {
        const names = [_]whp.Register{name};
        var values: [1]whp.RegisterValue = undefined;
        try whp.check(self.api.WHvGetVirtualProcessorRegisters(
            self.partition,
            vp_index,
            &names,
            1,
            &values,
        ), "WHvGetVirtualProcessorRegisters");
        return values[0].reg64;
    }

    pub const RunOptions = struct {
        /// Bytes the guest writes here are printed (the serial console).
        serial_port: u16,
        ///A byte written here ends the run with that bytes as exit code.
        exit_port: u16,
        // Stop the guest if it runs longert than this.
        timeout: std.Io.Duration,
    };

    /// How a run ended.
    pub const Outcome = union(enum) {
        exited: u8,
        halted,
        timed_out,
    };

    pub const RunResult = struct {
        outcome: Outcome,
        elapsed: std.Io.Duration,
        exits: usize,
        bytes_from_guest: usize,
    };

    /// Everything the guest writes to `serial_port`
    /// goes to `out`. Returns when the guest executes `hlt`.
    pub fn run(self: *Vm, io: std.Io, out: *std.Io.Writer, options: RunOptions) !RunResult {
        var finished: std.Io.Event = .unset;
        var watchdog = try io.concurrent(watch, .{ self, io, &finished, options.timeout });
        defer {
            finished.set(io);
            watchdog.await(io);
        }

        const start = std.Io.Clock.Timestamp.now(io, .awake);
        var result: RunResult = .{ .outcome = undefined, .elapsed = undefined, .exits = 0, .bytes_from_guest = 0 };
        result.outcome = try self.runLoop(out, options, &result);
        result.elapsed = start.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw;
        return result;
    }

    fn watch(self: *Vm, io: std.Io, finished: *std.Io.Event, timeout: std.Io.Duration) void {
        finished.waitTimeout(io, .{ .duration = .{ .raw = timeout, .clock = .awake } }) catch |err| switch (err) {
            error.Timeout => _ = self.api.WHvCancelRunVirtualProcessor(self.partition, vp_index, 0),
            error.Canceled => {},
        };
    }

    fn runLoop(self: *Vm, out: *std.Io.Writer, options: RunOptions, result: *RunResult) !Outcome {
        while (true) {
            var exit: whp.RunVpExitContext = undefined;
            try whp.check(self.api.WHvRunVirtualProcessor(
                self.partition,
                vp_index,
                &exit,
                @sizeOf(whp.RunVpExitContext),
            ), "WHvRunVirtualProcessor");
            result.exits += 1;

            switch (exit.exit_reason) {
                .x64_io_port_access => {
                    const port = exit.details.io_port_access;
                    const byte: u8 = @truncate(port.rax);

                    if (port.isWrite() and port.port_number == options.exit_port) {
                        return .{ .exited = byte };
                    }
                    if (port.isWrite() and port.port_number == options.serial_port) {
                        try out.writeByte(byte);
                        try out.flush();
                        result.bytes_from_guest += 1;
                    }

                    const next = exit.vp_context.rip + exit.vp_context.instructionLength();
                    try self.setRegister(.rip, next);
                },
                .x64_halt => return .halted,
                .canceled => return .timed_out,
                else => {
                    const name = std.enums.tagName(whp.ExitReason, exit.exit_reason) orelse "unknown";
                    std.debug.print(
                        "error: unexpected VM exit {s} (0x{x}) at RIP 0x{x}\n",
                        .{ name, @backingInt(exit.exit_reason), exit.vp_context.rip },
                    );
                    return error.UnexpectedExit;
                },
            }
        }
    }
};
