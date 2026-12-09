//! ws: the workspace engine, version 0.4.3.
//!
//! Commands so far:
//!   ws check                     Is the Windows Hypervisor Platform available?
//!   ws list                      Show the built-in guest programs.
//!   ws run <program> [options]   Run a built-in program in a 64-bit VM.
//!   ws boot <kernel> [options]   Boot a Linux kernel (bzImage) and show its log.
//!   ws boot <kernel> --shell <busybox>
//!                                Boot Linux into an interactive shell.
//!   ws boot <kernel> --shell <busybox> -- <command...>
//!                                Run one command in a fresh VM and exit with
//!                                its exit code, like `docker run` //!   ws hello                     Shortcut for `ws run hello`.
//!
//! `ws run` and `ws boot` end with an exit code describing how the guest
//! ended, so scripts (and, later, the grader) can tell what happened.

const std = @import("std");
const builtin = @import("builtin");
const whp = @import("whp.zig");
const boot = @import("boot.zig");
const guest = @import("guest.zig");
const linux = @import("linux.zig");
const initramfs = @import("initramfs.zig");
const Devices = @import("Devices.zig");
const Console = @import("Console.zig");
const Vm = @import("Vm.zig");
const Output = @import("Output.zig");
const kernel32 = @import("kernel32.zig");
const outbox = @import("outbox.zig");
const copycache = @import("copycache.zig");

comptime {
    if (builtin.os.tag != .windows or builtin.cpu.arch != .x86_64)
        @compileError("ws currently supports x86_64 Windows only; build with -Dtarget=x86_64-windows");
}

const version = "0.4.3";

const usage =
    \\ws - workspace engine (
++ version ++
    \\)
    \\
    \\usage:
    \\  ws check                    check that the Windows Hypervisor Platform is available
    \\  ws list                     show the built-in guest programs
    \\  ws run <program>            run a built-in program in a 64-bit VM
    \\  ws boot <kernel file>       boot a Linux kernel (bzImage / vmlinuz) and show its log
    \\  ws boot <kernel file> --shell <busybox>
    \\                              boot Linux into a shell you can type into (Ctrl-] quits)
    \\  ws boot <kernel file> --shell <busybox> [options] -- <command> [args...]
    \\                              run one command in a fresh VM, show only its output,
    \\                              and exit with its exit code (like `docker run`)
    \\  ws cache                    show where --copy keeps its cache, and how big it is
    \\  ws cache clear              delete that cache
    \\  ws hello                    same as: ws run hello
    \\  ws help                     show this text
    \\
    \\options for run and boot:
    \\  --timeout-ms N              stop the guest after N ms
    \\                              (run: 2000, boot: 10000, with --shell: no limit)
    \\  --trace-io                  print every access to a port ws doesn't imitate
    \\
    \\options for boot:
    \\  --memory-mib N              guest RAM in MiB (default 256, at most 3072)
    \\  --cmdline "..."             replace the kernel command line
    \\  --append "..."              add to the kernel command line
    \\  --shell <busybox file>      build a startup file system with this static BusyBox
    \\                              and drop into its shell; your keyboard goes to the guest
    \\  --initrd <file>             load this initramfs (cpio archive) instead
    \\  --apic auto|on|off          who handles the guest's timer interrupts: the hypervisor's
    \\                              local APIC (on), or ws itself (off). auto: on if available.
    \\                              Try off if Linux stops after "Freeing unused kernel memory".
    \\
    \\options with --shell:
    \\  --copy <host>:<guest>       copy a file or folder into the VM, e.g. --copy .\app:/app
    \\                              (repeatable; copied files are executable). Cached: unchanged
    \\                              files aren't read again (see `ws cache`)
    \\  --no-cache                  read every --copy file, and don't save a cache
    \\  --out <guest>:<host>        when the command or shell ends, copy this file or folder
    \\                              back out, e.g. --out /app/dist:.\dist (repeatable)
    \\  -e, --env NAME=value        set an environment variable for the command (repeatable)
    \\  -w, --workdir <dir>         run the command in this folder (created if missing)
    \\  -i, --interactive           give the command your keyboard (Ctrl-] quits)
    \\  -v, --verbose               show the kernel log and ws's own messages
    \\  -q, --quiet                 hide them (the default when running a command)
    \\
    \\defaults from the environment:
    \\  WS_KERNEL                   kernel file when none is given to `ws boot`
    \\  WS_BUSYBOX                  BusyBox file when a command is given without --shell
    \\  WS_CACHE                    the --copy cache folder (default: %LOCALAPPDATA%\ws\cache)
    \\
    \\exit codes of run and boot:
    \\  0-255  the guest's own exit code (built-in programs, a command, or `exit N`
    \\         in the shell)
    \\  124    the guest ran past its time limit
    \\  125    the guest went idle, waiting for an interrupt that can't arrive
    \\  126    the guest's CPU reset (Linux does this to reboot after a panic)
    \\  130    you quit with Ctrl-]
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
    const quit: u8 = 130;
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
    const env: Env = .{ .map = init.environ_map };

    if (std.mem.eql(u8, command, "check")) {
        try check(out);
        return 0;
    } else if (std.mem.eql(u8, command, "list")) {
        try list(out);
        return 0;
    } else if (std.mem.eql(u8, command, "run")) {
        const options = parseOptions(arena, out, rest, .run, env) catch return exit_code.usage_error;
        return runProgram(init.io, out, options);
    } else if (std.mem.eql(u8, command, "boot")) {
        const options = parseOptions(arena, out, rest, .boot, env) catch return exit_code.usage_error;
        return bootLinux(init.io, arena, out, options);
    } else if (std.mem.eql(u8, command, "cache")) {
        return cacheCommand(init.io, arena, out, env, rest);
    } else if (std.mem.eql(u8, command, "hello")) {
        return runProgram(init.io, out, .{ .target = "hello" });
    } else if (std.mem.eql(u8, command, "help") or std.mem.eql(u8, command, "--help") or std.mem.eql(u8, command, "-h")) {
        try out.writeAll(usage);
        return 0;
    } else if (std.mem.eql(u8, command, "version") or std.mem.eql(u8, command, "--version")) {
        try out.writeAll("ws " ++ version ++ "\n");
        return 0;
    } else {
        try out.print("unknown command: {s}\n\n", .{command});
        try out.writeAll(usage);
        return exit_code.usage_error;
    }
}

/// The environment variables ws reads.
const Env = struct {
    map: *const std.process.Environ.Map,

    fn get(self: Env, name: []const u8) ?[]const u8 {
        const value = self.map.get(name) orelse return null;
        return if (value.len == 0) null else value;
    }
};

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

    if (present & 0xFFFF_FFFF == 0) {
        try out.writeAll("Hypervisor running:          no\n" ++ enable_hint ++
            "\nIf it is already ticked, check that virtualization (Intel VT-x or AMD-V)\n" ++
            "is enabled in your PC's BIOS/UEFI settings.\n");
        return;
    }
    try out.writeAll("Hypervisor running:          yes\n");

    // What ws can use (new in 0.4): the answers explain slow or odd boots.
    if (whp.features(&api)) |features| {
        try out.print("Local APIC emulation:        {s}\n", .{if (features.local_apic_emulation)
            "yes (Linux gets timer interrupts)"
        else
            "no (Linux will stop early; updating Windows may help)"});
    } else |_| {}
    if (whp.processorClockFrequency(&api)) |hz| {
        try out.print("CPU timestamp counter:       {d:.3} GHz (passed to Linux)\n", .{@as(f64, @floatFromInt(hz)) / 1e9});
    } else |_| {}
    try out.writeAll("\nReady. Try: ws run hello\n");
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
    /// Null means no time limit.
    timeout_ms: ?u32 = 2000,
    trace_io: bool = false,
    memory_mib: u32 = 256,
    cmdline: ?[]const u8 = null,
    append: ?[]const u8 = null,
    /// Path to a static BusyBox: build an initramfs around it (new in 0.3).
    shell: ?[]const u8 = null,
    /// Path to a ready-made initramfs (new in 0.3).
    initrd: ?[]const u8 = null,

    // New in 0.4: running one command, like `docker run`.
    /// Everything after `--`. Empty means the interactive shell.
    command: []const []const u8 = &.{},
    env: []const []const u8 = &.{},
    workdir: ?[]const u8 = null,
    /// "host:guest" pairs from --copy.
    copies: []const []const u8 = &.{},
    /// From --out (0.4.2).
    outs: []const outbox.Spec = &.{},
    /// Where --copy keeps its cache; null with --no-cache (0.4.3).
    cache_path: ?[]const u8 = null,
    /// -i: the command gets the keyboard.
    command_interactive: bool = false,
    /// Show ws's own messages and the kernel log. Null: decide by mode.
    verbose: ?bool = null,
    /// Use the hypervisor's local APIC (0.4.1). Null: if available.
    apic: ?bool = null,

    /// Is the keyboard connected to the guest?
    fn interactive(self: Options) bool {
        if (self.shell == null) return false;
        return self.command.len == 0 or self.command_interactive;
    }

    /// Show ws's own messages? Not by default when running a command.
    fn showMessages(self: Options) bool {
        return self.verbose orelse (self.command.len == 0);
    }
};

const Mode = enum { run, boot };

fn parseOptions(
    arena: std.mem.Allocator,
    out: *std.Io.Writer,
    args: []const [:0]const u8,
    comptime mode: Mode,
    env: Env,
) !Options {
    var target: ?[]const u8 = null;
    var options: Options = .{ .target = undefined };
    var timeout_given = false;
    var env_vars: std.ArrayList([]const u8) = .empty;
    var copies: std.ArrayList([]const u8) = .empty;
    var outs: std.ArrayList(outbox.Spec) = .empty;
    var no_cache = false;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg: []const u8 = args[i];
        if (std.mem.eql(u8, arg, "--trace-io")) {
            options.trace_io = true;
        } else if (std.mem.eql(u8, arg, "--timeout-ms")) {
            options.timeout_ms = try numberAfter(out, args, &i);
            timeout_given = true;
        } else if (mode == .boot and std.mem.eql(u8, arg, "--")) {
            options.command = try toSlices(arena, args[i + 1 ..]);
            if (options.command.len == 0) return usageError(out, "-- needs a command after it", .{});
            break;
        } else if (mode == .boot and std.mem.eql(u8, arg, "--memory-mib")) {
            options.memory_mib = try numberAfter(out, args, &i);
        } else if (mode == .boot and std.mem.eql(u8, arg, "--cmdline")) {
            options.cmdline = try valueAfter(out, args, &i);
        } else if (mode == .boot and std.mem.eql(u8, arg, "--append")) {
            options.append = try valueAfter(out, args, &i);
        } else if (mode == .boot and std.mem.eql(u8, arg, "--shell")) {
            options.shell = try valueAfter(out, args, &i);
        } else if (mode == .boot and std.mem.eql(u8, arg, "--initrd")) {
            options.initrd = try valueAfter(out, args, &i);
        } else if (mode == .boot and std.mem.eql(u8, arg, "--apic")) {
            const value = try valueAfter(out, args, &i);
            if (std.mem.eql(u8, value, "on")) {
                options.apic = true;
            } else if (std.mem.eql(u8, value, "off")) {
                options.apic = false;
            } else if (std.mem.eql(u8, value, "auto")) {
                options.apic = null;
            } else {
                return usageError(out, "--apic wants auto, on or off, got: {s}", .{value});
            }
        } else if (mode == .boot and std.mem.eql(u8, arg, "--out")) {
            const text = try valueAfter(out, args, &i);
            const spec = outbox.parseSpec(text) orelse {
                return usageError(out, "--out wants <guest path>:<host path>, e.g. /app/dist:.\\dist; got: {s}", .{text});
            };
            try outs.append(arena, spec);
        } else if (mode == .boot and std.mem.eql(u8, arg, "--no-cache")) {
            no_cache = true;
        } else if (mode == .boot and std.mem.eql(u8, arg, "--copy")) {
            try copies.append(arena, try valueAfter(out, args, &i));
        } else if (mode == .boot and (std.mem.eql(u8, arg, "-e") or std.mem.eql(u8, arg, "--env"))) {
            const pair = try valueAfter(out, args, &i);
            if (std.mem.indexOfScalar(u8, pair, '=') == null) {
                return usageError(out, "{s} wants NAME=value, got: {s}", .{ arg, pair });
            }
            try env_vars.append(arena, pair);
        } else if (mode == .boot and (std.mem.eql(u8, arg, "-w") or std.mem.eql(u8, arg, "--workdir"))) {
            options.workdir = try valueAfter(out, args, &i);
        } else if (mode == .boot and (std.mem.eql(u8, arg, "-i") or std.mem.eql(u8, arg, "--interactive"))) {
            options.command_interactive = true;
        } else if (mode == .boot and (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "--verbose"))) {
            options.verbose = true;
        } else if (mode == .boot and (std.mem.eql(u8, arg, "-q") or std.mem.eql(u8, arg, "--quiet"))) {
            options.verbose = false;
        } else if (std.mem.startsWith(u8, arg, "-")) {
            return usageError(out, "unknown option: {s}", .{arg});
        } else if (target == null) {
            target = arg;
        } else {
            return usageError(out, "unexpected argument: {s}", .{arg});
        }
    }
    options.env = env_vars.items;
    options.copies = copies.items;
    options.outs = outs.items;
    if (!no_cache) options.cache_path = try cachePath(arena, env);

    if (mode == .boot) {
        if (target == null) target = env.get("WS_KERNEL");
        if (options.shell == null and options.initrd == null and options.command.len > 0) {
            options.shell = env.get("WS_BUSYBOX");
        }
    }
    options.target = target orelse return switch (mode) {
        .run => usageError(out, "ws run needs a program name (see: ws list)", .{}),
        .boot => usageError(out, "ws boot needs a kernel file, e.g. ws boot vmlinuz (or set WS_KERNEL)", .{}),
    };
    if (options.shell != null and options.initrd != null) {
        return usageError(out, "use either --shell or --initrd, not both", .{});
    }
    if (options.shell == null) {
        const needs_shell = options.command.len > 0 or options.env.len > 0 or options.workdir != null or
            options.copies.len > 0 or options.command_interactive or options.outs.len > 0;
        if (needs_shell) {
            return usageError(out, "a command, --copy, --out, -e, -w and -i need --shell <busybox> (or set WS_BUSYBOX)", .{});
        }
    }
    if (options.command.len == 0 and (options.env.len > 0 or options.workdir != null or options.command_interactive)) {
        return usageError(out, "-e, -w and -i apply to a command: add -- <command>", .{});
    }
    // Default time limits: a shell or a command runs until it's done.
    if (!timeout_given) {
        options.timeout_ms = if (mode == .run) 2000 else if (options.shell != null) null else 10_000;
    }
    return options;
}

fn toSlices(arena: std.mem.Allocator, args: []const [:0]const u8) ![]const []const u8 {
    const slices = try arena.alloc([]const u8, args.len);
    for (args, slices) |arg, *slice| slice.* = arg;
    return slices;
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
    return runAndReport(io, out, out, &vm, options, null);
}

// ---------------------------------------------------------------------------
// ws boot
// ---------------------------------------------------------------------------

/// Loads a Linux kernel into a VM, boots it and returns ws's exit code.
fn bootLinux(io: std.Io, arena: std.mem.Allocator, out: *std.Io.Writer, options: Options) !u8 {
    // ws's own messages: shown, or quietly dropped when running a command.
    var discard_buffer: [256]u8 = undefined;
    var discarding: std.Io.Writer.Discarding = .init(&discard_buffer);
    const log: *std.Io.Writer = if (options.showMessages()) out else &discarding.writer;

    // Read and check the kernel file before creating anything.
    const file = readFile(io, arena, options.target) catch |err| {
        try out.print("error: can't read kernel file '{s}': {t}\n", .{ options.target, err });
        return exit_code.usage_error;
    };
    const kernel = linux.parse(file) catch |err| {
        try out.print("error: '{s}' is not a usable Linux kernel: {t}\n", .{ options.target, err });
        try out.writeAll("ws needs an x86-64 bzImage (often called vmlinuz) with boot protocol 2.12 or later.\n");
        return exit_code.usage_error;
    };
    try log.print("[ws] kernel: {s}, {d} KiB, boot protocol {d}.{d}\n", .{
        options.target,
        file.len / 1024,
        kernel.versionMajor(),
        kernel.versionMinor(),
    });

    // Check sizes before loading WHP, so mistakes show up anywhere.
    const memory_size = @as(u64, options.memory_mib) * 1024 * 1024;
    if (memory_size > boot.layout.max_memory) {
        try out.print("error: --memory-mib can be at most {d} for now\n", .{boot.layout.max_memory / (1024 * 1024)});
        return exit_code.usage_error;
    }
    if (kernel.memoryNeeded() > memory_size) {
        try out.print("error: this kernel needs at least {d} MiB of guest RAM; try --memory-mib {d}\n", .{
            kernel.memoryNeeded() / (1024 * 1024) + 1,
            kernel.memoryNeeded() / (1024 * 1024) + 64,
        });
        return exit_code.usage_error;
    }

    // The startup file system, if any (new in 0.3; commands and copies in
    // 0.4). Built as pieces: they're put straight into the VM's memory once
    // it exists, so a cached --copy is read once, into place (0.4.3).
    var initrd: std.ArrayList(copycache.Part) = .empty;
    var cache_dir: ?std.Io.Dir = null;
    defer if (cache_dir) |*d| d.close(io);
    if (options.shell) |busybox_path| {
        const busybox = readFile(io, arena, busybox_path) catch |err| {
            try out.print("error: can't read BusyBox file '{s}': {t}\n", .{ busybox_path, err });
            return exit_code.usage_error;
        };
        const command: ?initramfs.Command = if (options.command.len == 0) null else .{
            .argv = options.command,
            .env = options.env,
            .workdir = options.workdir,
            .interactive = options.command_interactive,
        };
        const out_script = if (options.outs.len == 0) null else try outbox.guestScript(arena, options.outs);
        const base = initramfs.shell(arena, busybox, .{ .command = command, .out_script = out_script, .finish = false }) catch |err| {
            switch (err) {
                error.InvalidEnvironment => try out.writeAll("error: -e wants NAME=value, with a name of letters, digits and _\n"),
                error.InvalidPath => try out.writeAll("error: a guest path is empty or contains '..'\n"),
                error.OutOfMemory => |e| return e,
            }
            return exit_code.usage_error;
        };
        try initrd.append(arena, .{ .bytes = base });

        if (options.copies.len > 0) {
            if (options.cache_path) |path| {
                cache_dir = std.Io.Dir.cwd().createDirPathOpen(io, path, .{ .open_options = .{ .iterate = true } }) catch |err| blk: {
                    try log.print("[ws] note: can't use the --copy cache at {s} ({t}); reading every file\n", .{ path, err });
                    break :blk null;
                };
            }
            if (!try prepareCopies(io, arena, out, log, options.copies, cache_dir, &initrd)) return exit_code.usage_error;
        }
        try initrd.append(arena, .{ .bytes = try initramfs.trailer(arena) });
    } else if (options.initrd) |path| {
        const bytes = readFile(io, arena, path) catch |err| {
            try out.print("error: can't read initramfs file '{s}': {t}\n", .{ path, err });
            return exit_code.usage_error;
        };
        try initrd.append(arena, .{ .bytes = bytes });
    }
    var initrd_size: u64 = 0;
    for (initrd.items) |part| initrd_size += part.len();
    if (initrd_size > 0) try log.print("[ws] initramfs: {d} KiB{s}\n", .{
        initrd_size / 1024,
        if (options.shell != null) " (BusyBox shell, built by ws)" else "",
    });

    const api = try loadWhp(out);

    // Timer interrupts come from the hypervisor's imitation of the CPU's
    // local interrupt controller (APIC). Older Windows versions lack it.
    // Without it, ws delivers the PC timer's interrupts itself (0.4.1).
    const apic_available = (try whp.features(&api)).local_apic_emulation;
    if (options.apic == true and !apic_available) {
        try out.writeAll("error: --apic on: this Windows version can't imitate the local APIC\n");
        return exit_code.usage_error;
    }
    const local_apic = options.apic orelse apic_available;
    if (!apic_available) {
        try log.writeAll("[ws] note: this Windows version can't imitate the local APIC; ws will deliver\n" ++
            "     timer interrupts itself (slower). Updating Windows may help.\n");
    }

    var cmdline: []const u8 = options.cmdline orelse linux.default_cmdline;
    if (options.cmdline == null and !local_apic) {
        cmdline = try std.fmt.allocPrint(arena, "{s} {s}", .{ cmdline, linux.no_local_apic_option });
    }
    // Tell Linux how fast the CPU's timestamp counter runs, instead of
    // letting it measure (which fails: see linux.tsc_option). New in 0.3.
    const tsc_hz = whp.processorClockFrequency(&api) catch 0;
    if (options.cmdline == null and tsc_hz != 0) {
        cmdline = try std.fmt.allocPrint(arena, "{s} {s}{d}", .{ cmdline, linux.tsc_option, tsc_hz / 1000 });
    }
    // Only the command's output, unless asked for more (new in 0.4).
    if (options.cmdline == null and !options.showMessages()) {
        cmdline = try std.fmt.allocPrint(arena, "{s} {s}", .{ cmdline, linux.quiet_option });
    }
    if (options.append) |extra| {
        cmdline = try std.fmt.allocPrint(arena, "{s} {s}", .{ cmdline, extra });
    }

    // 1. An empty VM.
    try log.print("[ws] creating VM: 1 CPU, {d} MiB RAM, local APIC {s}\n", .{
        options.memory_mib,
        if (local_apic) "on (hypervisor timer)" else "off (ws delivers timer ticks)",
    });
    var vm = try Vm.create(&api, .{
        .memory_size = @intCast(memory_size),
        .local_apic = local_apic,
        .exit_linger = true,
    });
    defer vm.destroy();

    // 2. GDT and page tables for 64-bit mode.
    boot.writeBootStructures(vm.memory);

    // 3. The kernel, its command line and its zero page.
    const placed = placeInitrd(io, out, vm.memory, kernel, initrd.items, initrd_size, cache_dir) catch
        return exit_code.usage_error;
    const start = linux.load(vm.memory, kernel, .{ .cmdline = cmdline, .initrd_placed = placed }) catch |err| {
        try out.print("error: can't load the kernel: {t}. Try a larger --memory-mib.\n", .{err});
        return exit_code.usage_error;
    };
    try log.print("[ws] loaded kernel at 0x{x}, entry point 0x{x}\n", .{ kernel.loadAddress(), start.entry });
    try log.print("[ws] command line: {s}\n", .{cmdline});

    // 4. CPU registers, with RSI pointing at the zero page.
    try vm.setRegisters(&boot.longModeRegisters(start));

    // 5. Run.
    // Files coming back for --out arrive on COM2 (0.4.2).
    var received: std.Io.Writer.Allocating = .init(arena);
    const code = try runAndReport(io, out, log, &vm, options, if (options.outs.len > 0) &received.writer else null);
    if (options.outs.len > 0) try receiveOut(io, arena, out, log, received.written(), options.outs);
    return code;
}

/// Unpacks what the guest sent for --out.
fn receiveOut(
    io: std.Io,
    arena: std.mem.Allocator,
    out: *std.Io.Writer,
    log: *std.Io.Writer,
    archive: []const u8,
    specs: []const outbox.Spec,
) !void {
    if (archive.len == 0) {
        try out.writeAll("[ws] warning: --out: the guest sent nothing back (did the command finish?)\n");
        return;
    }
    const summary = outbox.extract(io, arena, std.Io.Dir.cwd(), archive, specs) catch |err| {
        try out.print("[ws] warning: --out: couldn't unpack the {d} bytes the guest sent: {t}\n", .{ archive.len, err });
        return;
    };
    try log.print("[ws] --out: {d} files, {d:.1} KiB copied out of the VM", .{ summary.files, @as(f64, @floatFromInt(summary.bytes)) / 1024 });
    if (summary.skipped > 0) try log.print(" ({d} links skipped)", .{summary.skipped});
    try log.writeAll("\n");
    if (summary.files == 0) {
        try out.writeAll("[ws] warning: --out: no files came back; check the guest paths exist\n");
    }
}

fn readFile(io: std.Io, arena: std.mem.Allocator, path: []const u8) ![]u8 {
    const max_size = 256 * 1024 * 1024;
    return std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(max_size));
}

/// Gets every --copy ready (copycache.zig): a cached fragment, or one built
/// now from the files that changed. False if a file couldn't be read.
fn prepareCopies(
    io: std.Io,
    arena: std.mem.Allocator,
    out: *std.Io.Writer,
    log: *std.Io.Writer,
    copies: []const []const u8,
    cache_dir: ?std.Io.Dir,
    parts: *std.ArrayList(copycache.Part),
) !bool {
    const started = std.Io.Clock.Timestamp.now(io, .awake);
    var specs: std.ArrayList(copycache.Spec) = .empty;
    for (copies) |text| {
        const spec = initramfs.splitCopy(text) orelse {
            try out.print("error: --copy wants <host path>:<guest path>, e.g. .\\app:/app; got: {s}\n", .{text});
            return false;
        };
        _ = initramfs.guestPath(spec.guest) catch {
            try out.print("error: --copy: the guest path is empty or contains '..': {s}\n", .{text});
            return false;
        };
        try specs.append(arena, spec);
    }
    var stats: copycache.Stats = .{};
    var failure: ?copycache.Failure = null;
    const prepared = copycache.prepare(io, arena, specs.items, .{ .cache = cache_dir }, &stats, &failure) catch |err| {
        if (failure) |f| {
            try out.print("error: can't read '{s}' for --copy: {t}\n", .{ f.path, f.err });
        } else {
            try out.print("error: --copy failed: {t}\n", .{err});
        }
        return false;
    };
    try parts.appendSlice(arena, prepared);

    const elapsed_ns: u64 = @intCast(@max(started.durationTo(std.Io.Clock.Timestamp.now(io, .awake)).raw.toNanoseconds(), 0));
    try log.print("[ws] --copy: {d} files, {d:.1} MiB in {d:.1} ms: ", .{
        stats.files,
        @as(f64, @floatFromInt(stats.bytes)) / (1024 * 1024),
        @as(f64, @floatFromInt(elapsed_ns)) / std.time.ns_per_ms,
    });
    if (stats.misses == 0) {
        try log.writeAll("all unchanged, nothing read (cache)\n");
    } else {
        try log.print("read {d} files ({d:.1} MiB){s}\n", .{
            stats.read_files,
            @as(f64, @floatFromInt(stats.read_bytes)) / (1024 * 1024),
            if (cache_dir == null) "" else ", the rest from the cache",
        });
    }
    return true;
}

/// Puts the initramfs pieces into guest memory, at the top of RAM: cached
/// --copy fragments are read from the cache straight into place.
fn placeInitrd(
    io: std.Io,
    out: *std.Io.Writer,
    memory: []u8,
    kernel: linux.Kernel,
    parts: []const copycache.Part,
    size: u64,
    cache_dir: ?std.Io.Dir,
) !?linux.Placed {
    if (size == 0) return null;
    const address = linux.initrdAddress(memory.len, kernel, @intCast(size)) catch {
        try out.print("error: the initramfs ({d} MiB) doesn't fit in guest RAM; try a larger --memory-mib\n", .{size / (1024 * 1024)});
        return error.UsageError;
    };
    var at: usize = @intCast(address);
    for (parts) |part| switch (part) {
        .bytes => |bytes| {
            @memcpy(memory[at..][0..bytes.len], bytes);
            at += bytes.len;
        },
        .cached => |cached| {
            const dest = memory[at..][0..@intCast(cached.size)];
            const got = cache_dir.?.readFile(io, cached.name, dest) catch |err| {
                try out.print("error: can't read the --copy cache file {s}: {t}; try ws cache clear\n", .{ cached.name, err });
                return error.UsageError;
            };
            if (got.len != dest.len) {
                try out.print("error: the --copy cache file {s} changed while ws read it; try again\n", .{cached.name});
                return error.UsageError;
            }
            at += dest.len;
        },
    };
    return .{ .address = address, .size = size };
}

/// Where --copy keeps its cache: WS_CACHE, or %LOCALAPPDATA%\ws\cache.
fn cachePath(arena: std.mem.Allocator, env: Env) !?[]const u8 {
    if (env.get("WS_CACHE")) |path| return path;
    const local = env.get("LOCALAPPDATA") orelse return null;
    return try std.fmt.allocPrint(arena, "{s}\\ws\\cache", .{local});
}

/// `ws cache`: where the cache is and how big; `ws cache clear` empties it.
fn cacheCommand(io: std.Io, arena: std.mem.Allocator, out: *std.Io.Writer, env: Env, args: []const [:0]const u8) !u8 {
    const path = (try cachePath(arena, env)) orelse {
        try out.writeAll("no cache folder: set WS_CACHE (LOCALAPPDATA isn't set either)\n");
        return 1;
    };
    if (args.len > 0 and std.mem.eql(u8, args[0], "clear")) {
        std.Io.Dir.cwd().deleteTree(io, path) catch |err| {
            try out.print("error: can't delete {s}: {t}\n", .{ path, err });
            return 1;
        };
        try out.print("cleared {s}\n", .{path});
        return 0;
    } else if (args.len > 0) {
        try out.print("unknown: ws cache {s} (try: ws cache, ws cache clear)\n", .{args[0]});
        return exit_code.usage_error;
    }
    var dir = std.Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch {
        try out.print("--copy cache: {s} (empty)\n", .{path});
        return 0;
    };
    defer dir.close(io);
    var fragments: usize = 0;
    var bytes: u64 = 0;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const stat = dir.statFile(io, entry.name, .{}) catch continue;
        bytes += stat.size;
        if (std.mem.endsWith(u8, entry.name, ".cpio")) fragments += 1;
    }
    try out.print("--copy cache: {s}\n  {d} cached --copy folders, {d:.1} MiB\n", .{
        path, fragments, @as(f64, @floatFromInt(bytes)) / (1024 * 1024),
    });
    return 0;
}

// ---------------------------------------------------------------------------
// Shared: run the VM and explain how it ended
// ---------------------------------------------------------------------------

/// `out` gets the guest's output; `log` gets ws's own messages.
fn runAndReport(
    io: std.Io,
    out: *std.Io.Writer,
    log: *std.Io.Writer,
    vm: *Vm,
    options: Options,
    data_sink: ?*std.Io.Writer,
) !u8 {
    // Guest output goes to the console from its own thread (0.4.2), so the
    // run loop never waits for the Windows console.
    var output_sleeper: kernel32.PreciseSleeper = .init();
    defer output_sleeper.deinit();
    var output: Output = .{ .target = out, .idle = .{ .context = &output_sleeper, .pauseFn = pauseHalfMs } };
    output.init();
    var devices: Devices = .{
        .trace = if (options.trace_io) &output.writer else null,
        .data_sink = data_sink,
        // The clock chip counts from the host's current time.
        .unix_time_at_start = std.Io.Clock.real.now(io).toSeconds(),
    };

    // Interactive: your keyboard goes to the guest's serial port.
    var console: ?Console = null;
    // Put the terminal back however we leave, even on an error (0.4).
    defer if (console) |*c| c.restore();
    if (options.interactive()) {
        console = Console.enterRawMode();
        devices.input = console.?.queue;
        try console.?.startReading(.{ .context = vm, .wakeFn = Vm.kickFromAnyThread });
    }

    if (options.timeout_ms) |ms| {
        try log.print("[ws] running, time limit {d} ms. Guest output follows:\n\n", .{ms});
    } else if (options.interactive()) {
        try log.writeAll("[ws] running. Press Ctrl-] to quit ws. Guest output follows:\n\n");
    } else {
        try log.writeAll("[ws] running. Guest output follows:\n\n");
    }
    try out.flush();
    const timeout: ?std.Io.Duration = if (options.timeout_ms) |ms| .fromMilliseconds(ms) else null;
    try output.start();
    const run_result = vm.run(io, &output.writer, &devices, timeout);
    output.stop(); // all guest output is on screen now
    if (console) |*c| c.restore(); // before printing our report
    const result = try run_result;

    const elapsed_ms = @as(f64, @floatFromInt(result.elapsed.toNanoseconds())) / std.time.ns_per_ms;
    try log.writeAll("\n\n");
    // How the run ended always matters if it wasn't the guest's choice.
    const why: *std.Io.Writer = switch (result.outcome) {
        .exited, .halted => log,
        else => blk: {
            if (log != out) try out.writeAll("\n");
            break :blk out;
        },
    };
    const code: u8 = switch (result.outcome) {
        .exited => |guest_code| blk: {
            try why.print("[ws] guest exited with code {d}\n", .{guest_code});
            break :blk guest_code;
        },
        .halted => blk: {
            try why.writeAll("[ws] guest halted (hlt with interrupts off; Linux does this after poweroff)\n");
            break :blk 0;
        },
        .idle => blk: {
            try why.writeAll("[ws] guest went idle: it's waiting for an interrupt (probably a timer tick),\n" ++
                "     but the local APIC is off, so none can arrive\n");
            break :blk exit_code.idle;
        },
        .reset => blk: {
            try why.writeAll("[ws] guest CPU reset (triple fault). With `panic=-1 reboot=t`, this is\n" ++
                "     how Linux reboots after a panic: look for \"Kernel panic\" above\n" ++
                "     (run with -v to see the kernel log)\n");
            break :blk exit_code.reset;
        },
        .timed_out => blk: {
            try why.print("[ws] guest stopped: it ran past the {d} ms time limit\n", .{options.timeout_ms.?});
            break :blk exit_code.timed_out;
        },
        .quit => blk: {
            try why.writeAll("[ws] you quit with Ctrl-]\n");
            break :blk exit_code.quit;
        },
    };
    try log.print("[ws] ran for {d:.1} ms, {d} VM exits, {d} interrupts delivered, {d} bytes of output, last RIP 0x{x}\n", .{
        elapsed_ms,
        result.exits,
        result.interrupts_delivered,
        result.bytes_from_guest,
        result.last_rip,
    });
    const c = result.exit_counts;
    try log.print("[ws] VM exits: {d} port I/O, {d} interrupt windows, {d} halts, {d} kicks, {d} other; woke the CPU from hlt {d} times\n", .{
        c.port_io, c.interrupt_window, c.halt, c.kicked, c.other, c.unhalted,
    });
    // When the guest seems stuck, show where everything was (new in 0.3.1).
    switch (result.outcome) {
        .quit, .timed_out, .idle => try reportState(log, &devices, result),
        else => {},
    }
    try reportUnhandledPorts(log, &devices);
    try log.writeAll("[ws] VM destroyed\n");
    return code;
}

fn pauseHalfMs(context: ?*anyopaque) void {
    const sleeper: *kernel32.PreciseSleeper = @ptrCast(@alignCast(context.?));
    sleeper.sleepNs(500 * std.time.ns_per_us);
}

/// The state of the CPU and every chip when the run ended: what to paste
/// into a bug report when the guest seems stuck.
fn reportState(out: *std.Io.Writer, devices: *const Devices, result: Vm.RunResult) !void {
    const interrupts_on = result.last_rflags & boot.rflags.interrupts_enabled != 0;
    try out.print("[ws] state when the run ended:\n", .{});
    try out.print("       CPU: RIP 0x{x}, interrupts {s}, {s}, last exit: {s}\n", .{
        result.last_rip,
        if (interrupts_on) "on" else "off",
        if (result.halted_at_end) |halted| (if (halted) "asleep in hlt" else "running") else "activity unknown",
        std.enums.tagName(whp.ExitReason, result.last_exit) orelse "unknown",
    });
    if (result.event_pending_at_end == true) {
        try out.writeAll("       an interrupt ws handed over is still waiting to be taken\n");
    }

    const pic = &devices.pic;
    try out.print("       interrupts delivered: timer (IRQ 0) {d}, serial (IRQ 4) {d}, other {d}\n", .{
        pic.delivered[0],
        pic.delivered[4],
        sumExcept(&pic.delivered, &.{ 0, 4 }),
    });
    try out.print("       PIC master: mask 0x{x:0>2}, waiting 0x{x:0>2}, in service 0x{x:0>2}, vectors from 0x{x:0>2}\n", .{
        pic.master.imr, pic.master.irr, pic.master.isr, pic.master.vector_base,
    });
    try out.print("       PIC slave:  mask 0x{x:0>2}, waiting 0x{x:0>2}, in service 0x{x:0>2}\n", .{
        pic.slave.imr, pic.slave.irr, pic.slave.isr,
    });

    const uart = &devices.uart;
    try out.print("       serial: interrupt enable 0x{x:0>2}, OUT2 {s}, {d} typed characters waiting, ready-to-send pending {s}, line {s}\n", .{
        uart.interrupt_enable,
        if (uart.modem_control & 0x08 != 0) "on" else "off",
        uart.received_len,
        if (uart.transmit_empty_pending) "yes" else "no",
        if (uart.interruptLine()) "high" else "low",
    });

    const timer = &devices.pit.channels[0];
    if (timer.started_ns != null) {
        try out.print("       timer: channel 0 mode {d}, count {d} ({d:.2} ms), {s}\n", .{
            timer.mode,
            timer.reload,
            @as(f64, @floatFromInt(timer.reload)) * 1000.0 / @as(f64, @floatFromInt(@import("Pit.zig").frequency_hz)),
            if (devices.pit.timerArmed()) "armed" else "finished",
        });
    } else {
        try out.writeAll("       timer: channel 0 not running\n");
    }
}

fn sumExcept(values: []const u32, skip: []const usize) u64 {
    var total: u64 = 0;
    for (values, 0..) |value, i| {
        if (std.mem.indexOfScalar(usize, skip, i) == null) total += value;
    }
    return total;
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
            Devices.describePort(entry.port),
        });
    }
    if (devices.unhandled.dropped > 0) {
        try out.print("       ...and {d} more accesses to other ports\n", .{devices.unhandled.dropped});
    }
}

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
