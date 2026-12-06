//! The guest's I/O ports and what answers on them.
//!
//! On x86, devices are reached through numbered "I/O ports" with the `in`
//! and `out` instructions. Each one causes a VM exit, and vm.zig hands it
//! here. We route it to a device, or, if nothing lives at that port, behave
//! like an empty slot on a real PC: reads return all ones, writes vanish.
//!
//!   0x40-0x43, 0x61  timer chip (PIT)       pit.zig
//!   0x70-0x71        clock chip (RTC)       rtc.zig
//!   0x80             POST code / delay      ignored on purpose
//!   0x3F8-0x3FF      serial port (COM1)     serial.zig
//!   0x501            exit port              the guest's exit code; ends the run
//!   anything else                           logged as "unhandled"
//!
//! The unhandled log is a to-do list: it shows which hardware the guest
//! looked for that we don't imitate yet.

const std = @import("std");
const serial = @import("serial.zig");
const Pit = @import("pit.zig").Pit;
const Rtc = @import("rtc.zig").Rtc;

pub const exit_port: u16 = 0x501;

/// Port 0x80: firmware writes progress codes here, and Linux writes to it
/// as a tiny delay. Nothing needs to answer.
const post_code_port: u16 = 0x80;

pub const Direction = enum { read, write };

/// What a guest `out` instruction means for the run.
pub const WriteEffect = union(enum) {
    nothing,
    print: u8,
    exit: u8,
};

pub const Devices = struct {
    uart: serial.Uart = .{},
    pit: Pit = .{},
    rtc: Rtc = .{},
    unix_time_at_start: i64 = 0,

    unhandled: UnhandledLog = .{},
    trace: ?*std.Io.Writer = null,

    pub fn write(self: *Devices, port: u16, size: u8, value: u32, now_ns: u64) WriteEffect {
        const byte: u8 = @truncate(value);
        if (port == exit_port) return .{ .exit = @truncate(value) };
        if (self.uart.owns(port)) {
            const char = self.uart.write(port, @truncate(value)) orelse return .nothing;
            return .{ .print = char };
        }
        if (Pit.owns(port)) {
            self.pit.write(port, byte, now_ns);
            return .nothing;
        }
        if (Rtc.owns(port)) {
            self.rtc.write(port, byte);
            return .nothing;
        }
        if (port == post_code_port) return .nothing;

        self.recordUnhandled(port, .write, size, value);
        return .nothing;
    }

    pub fn read(self: *Devices, port: u16, size: u8, now_ns: u64) u32 {
        if (self.uart.owns(port)) return self.uart.read(port);
        if (Pit.owns(port)) return self.pit.read(port, now_ns);
        if (Rtc.owns(port)) {
            const unix_now = self.unix_time_at_start + @as(i64, @intCast(now_ns / std.time.ns_per_s));
            return self.rtc.read(port, unix_now);
        }

        // No device here: an empty bus reads as all ones.
        const value: u32 = switch (size) {
            1 => 0xFF,
            2 => 0xFFFF,
            else => 0xFFFF_FFFF,
        };
        if (port != post_code_port) self.recordUnhandled(port, .read, size, value);
        return value;
    }

    fn recordUnhandled(self: *Devices, port: u16, direction: Direction, size: u8, value: u32) void {
        self.unhandled.record(port, direction);
        if (self.trace) |out| {
            const verb = if (direction == .read) "read " else "write";
            out.print("\n[ws io] unhandled {s} port 0x{x:0>4} ({d} byte) value 0x{x}\n", .{
                verb, port, size, value,
            }) catch {};
        }
    }
};

/// Counts accesses to ports nothing handles, per port.
pub const UnhandledLog = struct {
    pub const Entry = struct { port: u16, reads: u32 = 0, writes: u32 = 0 };

    entries: [32]Entry = undefined,
    len: usize = 0,
    dropped: usize = 0,

    pub fn record(self: *UnhandledLog, port: u16, direction: Direction) void {
        const entry = self.find(port) orelse blk: {
            if (self.len == self.entries.len) {
                self.dropped += 1;
                return;
            }
            self.entries[self.len] = .{ .port = port };
            self.len += 1;
            break :blk &self.entries[self.len - 1];
        };
        switch (direction) {
            .read => entry.reads += 1,
            .write => entry.writes += 1,
        }
    }

    fn find(self: *UnhandledLog, port: u16) ?*Entry {
        for (self.entries[0..self.len]) |*entry| {
            if (entry.port == port) return entry;
        }
        return null;
    }

    pub fn slice(self: *const UnhandledLog) []const Entry {
        return self.entries[0..self.len];
    }
};

/// a few well-known PC ports, so the report can say what Linux was looking for.
pub fn describePort(port: u16) []const u8 {
    return switch (port) {
        0x20, 0x21, 0xA0, 0xA1 => "interrupt controller (8259 PIC)",
        0x40...0x43 => "timer (8254 PIT)",
        0x60, 0x64 => "keyboard controller",
        0x61 => "PC speaker / timer gate",
        0x70, 0x71 => "real-time clock (CMOS)",
        0x80 => "POST code / I/O delay",
        0x2F8...0x2FF => "serial port COM2",
        0x3E8...0x3EF => "serial port COM3",
        0x2E8...0x2EF => "serial port COM4",
        0x3C0...0x3DF => "VGA display",
        0x4D0, 0x4D1 => "interrupt edge/level control",
        0xCF8...0xCFF => "PCI configuration",
        else => "",
    };
}

test "serial writes print, exit port ends the run" {
    var devices: Devices = .{};
    try std.testing.expectEqual(WriteEffect{ .print = 'h' }, devices.write(serial.com1_base, 1, 'h', 0));
    try std.testing.expectEqual(WriteEffect{ .exit = 7 }, devices.write(exit_port, 1, 7, 0));
}

test "timer and clock ports reach their chips" {
    var devices: Devices = .{ .unix_time_at_start = 1_796_418_309 };
    _ = devices.write(0x70, 1, 0x0A, 0); // select RTC status A
    try std.testing.expectEqual(@as(u32, 0x26), devices.read(0x71, 1, 0)); // RTC status A
    try std.testing.expect(devices.read(0x61, 1, 0) != 0xFF); // PIT port B
    try std.testing.expectEqual(@as(usize, 0), devices.unhandled.len);
}

test "an empty port reads as all ones and is logged" {
    var devices: Devices = .{};
    try std.testing.expectEqual(@as(u32, 0xFF), devices.read(0x21, 1, 0));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), devices.read(0xCFC, 4, 0));
    _ = devices.write(0x21, 1, 0, 0);
    const log = devices.unhandled.slice();
    try std.testing.expectEqual(@as(usize, 2), log.len);
    try std.testing.expectEqual(@as(u32, 1), log[0].reads);
    try std.testing.expectEqual(@as(u32, 1), log[0].writes);
}

test "POST code port is ignored quietly" {
    var devices: Devices = .{};
    _ = devices.write(0x80, 1, 0, 0);
    _ = devices.read(0x80, 1, 0);
    try std.testing.expectEqual(@as(usize, 0), devices.unhandled.len);
}
