const std = @import("std");
const Io = std.Io;
const builtin = @import("builtin");
const whp = @import("whp.zig");
const boot = @import("boot.zig");
const guest = @import("guest.zig");
const Vm = @import("vm.zig").Vm;
const ws = @import("ws");

comptime {
    if (builtin.os.tag != .windows or builtin.cpu.arch != .x86_64)
        @compileError("ws currently supports x86_64 Windows only; build with -Dtarget=x86_64-windows");
}

const usage =
    \\ws - workspace engine (0.0.2)
    \\
    \\usage:
    \\  ws check   check that the Windows Hypervisor Platform is available
    \\  ws hello   boot a tiny 64-bit VM that prints a message
    \\  ws help    show this text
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

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var buffer: [4096]u8 = undefined;
    var stdout_writer: std.Io.File.Writer = .init(.stdout(), init.io, &buffer);
    const out = &stdout_writer.interface;
    defer out.flush() catch {};

    const command = if (args.len > 1) args[1] else "help";

    if (std.mem.eql(u8, command, "check")) {
        try check(out);
    } else if (std.mem.eql(u8, command, "hello")) {
        try hello(out);
    } else if (std.mem.eql(u8, command, "help")) {
        try out.writeAll(usage);
    } else {
        try out.print("unknown command: {s}\n\n", .{command});
        try out.writeAll(usage);
        try out.flush();
        std.process.exit(2);
    }
}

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
        try out.writeAll("Hypervisor running:          yes\n\nReady. Try: ws hello\n");
    } else {
        try out.writeAll("Hypervisor running:          no\n" ++ enable_hint ++
            "\nIf it is already ticked, check that virtualization (Intel VT-x or AMD-V)\n" ++
            "is enabled in your PC's BIOS/UEFI settings.\n");
    }
}

fn hello(out: *std.Io.Writer) !void {
    const api = try loadWhp(out);

    // 1. An empty VM with 2 MiB of RAM: exactly what our page tables map.
    try out.print("[ws] creating VM: 1 CPU, {d} MiB RAM\n", .{boot.layout.memory_size / (1024 * 1024)});
    var vm = try Vm.create(&api, boot.layout.memory_size);
    defer vm.destroy();

    // 2. What 64-bit mode needs in memory: the GDT and page tables.
    try out.print("[ws] writing GDT at 0x{x} and page tables at 0x{x}\n", .{ boot.layout.gdt, boot.layout.pml4 });
    boot.writeBootStructures(vm.memory);

    // 3. The program itself.
    try out.print("[ws] loading {d}-byte guest program at 0x{x}\n", .{ guest.image.len, boot.layout.code });
    vm.load(boot.layout.code, &guest.image);

    // 4. CPU registers: control registers, segments, entry point and stack.
    const registers = boot.longModeRegisters(boot.layout.code);
    try out.print("[ws] setting {d} CPU registers for 64-bit long mode\n", .{registers.len});
    try vm.setRegisters(&registers);

    // 5. Run until the guest halts.
    try out.writeAll("[ws] running guest. Its output follows:\n\n");
    try out.flush();
    const stats = try vm.run(guest.serial_port, out);

    // Proof it really ran in 64-bit mode: the CPU sets EFER.LMA ("long
    // mode active") itself, and we read it back after the guest stopped.
    const efer = try vm.getRegister(.efer);
    const in_long_mode = efer & boot.efer.long_mode_active != 0;

    try out.print(
        \\
        \\[ws] guest halted after {d} VM exits ({d} bytes written to port 0x{x})
        \\[ws] CPU was in 64-bit long mode: {s} (EFER = 0x{x})
        \\[ws] VM destroyed
        \\
    , .{
        stats.exits,
        stats.bytes_from_guest,
        guest.serial_port,
        if (in_long_mode) "yes" else "NO",
        efer,
    });
}
