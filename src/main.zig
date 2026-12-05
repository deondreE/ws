//! ws: the workspace engine, version 0.0.3.
//!
//! Commands so far:
//!   ws check                    Is the Windows Hypervisor Platform available?
//!   ws list                     Show the built-in guest programs.
//!   ws run <program> [options]  Boot a 64-bit VM, run a program, report how it ended.
//!   ws hello                    Shortcut for `ws run hello`.
//!
//! `ws run` passes the guest's exit code on as its own, so scripts (and,
//! later, the grader) can tell success from failure:
//!   0-255  the code the guest reported
//!   124    the guest ran past its time limit (same as the `timeout` tool)

const std = @import("std");
const builtin = @import("builtin");
const whp = @import("whp.zig");
const boot = @import("boot.zig");
const guest = @import("guest.zig");
const Vm = @import("vm.zig").Vm;

comptime {
    if (builtin.os.tag != .windows or builtin.cpu.arch != .x86_64)
        @compileError("ws currently supports x86_64 Windows only; build with -Dtarget=x86_64-windows");
}

const usage =
    \\ws - workspace engine (0.0.3)
    \\
    \\usage:
    \\  ws check                         check that the Windows Hypervisor Platform is available
    \\  ws list                          show the built-in guest programs
    \\  ws run <program> [--timeout-ms N]
    \\                                   run a program in a 64-bit VM (default limit: 2000 ms)
    \\  ws hello                         same as: ws run hello
    \\  ws help                          show this text
    \\
    \\exit code of `ws run`: the guest's exit code, or 124 if it timed out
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

const default_timeout_ms = 2000;

/// Exit codes ws uses for its own problems, as opposed to the guest's.
const exit_code = struct {
    const usage_error: u8 = 2;
    const timed_out: u8 = 124;
};

pub fn main(init: std.process.Init) !u8 {
    const args = try init.minimal.args.toSlice(init.arena.allocator());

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
        return runCommand(init.io, out, rest);
    } else if (std.mem.eql(u8, command, "hello")) {
        return run(init.io, out, guest.find("hello").?, default_timeout_ms);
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
// ws check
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

// ---------------------------------------------------------------------------
// ws list
// ---------------------------------------------------------------------------

fn list(out: *std.Io.Writer) !void {
    try out.writeAll("built-in guest programs:\n");
    for (guest.programs) |program| {
        try out.print("  {s:<8} {s}\n", .{ program.name, program.description });
    }
}

// ---------------------------------------------------------------------------
// ws run
// ---------------------------------------------------------------------------

/// Parses `<program> [--timeout-ms N]`, then runs it.
fn runCommand(io: std.Io, out: *std.Io.Writer, args: []const [:0]const u8) !u8 {
    var program_name: ?[]const u8 = null;
    var timeout_ms: u32 = default_timeout_ms;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        if (std.mem.eql(u8, args[i], "--timeout-ms")) {
            i += 1;
            if (i == args.len) return usageError(out, "--timeout-ms needs a number", .{});
            timeout_ms = std.fmt.parseInt(u32, args[i], 10) catch
                return usageError(out, "--timeout-ms: not a number: {s}", .{args[i]});
        } else if (program_name == null) {
            program_name = args[i];
        } else {
            return usageError(out, "unexpected argument: {s}", .{args[i]});
        }
    }

    const name = program_name orelse return usageError(out, "ws run needs a program name (see: ws list)", .{});
    const program = guest.find(name) orelse return usageError(out, "no program called '{s}' (see: ws list)", .{name});
    return run(io, out, program, timeout_ms);
}

fn usageError(out: *std.Io.Writer, comptime format: []const u8, args: anytype) !u8 {
    try out.print("error: " ++ format ++ "\n\n", args);
    try out.writeAll(usage);
    return exit_code.usage_error;
}

/// Boots a 64-bit VM, runs `program` in it and returns ws's exit code.
fn run(io: std.Io, out: *std.Io.Writer, program: guest.Program, timeout_ms: u32) !u8 {
    const api = try loadWhp(out);

    // 1. An empty VM with 2 MiB of RAM: exactly what our page tables map.
    try out.print("[ws] creating VM: 1 CPU, {d} MiB RAM\n", .{boot.layout.memory_size / (1024 * 1024)});
    var vm = try Vm.create(&api, boot.layout.memory_size);
    defer vm.destroy();

    // 2. What 64-bit mode needs in memory: the GDT and page tables.
    boot.writeBootStructures(vm.memory);

    // 3. The program itself.
    try out.print("[ws] loading '{s}' ({d} bytes) at 0x{x}\n", .{ program.name, program.image.len, boot.layout.code });
    vm.load(boot.layout.code, program.image);

    // 4. CPU registers: control registers, segments, entry point and stack.
    const registers = boot.longModeRegisters(boot.layout.code);
    try vm.setRegisters(&registers);

    // 5. Run until the guest exits, halts or runs out of time.
    try out.print("[ws] running in 64-bit mode, time limit {d} ms. Guest output follows:\n\n", .{timeout_ms});
    try out.flush();
    const result = try vm.run(io, out, .{
        .serial_port = guest.serial_port,
        .exit_port = guest.exit_port,
        .timeout = .fromMilliseconds(timeout_ms),
    });

    // 6. Report how it ended.
    const elapsed_ms = @as(f64, @floatFromInt(result.elapsed.toNanoseconds())) / std.time.ns_per_ms;
    try out.writeAll("\n");
    const code: u8 = switch (result.outcome) {
        .exited => |guest_code| blk: {
            try out.print("[ws] guest exited with code {d}\n", .{guest_code});
            break :blk guest_code;
        },
        .halted => blk: {
            try out.writeAll("[ws] guest halted without reporting an exit code\n");
            break :blk 0;
        },
        .timed_out => blk: {
            try out.print("[ws] guest stopped: it ran past the {d} ms time limit\n", .{timeout_ms});
            break :blk exit_code.timed_out;
        },
    };
    try out.print("[ws] ran for {d:.3} ms, {d} VM exits, {d} bytes of output\n", .{
        elapsed_ms,
        result.exits,
        result.bytes_from_guest,
    });
    try out.writeAll("[ws] VM destroyed\n");
    return code;
}
