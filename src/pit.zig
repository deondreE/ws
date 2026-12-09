//! An imitation of the PC's timer chip, the Intel 8254 "PIT"
//! (programmable interval timer).
//!
//! The chip has three counters, all ticking down at 1,193,182 Hz:
//!
//!   channel 0  periodic timer interrupt (IRQ 0)     ports 0x40
//!   channel 1  historically DRAM refresh             port  0x41
//!   channel 2  PC speaker, and a handy stopwatch     port  0x42
//!   control    picks a channel, its mode and how     port  0x43
//!              its 16-bit count is read and written
//!
//! Port 0x61 (not part of the chip) switches channel 2 on and off (its
//! "gate") and shows channel 2's output pin in bit 5.
//!
//! Why Linux needs this even without timer interrupts: to learn how fast
//! the CPU's timestamp counter (TSC) runs, Linux starts channel 2, then
//! watches the TSC while waiting for the count to run down. A known
//! number of PIT ticks against a measured number of TSC ticks gives the
//! CPU's speed. In 0.1.0 it read port 0x42 100,004 times, got nonsense
//! and gave up. With an accurate CPU speed, Linux can then measure the
//! interrupt controller's timer and keep time.
//!
//! Our counters don't tick on their own. Each one remembers when it was
//! loaded, and a read works out the count from how much time has passed.
//! Time is passed in as nanoseconds, which also makes the chip easy to test.

const std = @import("std");

pub const frequency_hz: u64 = 1_193_182;

pub const channel_ports = [3]u16{ 0x40, 0x41, 0x42 };
pub const control_port: u16 = 0x43;
pub const system_control_port: u16 = 0x61;

/// How the 16-bit count is moved through the 8-bit port.
const Access = enum(u2) {
    /// Control word asks to freeze ("latch") the count for reading.
    latch = 0,
    low_byte_only = 1,
    high_byte_only = 2,
    /// Low byte, then high byte. What Linux always uses.
    low_then_high = 3,
};

const Channel = struct {
    mode: u3 = 0,
    access: Access = .low_then_high,
    /// The count it was loaded with. 0 means 65,536.
    reload: u64 = 0x1_0000,
    /// When counting started, in nanoseconds. Null while not counting.
    started_ns: ?u64 = null,

    /// Low byte waiting for its high byte (low_then_high writes).
    pending_low: ?u8 = null,
    /// Next read returns the high byte (low_then_high reads).
    read_high_next: bool = false,
    /// A count frozen by a latch command, returned by the next read(s).
    latched: ?u16 = null,

    fn ticksSince(self: *const Channel, now_ns: u64) u64 {
        const start = self.started_ns orelse return 0;
        const elapsed = now_ns -| start;
        return @intCast(@as(u128, elapsed) * frequency_hz / std.time.ns_per_s);
    }

    /// The current count, as the chip would show it.
    fn count(self: *const Channel, now_ns: u64) u16 {
        if (self.started_ns == null) return @truncate(self.reload);
        const ticks = self.ticksSince(now_ns);
        return switch (self.mode) {
            // Modes 2 and 3 count down repeatedly, reloading each time.
            2, 3, 6, 7 => @truncate(self.reload - ticks % self.reload),
            // Mode 0 and the one-shot modes count down once, then keep
            // going below zero (wrapping round to 0xFFFF).
            else => @truncate(self.reload -% ticks),
        };
    }

    /// The channel's output pin.
    fn output(self: *const Channel, now_ns: u64) bool {
        const start = self.started_ns;
        if (start == null) return self.mode != 0; // mode 0 output starts low
        const ticks = self.ticksSince(now_ns);
        return switch (self.mode) {
            // Mode 0: goes high when the count reaches zero, and stays high.
            0 => ticks >= self.reload,
            // Mode 3: a square wave, high for the first half of each period.
            3, 7 => ticks % self.reload < self.reload / 2,
            // Mode 2 and the rest: high except for one tick per period.
            else => ticks % self.reload != self.reload - 1,
        };
    }

    fn load(self: *Channel, value: u16, now_ns: u64, gate: bool) void {
        self.reload = if (value == 0) 0x1_0000 else value;
        self.started_ns = if (gate) now_ns else null;
    }
};

const Pit = @This();

// The chip's state: these fields are the struct -----------------------------

channels: [3]Channel = .{ .{}, .{}, .{} },
/// Port 0x61 bit 0: channel 2's gate (counting allowed).
gate2: bool = false,
/// Port 0x61 bit 1: speaker on. Kept only so reads return it.
speaker: bool = false,
/// Port 0x61 bit 4 flips on every read. Old code uses it as a delay.
refresh_toggle: bool = false,
/// How many channel-0 interrupts the guest has been given since the
/// count was loaded. See `takeTimerInterrupt`.
timer_interrupts_taken: u64 = 0,

pub fn owns(port: u16) bool {
    return (port >= channel_ports[0] and port <= control_port) or port == system_control_port;
}

pub fn write(self: *Pit, port: u16, value: u8, now_ns: u64) void {
    switch (port) {
        control_port => self.writeControl(value, now_ns),
        system_control_port => {
            const gate_was = self.gate2;
            self.gate2 = value & 0x01 != 0;
            self.speaker = value & 0x02 != 0;
            // Raising the gate (re)starts channel 2.
            if (self.gate2 and !gate_was) self.channels[2].started_ns = now_ns;
            if (!self.gate2) self.channels[2].started_ns = null;
        },
        else => {
            const index = port - channel_ports[0];
            const channel = &self.channels[index];
            const gate = index != 2 or self.gate2; // channels 0 and 1 are always on
            if (index == 0) self.timer_interrupts_taken = 0;
            switch (channel.access) {
                .low_byte_only => channel.load(value, now_ns, gate),
                .high_byte_only => channel.load(@as(u16, value) << 8, now_ns, gate),
                .low_then_high, .latch => if (channel.pending_low) |low| {
                    channel.load(@as(u16, value) << 8 | low, now_ns, gate);
                    channel.pending_low = null;
                } else {
                    channel.pending_low = value;
                },
            }
        },
    }
}

/// Control word: bits 7-6 channel, 5-4 access, 3-1 mode, 0 BCD.
fn writeControl(self: *Pit, value: u8, now_ns: u64) void {
    const index: u2 = @truncate(value >> 6);
    if (index == 3) return; // read-back command: not needed by Linux
    const channel = &self.channels[index];
    const access: Access = @fromBackingInt(@intCast(@as(u2, @truncate(value >> 4))));
    if (access == .latch) {
        channel.latched = channel.count(now_ns);
        channel.read_high_next = false;
        return;
    }
    channel.* = .{ .mode = @truncate(value >> 1), .access = access };
    if (index == 0) self.timer_interrupts_taken = 0;
}

pub fn read(self: *Pit, port: u16, now_ns: u64) u8 {
    switch (port) {
        control_port => return 0xFF, // write-only
        system_control_port => {
            self.refresh_toggle = !self.refresh_toggle;
            var value: u8 = 0;
            if (self.gate2) value |= 0x01;
            if (self.speaker) value |= 0x02;
            if (self.refresh_toggle) value |= 0x10;
            if (self.channels[2].output(now_ns)) value |= 0x20;
            return value;
        },
        else => {
            const channel = &self.channels[port - channel_ports[0]];
            const value = channel.latched orelse channel.count(now_ns);
            switch (channel.access) {
                .low_byte_only => {
                    channel.latched = null;
                    return @truncate(value);
                },
                .high_byte_only => {
                    channel.latched = null;
                    return @truncate(value >> 8);
                },
                .low_then_high, .latch => {
                    const high = channel.read_high_next;
                    channel.read_high_next = !high;
                    // A latched value is released after both bytes are read.
                    if (high) channel.latched = null;
                    return if (high) @truncate(value >> 8) else @truncate(value);
                },
            }
        },
    }
}
// Timer interrupts (new in 0.3) ------------------------------------------------

/// Channel 0's output drives IRQ 0, the classic PC timer interrupt.
pub const timer_irq: u4 = 0;

/// Will channel 0 interrupt again? True while it counts in a periodic
/// mode, or in a one-shot mode that hasn't fired yet. (Linux stops the
/// PIT by loading a one-shot count, so this goes false once it fires.)
pub fn timerArmed(self: *const Pit) bool {
    const channel = &self.channels[0];
    if (channel.started_ns == null) return false;
    return switch (channel.mode) {
        2, 3, 6, 7 => true,
        else => self.timer_interrupts_taken == 0,
    };
}

/// When channel 0 will next interrupt, in nanoseconds since the run
/// started, or null if it won't (new in 0.3.1). The VM's ticker thread
/// sleeps until then, so timer interrupts arrive on time.
pub fn nextTimerInterruptNs(self: *const Pit) ?u64 {
    const channel = &self.channels[0];
    const start = channel.started_ns orelse return null;
    const ticks_until: u64 = switch (channel.mode) {
        2, 3, 6, 7 => (self.timer_interrupts_taken + 1) * channel.reload,
        else => if (self.timer_interrupts_taken == 0) channel.reload else return null,
    };
    // Round up, so we never wake before the interrupt is due.
    const ns = (@as(u128, ticks_until) * std.time.ns_per_s + frequency_hz - 1) / frequency_hz;
    return start + @as(u64, @intCast(ns));
}

/// Has channel 0 produced a new interrupt since the last call? In the
/// periodic modes it fires once per period; in mode 0 once, when the count
/// runs out. Interrupts missed while the guest was busy are merged into
/// one, as they would be on real hardware.
pub fn takeTimerInterrupt(self: *Pit, now_ns: u64) bool {
    const channel = &self.channels[0];
    if (channel.started_ns == null) return false;
    const ticks = channel.ticksSince(now_ns);
    const fired: u64 = switch (channel.mode) {
        2, 3, 6, 7 => ticks / channel.reload,
        else => @intFromBool(ticks >= channel.reload),
    };
    if (fired <= self.timer_interrupts_taken) return false;
    self.timer_interrupts_taken = fired;
    return true;
}

// ---------------------------------------------------------------------------
// Tests: the sequences Linux uses to measure the CPU's speed.
// ---------------------------------------------------------------------------

/// The moment `ticks` timer ticks have passed (rounded up to whole ns).
fn afterTicks(ticks: u64) u64 {
    return ticks * std.time.ns_per_s / frequency_hz + 1;
}

fn readCount(pit: *Pit, now_ns: u64) u16 {
    const low = pit.read(0x42, now_ns);
    const high = pit.read(0x42, now_ns);
    return @as(u16, high) << 8 | low;
}

test "channel 2 counts down in real time once its gate is open" {
    var pit: Pit = .{};
    pit.write(0x61, 0x01, 0); // gate on, speaker off
    pit.write(0x43, 0xB0, 0); // channel 2, low-then-high, mode 0
    pit.write(0x42, 0xFF, 0);
    pit.write(0x42, 0xFF, 0); // count 0xFFFF
    try std.testing.expectEqual(@as(u16, 0xFFFF), readCount(&pit, 0));
    // 1 ms later: 1193 ticks gone.
    try std.testing.expectEqual(@as(u16, 0xFFFF - 1193), readCount(&pit, std.time.ns_per_ms));
}

test "mode 0 output goes high when the count runs out" {
    var pit: Pit = .{};
    pit.write(0x61, 0x01, 0);
    pit.write(0x43, 0xB0, 0);
    // Linux's slow calibration: 10 ms worth of ticks.
    const latch: u16 = @intCast(frequency_hz / 100);
    pit.write(0x42, @truncate(latch), 0);
    pit.write(0x42, @truncate(latch >> 8), 0);

    try std.testing.expect(pit.read(0x61, 9 * std.time.ns_per_ms) & 0x20 == 0);
    try std.testing.expect(pit.read(0x61, 11 * std.time.ns_per_ms) & 0x20 != 0);
}

test "a latch command freezes the count until both bytes are read" {
    var pit: Pit = .{};
    pit.write(0x43, 0x34, 0); // channel 0, low-then-high, mode 2
    pit.write(0x40, 0x00, 0);
    pit.write(0x40, 0x10, 0); // count 0x1000
    pit.write(0x43, 0x00, afterTicks(100)); // latch channel 0
    const low = pit.read(0x40, afterTicks(900)); // later reads still see the latch
    const high = pit.read(0x40, afterTicks(900));
    try std.testing.expectEqual(@as(u16, 0x1000 - 100), @as(u16, high) << 8 | low);
}

test "periodic mode reloads instead of wrapping" {
    var pit: Pit = .{};
    pit.write(0x43, 0x34, 0); // channel 0, mode 2
    pit.write(0x40, 100, 0);
    pit.write(0x40, 0, 0); // count 100
    const after_250_ticks = afterTicks(250);
    pit.write(0x43, 0x00, after_250_ticks);
    const low = pit.read(0x40, after_250_ticks);
    _ = pit.read(0x40, after_250_ticks);
    try std.testing.expectEqual(@as(u8, 50), low);
}

test "channel 0 interrupts once per period" {
    var pit: Pit = .{};
    pit.write(0x43, 0x34, 0); // channel 0, mode 2
    const per_ms: u16 = 1193; // about 1 ms
    pit.write(0x40, @truncate(per_ms), 0);
    pit.write(0x40, @truncate(per_ms >> 8), 0);
    try std.testing.expect(!pit.takeTimerInterrupt(500 * std.time.ns_per_us));
    try std.testing.expect(pit.takeTimerInterrupt(1100 * std.time.ns_per_us));
    try std.testing.expect(!pit.takeTimerInterrupt(1200 * std.time.ns_per_us)); // same period
    try std.testing.expect(pit.takeTimerInterrupt(5 * std.time.ns_per_ms)); // missed ones merge
    try std.testing.expect(pit.timerArmed()); // periodic: keeps going
}

test "the next timer interrupt is one period ahead" {
    var pit: Pit = .{};
    pit.write(0x43, 0x34, 0); // channel 0, mode 2
    pit.write(0x40, 0x9C, 0);
    pit.write(0x40, 0x2E, 0); // 11932 ticks: 10 ms
    const first = pit.nextTimerInterruptNs().?;
    try std.testing.expect(first >= 10 * std.time.ns_per_ms and first < 10 * std.time.ns_per_ms + 1000);
    try std.testing.expect(pit.takeTimerInterrupt(first));
    try std.testing.expect(pit.nextTimerInterruptNs().? > first);
}

test "a one-shot count disarms the timer once it fires" {
    var pit: Pit = .{};
    pit.write(0x43, 0x30, 0); // channel 0, mode 0
    pit.write(0x40, 0xA9, 0);
    pit.write(0x40, 0x04, 0); // 1193 ticks
    try std.testing.expect(pit.timerArmed());
    try std.testing.expect(pit.takeTimerInterrupt(2 * std.time.ns_per_ms));
    try std.testing.expect(!pit.timerArmed());
}

test "closed gate stops channel 2" {
    var pit: Pit = .{};
    pit.write(0x43, 0xB0, 0);
    pit.write(0x42, 0x00, 0);
    pit.write(0x42, 0x10, 0); // gate is closed: loaded, not counting
    try std.testing.expectEqual(@as(u16, 0x1000), readCount(&pit, std.time.ns_per_ms));
}

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
