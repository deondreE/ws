//! A tiny virtual machine monitor (VMM) on top of WHP.
//!
//! This file is a struct: the fields below are one VM, and
//! `const Vm = @import("Vm.zig");` in another file gives you the type.
//!
//! The lifecycle of every VM, however big, is the same five steps:
//!   1. create a partition (an empty VM)
//!   2. give it memory (host pages mapped at guest physical addresses)
//!   3. create a virtual CPU and set its registers
//!   4. run the CPU until it exits, handle the exit, repeat
//!   5. tear everything down
//!
//! New in 0.3, interrupts. Before every trip into the guest, `deliverInterrupt`
//! checks whether the interrupt controller (Pic.zig) has something for the
//! CPU. The CPU can only take an interrupt at certain moments (interrupts
//! enabled, not right after certain instructions), so we ask the hypervisor
//! to tell us when it can ("interrupt window"), and hand over the interrupt
//! then. Because the guest may be busy or asleep when a key is pressed,
//! other threads can `kick` the CPU out of the guest so this loop runs.
//!
//! Fixed in 0.4.1, the boot hang right after "Freeing unused kernel image
//! memory". With the hypervisor's local APIC, an interrupt from our PIC
//! doesn't wake a CPU that's asleep in `hlt` (QEMU's WHPX backend hit the
//! same thing on Windows 10). Linux stays busy for its whole boot, then
//! waits for its first RCU grace period, which needs a timer tick, and
//! halts... forever. Now, when the PIC has an interrupt and the CPU is
//! asleep, we wake it ourselves (`wakeIfHalted`).

const std = @import("std");
const whp = @import("whp.zig");
const kernel32 = @import("kernel32.zig");
const boot = @import("boot.zig");
const Devices = @import("Devices.zig");

const Vm = @This();

const vp_index = 0;

// The VM's state: these fields are the struct --------------------------------

api: *const whp.Api,
partition: whp.Partition,
memory: []u8,
/// The hypervisor imitates the CPU's interrupt controller (local APIC),
/// including its timer. See `CreateOptions.local_apic`.
local_apic: bool,

/// When an interrupt may be handed to the CPU, see `InterruptGate`.
gate: InterruptGate = .{},

/// Why another thread kicked the CPU, if it wants the run to end.
stop_reason: std.atomic.Value(StopReason) = .init(.none),
/// When the run loop next needs to look around, in ns since the run
/// started, or `no_tick` if nothing is due: the next PC-timer interrupt,
/// or the moment buffered guest output should reach the screen. The
/// ticker thread kicks the CPU then (see `tickerLoop`).
next_wake_ns: std.atomic.Value(u64) = .init(no_tick),
/// We put an interrupt in the CPU's pending register and haven't yet seen
/// it taken. Only then is it worth asking the hypervisor (one call per
/// exit) whether it's still waiting. New in 0.4.
injected_unconfirmed: bool = false,
/// Sleeps precisely while the guest waits for an interrupt without the
/// local APIC. Set up in `run`.
sleeper: ?kernel32.PreciseSleeper = null,
exit_linger: bool = false,
/// False once the run is over, so helper threads finish.
running: std.atomic.Value(bool) = .init(false),

const StopReason = enum(u8) { none, timed_out };
const no_tick = std.math.maxInt(u64);

/// After the guest reports its exit code, keep it running until its serial
/// output has been quiet this long, so text still queued in Linux's
/// terminal buffer reaches the screen (0.4.2). In 0.4.1 the shell's last
/// words (its prompt, or why it stopped) were lost.
const exit_quiet_ns = 50 * std.time.ns_per_ms;
/// ...but never longer than this.
const exit_linger_max_ns = 1000 * std.time.ns_per_ms;

// Steps 1-3 and 5: creating and destroying ----------------------------------

pub const CreateOptions = struct {
    memory_size: usize,
    /// Have the hypervisor imitate the local APIC: the per-CPU interrupt
    /// controller with a built-in timer. The guest then gets timer
    /// interrupts without any work from us, and the hypervisor puts an
    /// idle CPU (`hlt`) to sleep until the next one.
    local_apic: bool = false,
    /// On a write to the exit port, let the guest's output drain before
    /// ending the run (see `exit_quiet_ns`). For Linux; the built-in
    /// programs stop at once.
    exit_linger: bool = false,
};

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
        .exit_linger = options.exit_linger,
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

// Registers -------------------------------------------------------------------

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
    // low64: the upper half of the 128-bit value must be zero, not undefined.
    try self.setRegisters(&.{.{ .name = name, .value = whp.low64(value) }});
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

// Step 4: running the guest ----------------------------------------------------

/// Makes the CPU leave the guest as soon as possible, so the run loop can
/// look at new input or a pending interrupt. Safe from any thread.
pub fn kick(self: *Vm) void {
    _ = self.api.WHvCancelRunVirtualProcessor(self.partition, vp_index, 0);
}

/// Lets Console.zig kick the VM without knowing what a VM is.
pub fn kickFromAnyThread(context: *anyopaque) void {
    const self: *Vm = @ptrCast(@alignCast(context));
    if (self.running.load(.acquire)) self.kick();
}

/// How a run ended.
pub const Outcome = union(enum) {
    /// The guest wrote its exit code to the exit port.
    exited: u8,
    /// The guest executed `hlt` with interrupts off: it stopped for good.
    /// Linux does this after `poweroff`.
    halted,
    /// The guest executed `hlt` with interrupts on, waiting for an
    /// interrupt that nothing can deliver.
    idle,
    /// The CPU hit an error it couldn't handle (a "triple fault") and
    /// reset. Linux does this on purpose to reboot, with `reboot=t`.
    reset,
    /// The watchdog stopped the guest after the time limit.
    timed_out,
    /// The user pressed the quit key (Ctrl-]).
    quit,
};

pub const RunResult = struct {
    outcome: Outcome,
    elapsed: std.Io.Duration,
    exits: usize,
    bytes_from_guest: usize,
    interrupts_delivered: usize,
    /// Where the guest was when the run ended.
    last_rip: u64,
    /// The CPU's flags then (bit 9: interrupts enabled).
    last_rflags: u64,
    /// Why the CPU last left the guest.
    last_exit: whp.ExitReason,
    /// How often each kind of exit happened (new in 0.3.1).
    exit_counts: ExitCounts,
    /// When the run ended: was the CPU asleep in `hlt`, and was an
    /// interrupt we handed over still waiting? Null if unknown (0.4.1).
    halted_at_end: ?bool = null,
    event_pending_at_end: ?bool = null,
};

/// VM exits by reason, for the report at the end of a run.
pub const ExitCounts = struct {
    port_io: usize = 0,
    interrupt_window: usize = 0,
    halt: usize = 0,
    kicked: usize = 0,
    other: usize = 0,
    /// Times we woke the CPU from `hlt` for a PIC interrupt (0.4.1).
    unhalted: usize = 0,

    fn count(self: *ExitCounts, reason: whp.ExitReason) void {
        switch (reason) {
            .x64_io_port_access => self.port_io += 1,
            .x64_interrupt_window => self.interrupt_window += 1,
            .x64_halt => self.halt += 1,
            .canceled => self.kicked += 1,
            else => self.other += 1,
        }
    }
};

/// Runs the guest until it exits, stops, times out or the user quits.
/// Port I/O goes to `devices`; console output goes to `out`. A null
/// `timeout` means no time limit.
pub fn run(
    self: *Vm,
    io: std.Io,
    out: *std.Io.Writer,
    devices: *Devices,
    timeout: ?std.Io.Duration,
) !RunResult {
    // Two helper threads run alongside the guest. On the way out, `defer`
    // runs in reverse order: clear `running`, wait for the ticker, then
    // stop the watchdog.
    self.running.store(true, .release);

    // Helper 1, the watchdog: kicks the CPU and asks to stop once the time
    // limit passes. Setting `finished` tells it the run ended in time.
    var finished: std.Io.Event = .unset;
    var watchdog = if (timeout) |limit| try io.concurrent(watch, .{ self, io, &finished, limit }) else null;
    defer if (watchdog) |*w| {
        finished.set(io);
        w.await(io);
    };

    // Helper 2, the ticker: while the guest uses the PC timer chip, it
    // sleeps until the chip's next interrupt is due, then kicks the CPU so
    // the interrupt arrives on time.
    const start = std.Io.Clock.Timestamp.now(io, .awake);
    const ticker = try std.Thread.spawn(.{}, tickerLoop, .{ self, io, start });
    defer ticker.join();
    defer self.running.store(false, .release);

    var result: RunResult = .{
        .outcome = undefined,
        .elapsed = undefined,
        .exits = 0,
        .bytes_from_guest = 0,
        .interrupts_delivered = 0,
        .last_rip = 0,
        .last_rflags = 0,
        .last_exit = .none,
        .exit_counts = .{},
    };
    self.sleeper = .init();
    defer if (self.sleeper) |*s| {
        s.deinit();
        self.sleeper = null;
    };

    result.outcome = try self.runLoop(io, start, out, devices, &result);
    result.elapsed = start.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw;
    // For the report: where the CPU was. Best effort.
    if (self.activityState()) |state| result.halted_at_end = state.halt_suspend else |_| {}
    if (self.eventStillPending()) |pending| result.event_pending_at_end = pending else |_| {}
    return result;
}

fn watch(self: *Vm, io: std.Io, finished: *std.Io.Event, timeout: std.Io.Duration) void {
    finished.waitTimeout(io, .{ .duration = .{ .raw = timeout, .clock = .awake } }) catch |err| switch (err) {
        error.Timeout => {
            self.stop_reason.store(.timed_out, .release);
            self.kick();
        },
        error.Canceled => {},
    };
}

fn tickerLoop(self: *Vm, io: std.Io, start: std.Io.Clock.Timestamp) void {
    var sleeper: kernel32.PreciseSleeper = .init();
    defer sleeper.deinit();
    const ns_per_ms = std.time.ns_per_ms;
    // With nothing due, still look in every 250 ms, so the run loop can
    // notice a guest that has stopped for good (see `.canceled`).
    var idle_ms: u32 = 0;
    while (self.running.load(.acquire)) {
        const due = self.next_wake_ns.load(.acquire);
        if (due == no_tick) {
            sleeper.sleepNs(ns_per_ms); // nothing due: check again soon
            idle_ms += 1;
            if (idle_ms >= 250) {
                idle_ms = 0;
                self.kick();
            }
            continue;
        }
        idle_ms = 0;
        const now = elapsedNs(io, start);
        if (now >= due) {
            self.kick();
            // Give the run loop a moment to deliver it and publish the next.
            sleeper.sleepNs(ns_per_ms / 4);
        } else {
            // Wake when it's due, but at least every 10 ms in case it changes.
            sleeper.sleepNs(@min(due - now, 10 * ns_per_ms));
        }
    }
}

/// Time since the run started, for the timer and clock chips.
fn elapsedNs(io: std.Io, start: std.Io.Clock.Timestamp) u64 {
    const elapsed = start.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw;
    return @intCast(@max(elapsed.toNanoseconds(), 0));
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
    var interruption_pending = false;
    // The exit code the guest reported, while its output drains.
    var exit_code: ?u8 = null;
    var exit_reported_ns: u64 = 0;
    var last_print_ns: u64 = 0;
    while (true) {
        // Before entering the guest: bring devices up to date, hand over
        // an interrupt if one is due, and pass on output. (`out` copies it
        // to the output thread, so this is cheap: see Output.zig.)
        const now = elapsedNs(io, start);
        devices.update(now);
        if (devices.quitRequested()) return .quit;
        if (try self.deliverInterrupt(devices, interruption_pending)) result.interrupts_delivered += 1;
        if (self.local_apic and devices.pic.hasRequest() and try self.wakeIfHalted()) result.exit_counts.unhalted += 1;
        if (out.buffered().len > 0) try out.flush();

        var wake_due = devices.nextTimerInterruptNs() orelse no_tick;
        if (exit_code) |code| {
            const quiet_at = @max(last_print_ns, exit_reported_ns) + exit_quiet_ns;
            const due = @min(quiet_at, exit_reported_ns + exit_linger_max_ns);
            if (now >= due) return .{ .exited = code };
            wake_due = @min(wake_due, due);
        }
        self.next_wake_ns.store(wake_due, .release);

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
        result.last_rflags = exit.vp_context.rflags;
        result.last_exit = exit.exit_reason;
        result.exit_counts.count(exit.exit_reason);
        interruption_pending = exit.vp_context.interruptionPending();

        switch (exit.exit_reason) {
            .x64_io_port_access => {
                const printed_before = result.bytes_from_guest + devices.data_bytes;
                const io_now = elapsedNs(io, start);
                if (try self.handlePortAccess(exit, out, devices, io_now, result)) |outcome| {
                    if (!self.exit_linger) return outcome;
                    switch (outcome) {
                        .exited => |code| if (exit_code == null) {
                            exit_code = code;
                            exit_reported_ns = io_now;
                        },
                        else => return outcome,
                    }
                }
                if (result.bytes_from_guest + devices.data_bytes != printed_before) last_print_ns = io_now;
            },
            .x64_interrupt_window => {
                // The CPU can take an interrupt now; the next pass delivers it.
                self.gate.windowOpened();
            },
            .x64_halt => {
                const interrupts_on = exit.vp_context.rflags & boot.rflags.interrupts_enabled != 0;
                if (!interrupts_on) return if (exit_code) |code| .{ .exited = code } else .halted;
                // Waiting for an interrupt. With the hypervisor's local
                // APIC, its timer will deliver one: just keep running.
                if (self.local_apic) continue;
                try out.flush();
                if (!try self.waitForInterrupt(io, start, devices, wake_due)) {
                    return if (exit_code) |code| .{ .exited = code } else .idle;
                }
            },
            .canceled => switch (self.stop_reason.load(.acquire)) {
                .timed_out => return .timed_out,
                .none => {
                    // A kick: new input, a timer tick, or the ticker's
                    // regular check. With the local APIC, `hlt` never
                    // exits to us, so this is how we notice that the guest
                    // stopped for good (`poweroff -f`: hlt, interrupts off).
                    const interrupts_on = exit.vp_context.rflags & boot.rflags.interrupts_enabled != 0;
                    if (self.local_apic and !interrupts_on and (try self.activityState()).halt_suspend) {
                        return if (exit_code) |code| .{ .exited = code } else .halted;
                    }
                },
            },
            .x64_apic_eoi => {},
            .unrecoverable_exception => return if (exit_code) |code| .{ .exited = code } else .reset,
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

/// Hands the CPU an interrupt from the PIC, if one is waiting and the CPU
/// can take it. Returns true if it delivered one.
///
/// The CPU can only accept an interrupt when its interrupts are enabled
/// and it isn't in the middle of something. So delivery is two steps:
///   1. ask the hypervisor for an "interrupt window" exit, which comes as
///      soon as the CPU can accept one;
///   2. on the very next pass, take the vector from the PIC and put it in
///      the CPU's "pending event" register.
/// `InterruptGate` makes those decisions; this function carries them out.
fn deliverInterrupt(self: *Vm, devices: *Devices, interruption_pending: bool) !bool {
    // Has the CPU taken the last interrupt we handed over? (Fixed in 0.3.2:
    // overwriting one it hadn't taken lost it for good.) Only worth asking
    // the hypervisor if we handed one over and haven't seen it taken.
    var previous_still_waiting = interruption_pending;
    if (!previous_still_waiting and self.injected_unconfirmed) {
        previous_still_waiting = try self.eventStillPending();
    }
    if (!previous_still_waiting) self.injected_unconfirmed = false;

    var delivered = false;
    if (self.gate.mayDeliver(devices.pic.hasRequest(), previous_still_waiting)) {
        if (devices.pic.acknowledge()) |vector| {
            if (self.local_apic) {
                try self.setRegisters(&.{.{ .name = .pending_event, .value = whp.extIntEvent(vector) }});
            } else {
                try self.setRegisters(&.{.{ .name = .pending_interruption, .value = whp.pendingInterruption(vector) }});
            }
            delivered = true;
            self.injected_unconfirmed = true;
        }
    }
    // Anything (still) waiting? Ask to hear when the CPU can take it.
    if (self.gate.shouldRequestWindow(devices.pic.hasRequest() or (previous_still_waiting and !delivered))) {
        try self.setRegisters(&.{.{ .name = .deliverability_notifications, .value = whp.interruptNotification() }});
    }
    return delivered;
}

fn activityState(self: *Vm) !whp.ActivityState {
    return @bitCast(try self.getRegister(.internal_activity_state));
}

/// If the CPU is asleep in `hlt`, wakes it: it carries on after the `hlt`
/// with interrupts on, so the interrupt window opens at once and the PIC's
/// interrupt goes in. Linux's idle loop expects early wake-ups and simply
/// halts again if there's nothing to do. Returns true if it was asleep.
fn wakeIfHalted(self: *Vm) !bool {
    var state = try self.activityState();
    if (!state.halt_suspend) return false;
    state.halt_suspend = false;
    try self.setRegisters(&.{.{ .name = .internal_activity_state, .value = whp.low64(@bitCast(state)) }});
    return true;
}

/// Reads back the register we put interrupts in: is the last one still
/// waiting to be taken? (Bit 0 of either register means "pending".)
fn eventStillPending(self: *Vm) !bool {
    const register: whp.Register = if (self.local_apic) .pending_event else .pending_interruption;
    return try self.getRegister(register) & 1 != 0;
}

/// Without the hypervisor's local APIC, an idle CPU comes back to us. Wait
/// here until a device has an interrupt for it. Returns false if nothing
/// ever could (no timer, no keyboard).
/// Also returns (true) at `until_ns`, when the run loop has something due.
fn waitForInterrupt(self: *Vm, io: std.Io, start: std.Io.Clock.Timestamp, devices: *Devices, until_ns: u64) !bool {
    if (!devices.timerWantsTicks() and devices.input == null and until_ns == no_tick) return false;
    while (self.stop_reason.load(.acquire) == .none and !devices.quitRequested()) {
        const now = elapsedNs(io, start);
        if (now >= until_ns) return true;
        devices.update(now);
        if (devices.pic.hasRequest()) return true;
        // Sleep until the next timer interrupt, but at most 1 ms, so typed
        // keys and Ctrl-] are noticed quickly. (0.4.1: was Sleep(1), which
        // Windows may stretch to 16 ms, longer than a 10 ms timer tick.)
        const until_tick = if (devices.nextTimerInterruptNs()) |due| due -| now else std.time.ns_per_ms;
        const ns = std.math.clamp(until_tick, 50 * std.time.ns_per_us, std.time.ns_per_ms);
        if (self.sleeper) |*sleeper| sleeper.sleepNs(ns) else kernel32.Sleep(1);
    }
    return true; // the run loop sees the stop on its next pass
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
                result.bytes_from_guest += 1;
            },
            .exit => |code| return .{ .exited = code },
            .reset => return .reset,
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

/// When may an interrupt be handed to the CPU? Pure decisions, no
/// hypervisor calls, so the rules can be tested anywhere.
///
/// The rule that matters (fixed in 0.3.2): an "interrupt window" exit
/// means the CPU can take an interrupt *right now*, for the very next trip
/// into the guest only. In 0.3.1 we remembered it until we had something to
/// deliver, so a timer tick could be handed over much later, when the CPU
/// couldn't take it. The tick was lost, the PIC kept it "in service"
/// forever, and every later interrupt queued behind it.
pub const InterruptGate = struct {
    /// The last exit said the CPU can accept an interrupt now.
    window_open: bool = false,
    /// We've asked for an interrupt-window exit and are waiting for it.
    window_requested: bool = false,

    /// An interrupt-window exit arrived.
    pub fn windowOpened(self: *InterruptGate) void {
        self.window_open = true;
        self.window_requested = false;
    }

    /// Called once per trip into the guest. True if an interrupt may be
    /// handed over now. Either way, the open window is used up.
    pub fn mayDeliver(self: *InterruptGate, has_request: bool, previous_still_waiting: bool) bool {
        defer self.window_open = false;
        return has_request and self.window_open and !previous_still_waiting;
    }

    /// True if we should ask for an interrupt-window exit now.
    pub fn shouldRequestWindow(self: *InterruptGate, something_waiting: bool) bool {
        if (!something_waiting or self.window_requested) return false;
        self.window_requested = true;
        return true;
    }
};

test "an interrupt waits for a window, then goes on the next trip" {
    var gate: InterruptGate = .{};
    try std.testing.expect(!gate.mayDeliver(true, false)); // no window yet
    try std.testing.expect(gate.shouldRequestWindow(true));
    try std.testing.expect(!gate.shouldRequestWindow(true)); // already asked
    gate.windowOpened();
    try std.testing.expect(gate.mayDeliver(true, false));
}

test "an unused window doesn't carry over to a later interrupt" {
    var gate: InterruptGate = .{};
    gate.windowOpened();
    try std.testing.expect(!gate.mayDeliver(false, false)); // nothing to deliver: window used up
    try std.testing.expect(!gate.mayDeliver(true, false)); // the 0.3.1 bug: this used to deliver
    try std.testing.expect(gate.shouldRequestWindow(true)); // instead: ask again
}

test "never overwrite an interrupt the CPU hasn't taken" {
    var gate: InterruptGate = .{};
    gate.windowOpened();
    try std.testing.expect(!gate.mayDeliver(true, true));
    try std.testing.expect(gate.shouldRequestWindow(true));
}

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
