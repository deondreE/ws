//! Every device in the VM, and which I/O port reaches which.
//!
//! On x86, devices are reached through numbered "I/O ports" with the `in`
//! and `out` instructions. Each one causes a VM exit, and Vm.zig hands it
//! here. We route it to a device, or, if nothing lives at that port, behave
//! like an empty slot on a real PC: reads return all ones, writes vanish.
//!
//!   0x20-0x21, 0xA0-0xA1  interrupt controller (PIC)  Pic.zig
//!   0x40-0x43, 0x61       timer chip (PIT)            Pit.zig
//!   0x60, 0x64            keyboard controller         I8042.zig (0.4.2)
//!   0x70-0x71             clock chip (RTC)            Rtc.zig
//!   0x80                  POST code / delay           ignored on purpose
//!   0x3F8-0x3FF           serial port (COM1)          Uart.zig
//!   0x2F8-0x2FF           serial port (COM2): files   Uart.zig, outbox.zig (0.4.2)
//!                         leaving the VM for --out
//!   0x4D0-0x4D1           interrupt edge/level        Pic.zig
//!   0x501                 exit port                   ends the run
//!   anything else                                     logged as "unhandled"
//!
//! New in 0.3: devices also raise *interrupts*. Before every trip into the
//! guest, Vm.zig calls `update`, which feeds typed keys to the serial chip
//! and passes the timer's and serial chip's interrupt lines to the PIC.
//! Vm.zig then asks the PIC which interrupt, if any, to hand to the CPU.

const std = @import("std");
const Uart = @import("Uart.zig");
const Pit = @import("Pit.zig");
const Rtc = @import("Rtc.zig");
const Pic = @import("Pic.zig");
const I8042 = @import("I8042.zig");
const InputQueue = @import("Console.zig").InputQueue;

const Devices = @This();

pub const exit_port: u16 = 0x501;

/// Port 0x80: firmware writes progress codes here, and Linux writes to it
/// as a tiny delay. Nothing needs to answer.
const post_code_port: u16 = 0x80;

// The devices: these fields are the struct -----------------------------------

uart: Uart = .{},
/// COM2: what the guest writes here is data for --out, not text.
data_uart: Uart = .{ .base = Uart.com2_base },
/// Where COM2's bytes go. Null: dropped.
data_sink: ?*std.Io.Writer = null,
/// Bytes received on COM2 so far.
data_bytes: usize = 0,
pit: Pit = .{},
rtc: Rtc = .{},
pic: Pic = .{},
keyboard: I8042 = .{},
/// Keys typed on the host, on their way to the serial chip. Null when the
/// guest gets no keyboard (`ws run`).
input: ?*InputQueue = null,
/// The host's wall-clock time when the run started, in Unix seconds.
/// The clock chip reports this plus the time elapsed since.
unix_time_at_start: i64 = 0,
unhandled: UnhandledLog = .{},
/// If set, every unhandled access is printed here as it happens.
trace: ?*std.Io.Writer = null,

/// What a guest `out` instruction means for the run.
pub const WriteEffect = union(enum) {
    nothing,
    /// A character for the console.
    print: u8,
    /// The guest reported its exit code. The run ends.
    exit: u8,
    /// The guest asked the keyboard controller to reset the CPU (reboot).
    reset,
};

pub const Direction = enum { read, write };

// Port I/O -------------------------------------------------------------------

/// The guest executed `out port, value`. `now_ns` is the time since the
/// run started.
pub fn write(self: *Devices, port: u16, size: u8, value: u32, now_ns: u64) WriteEffect {
    const byte: u8 = @truncate(value);
    if (port == exit_port) return .{ .exit = byte };
    if (self.uart.owns(port)) {
        const char = self.uart.write(port, byte) orelse return .nothing;
        return .{ .print = char };
    }
    if (self.data_uart.owns(port)) {
        const data = self.data_uart.write(port, byte) orelse return .nothing;
        self.data_bytes += 1;
        if (self.data_sink) |sink| sink.writeByte(data) catch {};
        return .nothing;
    }
    if (Pit.owns(port)) {
        self.pit.write(port, byte, now_ns);
    } else if (Rtc.owns(port)) {
        self.rtc.write(port, byte);
    } else if (Pic.owns(port)) {
        self.pic.write(port, byte);
    } else if (I8042.owns(port)) {
        self.keyboard.write(port, byte);
        if (self.keyboard.reset_requested) return .reset;
    } else if (port != post_code_port) {
        self.recordUnhandled(port, .write, size, value);
    }
    return .nothing;
}

/// The guest executed `in port`. Returns the value it reads.
pub fn read(self: *Devices, port: u16, size: u8, now_ns: u64) u32 {
    if (self.uart.owns(port)) return self.uart.read(port);
    if (self.data_uart.owns(port)) return self.data_uart.read(port);
    if (Pit.owns(port)) return self.pit.read(port, now_ns);
    if (Pic.owns(port)) return self.pic.read(port);
    if (I8042.owns(port)) return self.keyboard.read(port);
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

// Interrupts (new in 0.3) ----------------------------------------------------

/// Brings the devices up to date before the guest runs again: typed keys
/// go into the serial chip, and every device's interrupt line goes to the
/// PIC.
pub fn update(self: *Devices, now_ns: u64) void {
    if (self.input) |queue| {
        while (self.uart.receiveSpace() > 0) {
            const char = queue.pop() orelse break;
            _ = self.uart.receive(char);
        }
    }
    if (self.pit.takeTimerInterrupt(now_ns)) self.pic.pulse(Pit.timer_irq);
    self.pic.setLine(Uart.com1_irq, self.uart.interruptLine());
    self.pic.setLine(Uart.com2_irq, self.data_uart.interruptLine());
    self.pic.setLine(I8042.keyboard_irq, self.keyboard.keyboardInterrupt());
    self.pic.updateCascade();
}

/// Does the timer chip need someone to check on it regularly? True when
/// the guest uses it as its clock tick: channel 0 armed and IRQ 0
/// unmasked. (Modern Linux uses the local APIC's timer instead.)
pub fn timerWantsTicks(self: *const Devices) bool {
    return self.pit.timerArmed() and self.pic.master.imr & 1 == 0;
}

/// When the next timer interrupt is due (ns since the run started), if
/// the guest is listening for it.
pub fn nextTimerInterruptNs(self: *const Devices) ?u64 {
    if (self.pic.master.imr & 1 != 0) return null;
    return self.pit.nextTimerInterruptNs();
}

pub fn quitRequested(self: *const Devices) bool {
    const queue = self.input orelse return false;
    return queue.quitRequested();
}

// The unhandled-port log -----------------------------------------------------

fn recordUnhandled(self: *Devices, port: u16, direction: Direction, size: u8, value: u32) void {
    self.unhandled.record(port, direction);
    if (self.trace) |out| {
        const verb = if (direction == .read) "read " else "write";
        out.print("\n[ws io] unhandled {s} port 0x{x:0>4} ({d} byte) value 0x{x}\n", .{
            verb, port, size, value,
        }) catch {};
    }
}

/// Counts accesses to ports nothing handles, per port.
pub const UnhandledLog = struct {
    pub const Entry = struct { port: u16, reads: u32 = 0, writes: u32 = 0 };

    entries: [32]Entry = undefined,
    len: usize = 0,
    /// Ports we saw after the table filled up.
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

/// A few well-known PC ports, so the report can say what the guest was
/// looking for.
pub fn describePort(port: u16) []const u8 {
    return switch (port) {
        0x3E8...0x3EF => "serial port COM3",
        0x2E8...0x2EF => "serial port COM4",
        0x3C0...0x3DF => "VGA display",
        0xCF8...0xCFF => "PCI configuration",
        else => "",
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "serial writes print, exit port ends the run" {
    var devices: Devices = .{};
    try std.testing.expectEqual(WriteEffect{ .print = 'h' }, devices.write(Uart.com1_base, 1, 'h', 0));
    try std.testing.expectEqual(WriteEffect{ .exit = 7 }, devices.write(exit_port, 1, 7, 0));
}

test "timer, clock and interrupt controller ports reach their chips" {
    var devices: Devices = .{ .unix_time_at_start = 1_796_418_309 };
    _ = devices.write(0x70, 1, 0x0A, 0); // select RTC status A
    try std.testing.expectEqual(@as(u32, 0x26), devices.read(0x71, 1, 0));
    try std.testing.expect(devices.read(0x61, 1, 0) != 0xFF); // PIT port B
    _ = devices.write(0x21, 1, 0xFB, 0);
    try std.testing.expectEqual(@as(u32, 0xFB), devices.read(0x21, 1, 0)); // PIC mask
    try std.testing.expectEqual(@as(usize, 0), devices.unhandled.len);
}

test "an empty port reads as all ones and is logged" {
    var devices: Devices = .{};
    try std.testing.expectEqual(@as(u32, 0xFF), devices.read(0x3E9, 1, 0));
    try std.testing.expectEqual(@as(u32, 0xFFFF_FFFF), devices.read(0xCFC, 4, 0));
    _ = devices.write(0x3E9, 1, 0, 0);
    const log = devices.unhandled.slice();
    try std.testing.expectEqual(@as(usize, 2), log.len);
    try std.testing.expectEqual(@as(u32, 1), log[0].reads);
    try std.testing.expectEqual(@as(u32, 1), log[0].writes);
}

test "the keyboard controller answers, and its reset command reboots" {
    var devices: Devices = .{};
    try std.testing.expectEqual(@as(u32, 0x04), devices.read(0x64, 1, 0)); // nothing waiting
    _ = devices.write(0x64, 1, 0xAA, 0); // self-test
    try std.testing.expectEqual(@as(u32, 0x55), devices.read(0x60, 1, 0));
    try std.testing.expectEqual(WriteEffect.reset, devices.write(0x64, 1, 0xFE, 0));
    try std.testing.expectEqual(@as(usize, 0), devices.unhandled.len);
}

test "bytes sent on COM2 are collected as data, not printed" {
    var sink: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sink.deinit();
    var devices: Devices = .{ .data_sink = &sink.writer };
    for ("tar!") |c| try std.testing.expectEqual(WriteEffect.nothing, devices.write(Uart.com2_base, 1, c, 0));
    try std.testing.expectEqualStrings("tar!", sink.written());
    try std.testing.expectEqual(@as(usize, 4), devices.data_bytes);
    // Linux's driver finds a 16550A there.
    _ = devices.write(Uart.com2_base + 2, 1, 0x01, 0);
    try std.testing.expectEqual(@as(u32, 0xC1), devices.read(Uart.com2_base + 2, 1, 0));
}

test "a typed key reaches the serial chip and raises IRQ 4" {
    var queue: InputQueue = .{};
    var devices: Devices = .{ .input = &queue };
    // What Linux does: set up the PIC, unmask IRQ 4, enable the serial
    // "data received" interrupt and connect the chip's interrupt line (OUT2).
    for ([_][2]u16{ .{ 0x20, 0x11 }, .{ 0x21, 0x30 }, .{ 0x21, 0x04 }, .{ 0x21, 0x01 }, .{ 0x21, 0xEF } }) |w| {
        _ = devices.write(w[0], 1, w[1], 0);
    }
    _ = devices.write(Uart.com1_base + 1, 1, 0x01, 0);
    _ = devices.write(Uart.com1_base + 4, 1, 0x08, 0);

    try std.testing.expect(queue.push('a'));
    devices.update(0);
    try std.testing.expectEqual(@as(?u8, 0x34), devices.pic.acknowledge());
    try std.testing.expectEqual(@as(u32, 'a'), devices.read(Uart.com1_base, 1, 0));
}

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
