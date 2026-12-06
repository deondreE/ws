//! ws: the workspace engine, version 0.2.0.
//!
//! Commands so far:
//!   ws check                     Is the Windows Hypervisor Platform available?
//!   ws list                      Show the built-in guest programs.
//!   ws run <program> [options]   Run a built-in program in a 64-bit VM.
//!   ws boot <kernel> [options]   Boot a Linux kernel (bzImage) and show its log.
//!   ws hello                     Shortcut for `ws run hello`.
//!
//! `ws run` and `ws boot` end with an exit code describing how the guest
//! ended, so scripts (and, later, the grader) can tell what happened.

const std = @import("std");
const builtin = @import("builtin");
const whp = @import("whp.zig");
const boot = @import("boot.zig");
const guest = @import("guest.zig");
const linux = @import("linux.zig");
const devices_mod = @import("devices.zig");
const Devices = devices_mod.Devices;
const Vm = @import("vm.zig").Vm;

comptime {
    if (builtin.os.tag != .windows or builtin.cpu.arch != .x86_64)
        @compileError("ws currently supports x86_64 Windows only; build with -Dtarget=x86_64-windows");
}

const usage =
    \\ws - workspace engine (0.2.0)
    \\
    \\usage:
    \\  ws check                    check that the Windows Hypervisor Platform is available
    \\  ws list                     show the built-in guest programs
    \\  ws run <program>            run a built-in program in a 64-bit VM
    \\  ws boot <kernel file>       boot a Linux kernel (bzImage / vmlinuz) and show its log
    \\  ws hello                    same as: ws run hello
    \\  ws help                     show this text
    \\
    \\options for run and boot:
    \\  --timeout-ms N              stop the guest after N ms (run: 2000, boot: 10000)
    \\  --trace-io                  print every access to a port ws doesn't imitate
    \\
    \\options for boot:
    \\  --memory-mib N              guest RAM in MiB (default 256)
    \\  --cmdline "..."             replace the kernel command line
    \\  --append "..."              add to the kernel command line
    \\
    \\exit codes of run and boot:
    \\  0-255  the guest's own exit code (built-in programs)
    \\  124    the guest ran past its time limit
    \\  125    the guest went idle, waiting for an interrupt that can't arrive
    \\  126    the guest's CPU reset (Linux does this to reboot after a panic)
    \\
;

const enable_hint =
    \\
    \\To turn it on, run this in an administrator PowerShell, then restart:
    \\  Enable-WindowsOptionalFeature -Online -FeatureName HypervisorPlatform
    \\
    \\Or: Start > "Turn Windows features on or off" > tick
    \\"Windows Hypervisor Platform" > OK > restart.
    \\
;

/// Exit codes ws uses for its own outcomes, as opposed to the guest's.
const exit_code = struct {
    const usage_error: u8 = 2;
    const timed_out: u8 = 124;
    const idle: u8 = 125;
    const reset: u8 = 126;
};

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var buffer: [4096]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const out = &stdout_writer.interface;
    defer out.flush() catch {};

    const command = if (args.len > 1) args[1] else "help";
    const rest = if (args.len > 2) args[2..] else &.{};

    if (std.mem.eql(u8, command, "check")) {
        try check(out);
        return 0;
    } else if (std.mem.eql(u8, command, "list")) {
        try list(out);
        return 0;
    } else if (std.mem.eql(u8, command, "run")) {
        const options = parseOptions(out, rest, .run) catch return exit_code.usage_error;
        return runProgram(init.io, out, options);
    } else if (std.mem.eql(u8, command, "boot")) {
        const options = parseOptions(out, rest, .boot) catch return exit_code.usage_error;
        return bootLinux(init.io, arena, out, options);
    } else if (std.mem.eql(u8, command, "hello")) {
        return runProgram(init.io, out, .{ .target = "hello", .timeout_ms = 2000 });
    } else if (std.mem.eql(u8, command, "help")) {
        try out.writeAll(usage);
        return 0;
    } else {
        try out.print("unknown command: {s}\n\n", .{command});
        try out.writeAll(usage);
        return exit_code.usage_error;
    }
}

// ---------------------------------------------------------------------------
// ws check / ws list
// ---------------------------------------------------------------------------

/// Loads WHP or explains how to enable it.
fn loadWhp(out: *std.Io.Writer) !whp.Api {
    return whp.load() catch |err| {
        switch (err) {
            error.WhpNotInstalled => try out.writeAll(
                "Windows Hypervisor Platform: NOT available (WinHvPlatform.dll not found)\n" ++ enable_hint,
            ),
            error.WhpFunctionMissing => try out.writeAll(
                "Windows Hypervisor Platform: found, but too old. Update Windows and try again.\n",
            ),
        }
        try out.flush();
        std.process.exit(1);
    };
}

fn check(out: *std.Io.Writer) !void {
    const api = try loadWhp(out);
    try out.writeAll("Windows Hypervisor Platform: loaded\n");

    // The capability buffer is a C union of up to 8 bytes; for this code
    // WHP fills in a 4-byte BOOL.
    var present: u64 = 0;
    try whp.check(api.WHvGetCapability(.hypervisor_present, &present, @sizeOf(u64), null), "WHvGetCapability");

    if (present & 0xFFFF_FFFF != 0) {
        try out.writeAll("Hypervisor running:          yes\n\nReady. Try: ws run hello\n");
    } else {
        try out.writeAll("Hypervisor running:          no\n" ++ enable_hint ++
            "\nIf it is already ticked, check that virtualization (Intel VT-x or AMD-V)\n" ++
            "is enabled in your PC's BIOS/UEFI settings.\n");
    }
}

fn list(out: *std.Io.Writer) !void {
    try out.writeAll("built-in guest programs:\n");
    for (guest.programs) |program| {
        try out.print("  {s:<8} {s}\n", .{ program.name, program.description });
    }
}

// ---------------------------------------------------------------------------
// Options for ws run / ws boot
// ---------------------------------------------------------------------------

const Options = struct {
    /// Program name (run) or kernel file path (boot).
    target: []const u8,
    timeout_ms: u32,
    trace_io: bool = false,
    memory_mib: u32 = 256,
    cmdline: ?[]const u8 = null,
    append: ?[]const u8 = null,
};

fn parseOptions(out: *std.Io.Writer, args: []const [:0]const u8, comptime mode: enum { run, boot }) !Options {
    var target: ?[]const u8 = null;
    var options: Options = .{ .target = undefined, .timeout_ms = if (mode == .run) 2000 else 10_000 };

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (std.mem.eql(u8, arg, "--trace-io")) {
            options.trace_io = true;
        } else if (std.mem.eql(u8, arg, "--timeout-ms")) {
            options.timeout_ms = try numberAfter(out, args, &i);
        } else if (mode == .boot and std.mem.eql(u8, arg, "--memory-mib")) {
            options.memory_mib = try numberAfter(out, args, &i);
        } else if (mode == .boot and std.mem.eql(u8, arg, "--cmdline")) {
            options.cmdline = try valueAfter(out, args, &i);
        } else if (mode == .boot and std.mem.eql(u8, arg, "--append")) {
            options.append = try valueAfter(out, args, &i);
        } else if (std.mem.startsWith(u8, arg, "--")) {
            return usageError(out, "unknown option: {s}", .{arg});
        } else if (target == null) {
            target = arg;
        } else {
            return usageError(out, "unexpected argument: {s}", .{arg});
        }
    }

    options.target = target orelse return switch (mode) {
        .run => usageError(out, "ws run needs a program name (see: ws list)", .{}),
        .boot => usageError(out, "ws boot needs a kernel file, e.g. ws boot vmlinuz", .{}),
    };
    return options;
}

fn valueAfter(out: *std.Io.Writer, args: []const [:0]const u8, i: *usize) ![]const u8 {
    const option = args[i.*];
    i.* += 1;
    if (i.* == args.len) return usageError(out, "{s} needs a value", .{option});
    return args[i.*];
}

fn numberAfter(out: *std.Io.Writer, args: []const [:0]const u8, i: *usize) !u32 {
    const option = args[i.*];
    const text = try valueAfter(out, args, i);
    return std.fmt.parseInt(u32, text, 10) catch usageError(out, "{s}: not a number: {s}", .{ option, text });
}

fn usageError(out: *std.Io.Writer, comptime format: []const u8, args: anytype) error{UsageError} {
    out.print("error: " ++ format ++ "\n\n", args) catch {};
    out.writeAll(usage) catch {};
    return error.UsageError;
}

// ---------------------------------------------------------------------------
// ws run
// ---------------------------------------------------------------------------

/// Boots a small VM with a built-in program and returns ws's exit code.
fn runProgram(io: std.Io, out: *std.Io.Writer, options: Options) !u8 {
    const program = guest.find(options.target) orelse {
        try out.print("error: no program called '{s}' (see: ws list)\n", .{options.target});
        return exit_code.usage_error;
    };
    const api = try loadWhp(out);

    // 1. An empty VM with 2 MiB of RAM.
    const memory_size = boot.layout.program_memory_size;
    try out.print("[ws] creating VM: 1 CPU, {d} MiB RAM\n", .{memory_size / (1024 * 1024)});
    var vm = try Vm.create(&api, .{ .memory_size = memory_size });
    defer vm.destroy();

    // 2. What 64-bit mode needs in memory: the GDT and page tables.
    boot.writeBootStructures(vm.memory);

    // 3. The program itself.
    try out.print("[ws] loading '{s}' ({d} bytes) at 0x{x}\n", .{ program.name, program.image.len, boot.layout.code });
    vm.load(boot.layout.code, program.image);

    // 4. CPU registers: control registers, segments, entry point and stack.
    try vm.setRegisters(&boot.longModeRegisters(.{ .entry = boot.layout.code }));

    // 5. Run until the guest exits, stops or runs out of time.
    return runAndReport(io, out, &vm, options);
}

// ---------------------------------------------------------------------------
// ws boot
// ---------------------------------------------------------------------------

/// Loads a Linux kernel into a VM, boots it and returns ws's exit code.
fn bootLinux(io: std.Io, arena: std.mem.Allocator, out: *std.Io.Writer, options: Options) !u8 {
    // Read and check the kernel file before creating anything.
    const max_kernel_size = 256 * 1024 * 1024;
    const file = std.Io.Dir.cwd().readFileAlloc(io, options.target, arena, .limited(max_kernel_size)) catch |err| {
        try out.print("error: can't read kernel file '{s}': {t}\n", .{ options.target, err });
        return exit_code.usage_error;
    };
    const kernel = linux.parse(file) catch |err| {
        try out.print("error: '{s}' is not a usable Linux kernel: {t}\n", .{ options.target, err });
        try out.writeAll("ws needs an x86-64 bzImage (often called vmlinuz) with boot protocol 2.12 or later.\n");
        return exit_code.usage_error;
    };
    try out.print("[ws] kernel: {s}, {d} KiB, boot protocol {d}.{d}\n", .{
        options.target,
        file.len / 1024,
        kernel.versionMajor(),
        kernel.versionMinor(),
    });

    const api = try loadWhp(out);

    // Timer interrupts come from the hypervisor's imitation of the CPU's
    // local interrupt controller (APIC). Older Windows versions lack it.
    const local_apic = (try whp.features(&api)).local_apic_emulation;
    if (!local_apic) {
        try out.writeAll("[ws] warning: this Windows version can't imitate the local APIC, so Linux\n" ++
            "     won't get timer interrupts and will stop early. Updating Windows may help.\n");
    }

    var cmdline: []const u8 = options.cmdline orelse linux.default_cmdline;
    if (options.cmdline == null and !local_apic) {
        cmdline = try std.fmt.allocPrint(arena, "{s} {s}", .{ cmdline, linux.no_local_apic_option });
    }
    if (options.append) |extra| {
        cmdline = try std.fmt.allocPrint(arena, "{s} {s}", .{ cmdline, extra });
    }

    const memory_size = @as(u64, options.memory_mib) * 1024 * 1024;
    if (memory_size > boot.layout.identity_mapped) {
        try out.print("error: --memory-mib can be at most {d} for now\n", .{boot.layout.identity_mapped / (1024 * 1024)});
        return exit_code.usage_error;
    }
    if (kernel.memoryNeeded() > memory_size) {
        try out.print("error: this kernel needs at least {d} MiB of guest RAM; try --memory-mib {d}\n", .{
            kernel.memoryNeeded() / (1024 * 1024) + 1,
            kernel.memoryNeeded() / (1024 * 1024) + 64,
        });
        return exit_code.usage_error;
    }

    // 1. An empty VM.
    try out.print("[ws] creating VM: 1 CPU, {d} MiB RAM, local APIC {s}\n", .{
        options.memory_mib,
        if (local_apic) "on (timer interrupts)" else "off",
    });
    var vm = try Vm.create(&api, .{ .memory_size = @intCast(memory_size), .local_apic = local_apic });
    defer vm.destroy();

    // 2. GDT and page tables for 64-bit mode.
    boot.writeBootStructures(vm.memory);

    // 3. The kernel, its command line and its zero page.
    const start = try linux.load(vm.memory, kernel, cmdline);
    try out.print("[ws] loaded kernel at 0x{x}, entry point 0x{x}\n", .{ kernel.loadAddress(), start.entry });
    try out.print("[ws] command line: {s}\n", .{cmdline});

    // 4. CPU registers, with RSI pointing at the zero page.
    try vm.setRegisters(&boot.longModeRegisters(start));

    // 5. Run.
    return runAndReport(io, out, &vm, options);
}

// ---------------------------------------------------------------------------
// Shared: run the VM and explain how it ended
// ---------------------------------------------------------------------------

fn runAndReport(io: std.Io, out: *std.Io.Writer, vm: *Vm, options: Options) !u8 {
    var devices: Devices = .{
        .trace = if (options.trace_io) out else null,
        // The clock chip counts from the host's current time.
        .unix_time_at_start = std.Io.Clock.real.now(io).toSeconds(),
    };

    try out.print("[ws] running, time limit {d} ms. Guest output follows:\n\n", .{options.timeout_ms});
    try out.flush();
    const result = try vm.run(io, out, &devices, .fromMilliseconds(options.timeout_ms));

    const elapsed_ms = @as(f64, @floatFromInt(result.elapsed.toNanoseconds())) / std.time.ns_per_ms;
    try out.writeAll("\n\n");
    const code: u8 = switch (result.outcome) {
        .exited => |guest_code| blk: {
            try out.print("[ws] guest exited with code {d}\n", .{guest_code});
            break :blk guest_code;
        },
        .halted => blk: {
            try out.writeAll("[ws] guest halted (hlt with interrupts off)\n");
            break :blk 0;
        },
        .idle => blk: {
            try out.writeAll("[ws] guest went idle: it's waiting for an interrupt (probably a timer tick),\n" ++
                "     but the local APIC is off, so none can arrive\n");
            break :blk exit_code.idle;
        },
        .reset => blk: {
            try out.writeAll("[ws] guest CPU reset (triple fault). With `panic=-1 reboot=t`, this is\n" ++
                "     how Linux reboots after a panic: look for \"Kernel panic\" above\n");
            break :blk exit_code.reset;
        },
        .timed_out => blk: {
            try out.print("[ws] guest stopped: it ran past the {d} ms time limit\n", .{options.timeout_ms});
            break :blk exit_code.timed_out;
        },
    };
    try out.print("[ws] ran for {d:.1} ms, {d} VM exits, {d} bytes of output, last RIP 0x{x}\n", .{
        elapsed_ms,
        result.exits,
        result.bytes_from_guest,
        result.last_rip,
    });
    try reportUnhandledPorts(out, &devices);
    try out.writeAll("[ws] VM destroyed\n");
    return code;
}

/// Lists the hardware the guest looked for that ws doesn't imitate yet.
fn reportUnhandledPorts(out: *std.Io.Writer, devices: *const Devices) !void {
    const entries = devices.unhandled.slice();
    if (entries.len == 0) return;
    try out.writeAll("[ws] ports the guest used that ws doesn't imitate yet:\n");
    for (entries) |entry| {
        try out.print("       0x{x:0>4}  {d:>6} reads {d:>6} writes  {s}\n", .{
            entry.port,
            entry.reads,
            entry.writes,
            devices_mod.describePort(entry.port),
        });
    }
    if (devices.unhandled.dropped > 0) {
        try out.print("       ...and {d} more accesses to other ports\n", .{devices.unhandled.dropped});
    }
}
