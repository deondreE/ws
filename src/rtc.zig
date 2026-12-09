//! An imitation of the PC's real-time clock (the MC146818 "CMOS" chip).
//!
//! This is the battery-backed clock that keeps the date while a PC is off.
//! Linux reads it once at boot to set its own clock. Our version reports
//! the host's current date and time (UTC).
//!
//! The chip is reached through two ports: write a register number to 0x70,
//! then read or write that register through 0x71. Bit 7 of the number
//! written to 0x70 controls NMI interrupts on real hardware; we ignore it.
//!
//!   register  meaning
//!   --------  -----------------------------------------------
//!   0x00      seconds
//!   0x02      minutes
//!   0x04      hours
//!   0x06      day of the week (1 = Sunday)
//!   0x07      day of the month
//!   0x08      month
//!   0x09      year within the century (0-99)
//!   0x0A      status A: bit 7 = "update in progress"
//!   0x0B      status B: bit 1 = 24-hour clock, bit 2 = binary (not BCD)
//!   0x0C      status C: interrupt flags
//!   0x0D      status D: bit 7 = "the time is valid" (battery OK)
//!   0x32      century
//!
//! Why this mattered: in 0.1.0 Linux read port 0x71 over a million times.
//! It was waiting for the "update in progress" bit to clear before reading
//! the time, and an empty port reads 0xFF, so the bit never cleared.

const std = @import("std");

pub const index_port: u16 = 0x70;
pub const data_port: u16 = 0x71;

const reg = struct {
    const seconds = 0x00;
    const minutes = 0x02;
    const hours = 0x04;
    const day_of_week = 0x06;
    const day_of_month = 0x07;
    const month = 0x08;
    const year = 0x09;
    const status_a = 0x0A;
    const status_b = 0x0B;
    const status_c = 0x0C;
    const status_d = 0x0D;
    const century = 0x32;
};

const status_b_24_hour: u8 = 1 << 1;
const status_b_binary: u8 = 1 << 2;

/// Status A: no update in progress (bit 7 clear), standard 32.768 kHz
/// crystal divider and 1024 Hz rate (0x26), like a real PC.
const status_a_value: u8 = 0x26;
/// Status D: the battery is fine, so the time is valid.
const status_d_valid: u8 = 1 << 7;

const Rtc = @This();

// The chip's state: these fields are the struct -----------------------------

/// Which register port 0x71 reads and writes.
selected: u8 = 0,
/// 24-hour clock, values in BCD: the PC default.
status_b: u8 = status_b_24_hour,
/// 114 bytes of general-purpose CMOS memory, for anything else.
ram: [128]u8 = @splat(0),

pub fn owns(port: u16) bool {
    return port == index_port or port == data_port;
}

pub fn write(self: *Rtc, port: u16, value: u8) void {
    if (port == index_port) {
        self.selected = value & 0x7F; // bit 7 is the NMI mask
        return;
    }
    switch (self.selected) {
        // Linux may switch between BCD and binary, or 12/24 hours.
        reg.status_b => self.status_b = value,
        // Setting the clock isn't supported: the host owns the time.
        reg.seconds...reg.status_a, reg.status_c, reg.status_d, reg.century => {},
        else => self.ram[self.selected] = value,
    }
}

/// Reads the selected register. `unix_seconds` is the current time.
pub fn read(self: *const Rtc, port: u16, unix_seconds: i64) u8 {
    if (port == index_port) return self.selected;

    const time = DateTime.fromUnix(unix_seconds);
    return switch (self.selected) {
        reg.seconds => self.encode(time.second),
        reg.minutes => self.encode(time.minute),
        reg.hours => self.encode(time.hour),
        reg.day_of_week => self.encode(time.day_of_week),
        reg.day_of_month => self.encode(time.day),
        reg.month => self.encode(time.month),
        reg.year => self.encode(@intCast(time.year % 100)),
        reg.century => self.encode(@intCast(time.year / 100)),
        reg.status_a => status_a_value,
        reg.status_b => self.status_b,
        reg.status_c => 0,
        reg.status_d => status_d_valid,
        else => self.ram[self.selected],
    };
}

/// The chip stores numbers either in binary or as BCD, where each
/// decimal digit gets 4 bits: 59 is stored as 0x59.
fn encode(self: *const Rtc, value: u8) u8 {
    if (self.status_b & status_b_binary != 0) return value;
    return toBcd(value);
}

pub fn toBcd(value: u8) u8 {
    return (value / 10) << 4 | (value % 10);
}

/// A calendar date and time in UTC.
pub const DateTime = struct {
    year: u16,
    month: u8, // 1-12
    day: u8, // 1-31
    hour: u8,
    minute: u8,
    second: u8,
    day_of_week: u8, // 1 = Sunday ... 7 = Saturday

    pub fn fromUnix(unix_seconds: i64) DateTime {
        const epoch = std.time.epoch;
        const seconds: epoch.EpochSeconds = .{ .secs = @intCast(@max(unix_seconds, 0)) };
        const day = seconds.getEpochDay();
        const year_day = day.calculateYearDay();
        const month_day = year_day.calculateMonthDay();
        const time = seconds.getDaySeconds();
        return .{
            .year = year_day.year,
            .month = month_day.month.numeric(),
            .day = @as(u8, month_day.day_index) + 1,
            .hour = time.getHoursIntoDay(),
            .minute = time.getMinutesIntoHour(),
            .second = time.getSecondsIntoMinute(),
            // 1 January 1970 was a Thursday (day 5 when Sunday is 1).
            .day_of_week = @intCast((day.day + 4) % 7 + 1),
        };
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

/// Friday 4 December 2026, 21:05:09 UTC.
const sample_time: i64 = 1_796_418_309;

fn readRegister(rtc: *Rtc, register: u8) u8 {
    rtc.write(index_port, register);
    return rtc.read(data_port, sample_time);
}

test "converts Unix time to a calendar date" {
    const t = DateTime.fromUnix(sample_time);
    try std.testing.expectEqual(@as(u16, 2026), t.year);
    try std.testing.expectEqual(@as(u8, 12), t.month);
    try std.testing.expectEqual(@as(u8, 4), t.day);
    try std.testing.expectEqual(@as(u8, 21), t.hour);
    try std.testing.expectEqual(@as(u8, 5), t.minute);
    try std.testing.expectEqual(@as(u8, 9), t.second);
    try std.testing.expectEqual(@as(u8, 6), t.day_of_week); // Friday
}

test "reports the time in BCD by default" {
    var rtc: Rtc = .{};
    try std.testing.expectEqual(@as(u8, 0x21), readRegister(&rtc, 0x04)); // hours
    try std.testing.expectEqual(@as(u8, 0x26), readRegister(&rtc, 0x09)); // year
    try std.testing.expectEqual(@as(u8, 0x20), readRegister(&rtc, 0x32)); // century
}

test "switches to binary when Linux asks" {
    var rtc: Rtc = .{};
    rtc.write(index_port, 0x0B);
    rtc.write(data_port, status_b_24_hour | status_b_binary);
    try std.testing.expectEqual(@as(u8, 21), readRegister(&rtc, 0x04));
}

test "never reports an update in progress, and the time is valid" {
    var rtc: Rtc = .{};
    try std.testing.expectEqual(@as(u8, 0), readRegister(&rtc, 0x0A) & 0x80);
    try std.testing.expect(readRegister(&rtc, 0x0D) & 0x80 != 0);
}

test "the NMI bit doesn't change which register is selected" {
    var rtc: Rtc = .{};
    rtc.write(index_port, 0x80 | 0x04);
    try std.testing.expectEqual(@as(u8, 0x21), rtc.read(data_port, sample_time));
}

test "general CMOS memory keeps what was written" {
    var rtc: Rtc = .{};
    rtc.write(index_port, 0x40);
    rtc.write(data_port, 0x5A);
    try std.testing.expectEqual(@as(u8, 0x5A), readRegister(&rtc, 0x40));
}

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
