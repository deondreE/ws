//! A tiny virtual machine monitor (VMM) on top of WHP.
//!
//! The lifecycle of every VM, however big, is the same five steps:
//!   1. create a partition (an empty VM)
//!   2. give it memory (host pages mapped at guest physical addresses)
//!   3. create a virtual CPU and set its registers
//!   4. run the CPU until it exits, handle the exit, repeat
//!   5. tear everything down

const std = @import("std");
const whp = @import("whp.zig");
const kernel32 = @import("kernel32.zig");
const boot = @import("boot.zig");
const Devices = @import("devices.zig").Devices;

pub const Vm = struct {
    api: *const whp.Api,
    partition: whp.Partition,
    memory: []u8,
    /// The hypervisor imitates the CPU's interrupt controller (local APIC),
    /// including its timer. See `CreateOptions.local_apic`.
    local_apic: bool,

    const vp_index = 0;

    pub const CreateOptions = struct {
        memory_size: usize,
        /// Have the hypervisor imitate the local APIC: the per-CPU interrupt
        /// controller with a built-in timer. The guest then gets timer
        /// interrupts without any work from us, and the hypervisor puts an
        /// idle CPU (`hlt`) to sleep until the next one. Linux needs this to
        /// keep time; the small built-in programs don't.
        local_apic: bool = false,
    };

    /// Steps 1-3: an empty VM with RAM and one CPU.
    pub fn create(api: *const whp.Api, options: CreateOptions) !Vm {
        const memory_size = options.memory_size;
        // 1. Partition. Properties must be set before WHvSetupPartition.
        var partition: whp.Partition = undefined;
        try whp.check(api.WHvCreatePartition(&partition), "WHvCreatePartition");
        errdefer _ = api.WHvDeletePartition(partition);

        const cpu_count: u32 = 1;
        try whp.check(api.WHvSetPartitionProperty(
            partition,
            .processor_count,
            &cpu_count,
            @sizeOf(u32),
        ), "WHvSetPartitionProperty(processor_count)");
        if (options.local_apic) {
            const mode: whp.LocalApicMode = .xapic;
            try whp.check(api.WHvSetPartitionProperty(
                partition,
                .local_apic_emulation_mode,
                &mode,
                @sizeOf(whp.LocalApicMode),
            ), "WHvSetPartitionProperty(local_apic_emulation_mode)");
        }
        try whp.check(api.WHvSetupPartition(partition), "WHvSetupPartition");

        // 2. Memory. VirtualAlloc returns zeroed, page-aligned memory, which
        //    WHvMapGpaRange requires. The guest sees it at address 0.
        const raw = kernel32.VirtualAlloc(
            null,
            memory_size,
            kernel32.MEM_COMMIT | kernel32.MEM_RESERVE,
            kernel32.PAGE_READWRITE,
        ) orelse return error.OutOfMemory;
        errdefer _ = kernel32.VirtualFree(raw, 0, kernel32.MEM_RELEASE);

        try whp.check(api.WHvMapGpaRange(
            partition,
            raw,
            0,
            memory_size,
            whp.MapGpaFlags.read | whp.MapGpaFlags.write | whp.MapGpaFlags.execute,
        ), "WHvMapGpaRange");

        // 3. One virtual CPU.
        try whp.check(api.WHvCreateVirtualProcessor(partition, vp_index, 0), "WHvCreateVirtualProcessor");

        const bytes: [*]u8 = @ptrCast(raw);
        return .{
            .api = api,
            .partition = partition,
            .memory = bytes[0..memory_size],
            .local_apic = options.local_apic,
        };
    }

    /// Step 5.
    pub fn destroy(self: *Vm) void {
        _ = self.api.WHvDeleteVirtualProcessor(self.partition, vp_index);
        _ = self.api.WHvDeletePartition(self.partition);
        _ = kernel32.VirtualFree(self.memory.ptr, 0, kernel32.MEM_RELEASE);
        self.* = undefined;
    }

    /// Copies bytes into guest memory at a guest physical address.
    pub fn load(self: *Vm, guest_address: usize, bytes: []const u8) void {
        @memcpy(self.memory[guest_address..][0..bytes.len], bytes);
    }

    /// Sets many registers in one hypervisor call, such as the full list
    /// boot.longModeRegisters() returns.
    pub fn setRegisters(self: *Vm, settings: []const boot.RegisterSetting) !void {
        // WHP wants two parallel arrays: names and values.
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
        try self.setRegisters(&.{.{ .name = name, .value = .{ .reg64 = value } }});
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

    // -----------------------------------------------------------------------
    // Step 4: running the guest
    // -----------------------------------------------------------------------

    /// How a run ended.
    pub const Outcome = union(enum) {
        /// The guest wrote its exit code to the exit port.
        exited: u8,
        /// The guest executed `hlt` with interrupts off: it stopped for good.
        halted,
        /// The guest executed `hlt` with interrupts on, waiting for an
        /// interrupt (a timer tick, a key press...), and nothing can deliver
        /// one because the local APIC is off. It would wait forever.
        idle,
        /// The CPU hit an error it couldn't handle (a "triple fault") and
        /// reset. Linux does this on purpose to reboot after a panic, with
        /// the `reboot=t panic=-1` options.
        reset,
        /// The watchdog stopped the guest after the time limit.
        timed_out,
    };

    pub const RunResult = struct {
        outcome: Outcome,
        elapsed: std.Io.Duration,
        exits: usize,
        bytes_from_guest: usize,
        /// Where the guest was when the run ended.
        last_rip: u64,
    };

    /// Runs the guest until it exits, stops or times out. Port I/O goes to
    /// `devices`; console output goes to `out`.
    pub fn run(
        self: *Vm,
        io: std.Io,
        out: *std.Io.Writer,
        devices: *Devices,
        timeout: std.Io.Duration,
    ) !RunResult {
        // The watchdog runs concurrently with this function. Setting
        // `finished` tells it the guest ended on time; if the timeout
        // passes first, it cancels the virtual CPU instead.
        var finished: std.Io.Event = .unset;
        var watchdog = try io.concurrent(watch, .{ self, io, &finished, timeout });
        defer {
            finished.set(io);
            watchdog.await(io);
        }

        const start = std.Io.Clock.Timestamp.now(io, .awake);
        var result: RunResult = .{
            .outcome = undefined,
            .elapsed = undefined,
            .exits = 0,
            .bytes_from_guest = 0,
            .last_rip = 0,
        };
        result.outcome = try self.runLoop(io, start, out, devices, &result);
        result.elapsed = start.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw;
        return result;
    }

    /// The watchdog. Sleeps until the guest finishes or the timeout passes.
    fn watch(self: *Vm, io: std.Io, finished: *std.Io.Event, timeout: std.Io.Duration) void {
        finished.waitTimeout(io, .{ .duration = .{ .raw = timeout, .clock = .awake } }) catch |err| switch (err) {
            // Time's up: make WHvRunVirtualProcessor return `canceled`.
            error.Timeout => _ = self.api.WHvCancelRunVirtualProcessor(self.partition, vp_index, 0),
            error.Canceled => {},
        };
    }

    /// The exit-handling loop at the heart of every VMM.
    fn runLoop(
        self: *Vm,
        io: std.Io,
        start: std.Io.Clock.Timestamp,
        out: *std.Io.Writer,
        devices: *Devices,
        result: *RunResult,
    ) !Outcome {
        while (true) {
            var exit: whp.RunVpExitContext = undefined;
            // Runs guest code at full hardware speed until something needs us.
            try whp.check(self.api.WHvRunVirtualProcessor(
                self.partition,
                vp_index,
                &exit,
                @sizeOf(whp.RunVpExitContext),
            ), "WHvRunVirtualProcessor");
            result.exits += 1;
            result.last_rip = exit.vp_context.rip;

            switch (exit.exit_reason) {
                .x64_io_port_access => {
                    // Timer and clock chips need to know what time it is.
                    const elapsed = start.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw;
                    const now_ns: u64 = @intCast(@max(elapsed.toNanoseconds(), 0));
                    if (try self.handlePortAccess(exit, out, devices, now_ns, result)) |outcome| return outcome;
                },
                .x64_halt => {
                    const interrupts_on = exit.vp_context.rflags & boot.rflags.interrupts_enabled != 0;
                    if (!interrupts_on) return .halted;
                    // Waiting for an interrupt. With the hypervisor's local
                    // APIC, its timer will deliver one: just keep running.
                    // (Recent Windows versions handle this inside the
                    // hypervisor and never send this exit.)
                    if (self.local_apic) continue;
                    return .idle;
                },
                .x64_apic_eoi => {},
                .unrecoverable_exception => return .reset,
                .canceled => return .timed_out,
                .memory_access => {
                    const access = exit.details.memory_access;
                    std.debug.print(
                        "\nerror: guest touched memory that doesn't exist: address 0x{x} (RIP 0x{x})\n",
                        .{ access.gpa, exit.vp_context.rip },
                    );
                    return error.UnexpectedExit;
                },
                else => {
                    // tagName returns null for codes this file doesn't name yet.
                    const name = std.enums.tagName(whp.ExitReason, exit.exit_reason) orelse "unknown";
                    std.debug.print(
                        "\nerror: unexpected VM exit {s} (0x{x}) at RIP 0x{x}\n",
                        .{ name, @backingInt(exit.exit_reason), exit.vp_context.rip },
                    );
                    return error.UnexpectedExit;
                },
            }
        }
    }

    /// Handles one `in` or `out` instruction. Returns an outcome if it ends
    /// the run (the exit port), null to keep going.
    fn handlePortAccess(
        self: *Vm,
        exit: whp.RunVpExitContext,
        out: *std.Io.Writer,
        devices: *Devices,
        now_ns: u64,
        result: *RunResult,
    ) !?Outcome {
        const access = exit.details.io_port_access;
        const size: u8 = access.accessSize(); // 1, 2 or 4 bytes
        if (access.isStringOp()) {
            std.debug.print("\nerror: string I/O (ins/outs) on port 0x{x} isn't supported yet\n", .{access.port_number});
            return error.UnexpectedExit;
        }

        // The instruction after this one: we perform `in`/`out` on the
        // guest's behalf, so it must not run again.
        const next_rip = exit.vp_context.rip + exit.vp_context.instructionLength();

        if (access.isWrite()) {
            const value: u32 = @truncate(access.rax);
            switch (devices.write(access.port_number, size, value, now_ns)) {
                .nothing => {},
                .print => |char| {
                    try out.writeByte(char);
                    if (char == '\n') try out.flush();
                    result.bytes_from_guest += 1;
                },
                .exit => |code| return .{ .exited = code },
            }
            try self.setRegister(.rip, next_rip);
        } else {
            // `in` puts the value in AL, AX or EAX. Writing EAX clears the
            // upper half of RAX, like the real instruction does.
            const value = devices.read(access.port_number, size, now_ns);
            const rax: u64 = switch (size) {
                1 => (access.rax & ~@as(u64, 0xFF)) | (value & 0xFF),
                2 => (access.rax & ~@as(u64, 0xFFFF)) | (value & 0xFFFF),
                else => value,
            };
            try self.setRegisters(&.{
                .{ .name = .rax, .value = .{ .reg64 = rax } },
                .{ .name = .rip, .value = .{ .reg64 = next_rip } },
            });
        }
        return null;
    }
};
