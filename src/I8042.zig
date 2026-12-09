//! An imitation of the PC's keyboard controller, the Intel 8042 (new in 0.4.2).
//!
//! No keyboard or mouse is attached: the guest types through the serial
//! port. But Linux looks for this chip at boot, and with nothing at ports
//! 0x60/0x64 it read the status port 20,019 times (one VM exit each, half
//! of all exits in a whole boot) before giving up. This chip answers every
//! setup command at once, says nothing is plugged in, and so Linux moves on
//! in a few dozen exits.
//!
//!   port 0x64 read   status: bit 0 = a byte is waiting at 0x60,
//!                    bit 2 = self-test passed, bit 5 = it's from the mouse,
//!                    bit 6 = the device didn't answer (timeout)
//!   port 0x64 write  a controller command (below)
//!   port 0x60 read   the waiting byte
//!   port 0x60 write  the data a command asked for, or a byte for the keyboard
//!
//! Commands Linux uses (drivers/input/serio/i8042.c):
//!   0x20 read the "command byte" (CTR)   0x60 write it
//!   0xA7/0xA8 mouse port off/on          0xAD/0xAE keyboard port off/on
//!   0xA9 mouse port test (1 = broken)    0xAB keyboard port test (0 = ok)
//!   0xAA controller self-test (0x55)     0xD2/0xD3 echo a byte as keyboard/mouse
//!   0xD4 send a byte to the mouse        0xFE / 0xF0-0xFF bit 0: reset the CPU
//!
//! It's also the classic way to reboot a PC: Linux's `reboot=k`.

const std = @import("std");

const I8042 = @This();

pub const data_port: u16 = 0x60;
pub const command_port: u16 = 0x64;
/// The keyboard's interrupt line.
pub const keyboard_irq: u4 = 1;

const status_output_full: u8 = 1 << 0;
const status_system: u8 = 1 << 2;
const status_command: u8 = 1 << 3;
const status_aux_data: u8 = 1 << 5;
const status_timeout: u8 = 1 << 6;

const ctr_keyboard_interrupt: u8 = 1 << 0;
const ctr_aux_interrupt: u8 = 1 << 1;
const ctr_keyboard_disabled: u8 = 1 << 4;
const ctr_aux_disabled: u8 = 1 << 5;

/// The controller's own "command byte": interrupts off, both ports off,
/// as a BIOS that found no devices would leave it.
ctr: u8 = ctr_keyboard_disabled | ctr_aux_disabled,
/// Bytes waiting to be read at port 0x60, with their status bits.
queue: [8]Byte = undefined,
queue_start: usize = 0,
queue_len: usize = 0,
/// A command waiting for its data byte at port 0x60.
pending: ?u8 = null,
/// The last write was to the command port (status bit 3).
last_was_command: bool = false,
/// The guest asked for a CPU reset.
reset_requested: bool = false,

const Byte = struct { value: u8, flags: u8 = 0 };

pub fn owns(port: u16) bool {
    return port == data_port or port == command_port;
}

pub fn read(self: *I8042, port: u16) u8 {
    if (port == command_port) return self.status();
    if (self.queue_len == 0) return 0;
    const byte = self.queue[self.queue_start];
    self.queue_start = (self.queue_start + 1) % self.queue.len;
    self.queue_len -= 1;
    return byte.value;
}

pub fn write(self: *I8042, port: u16, value: u8) void {
    if (port == command_port) {
        self.last_was_command = true;
        self.command(value);
        return;
    }
    self.last_was_command = false;
    const cmd = self.pending orelse {
        // A byte for the keyboard. There's no keyboard: it times out.
        self.push(.{ .value = 0xFF, .flags = status_timeout });
        return;
    };
    self.pending = null;
    switch (cmd) {
        0x60 => self.ctr = value,
        0xD1 => if (value & 1 == 0) {
            self.reset_requested = true; // output port bit 0 low: reset
        },
        0xD2 => self.push(.{ .value = value }),
        // Mouse-port loopback: a real mouse port marks the echo as mouse
        // data. Without that mark, Linux concludes there's no mouse port.
        0xD3 => self.push(.{ .value = value }),
        // A byte for the mouse. There's no mouse: it times out.
        0xD4 => self.push(.{ .value = 0xFF, .flags = status_aux_data | status_timeout }),
        else => {},
    }
}

/// The keyboard's interrupt line: high while a keyboard byte waits and the
/// guest asked for keyboard interrupts.
pub fn keyboardInterrupt(self: *const I8042) bool {
    if (self.queue_len == 0 or self.ctr & ctr_keyboard_interrupt == 0) return false;
    return self.queue[self.queue_start].flags & status_aux_data == 0;
}

fn command(self: *I8042, value: u8) void {
    switch (value) {
        0x20 => self.push(.{ .value = self.ctr }),
        0x60, 0xD1, 0xD2, 0xD3, 0xD4 => self.pending = value,
        0xA7 => self.ctr |= ctr_aux_disabled,
        0xA8 => self.ctr &= ~ctr_aux_disabled,
        // The loopback test answered without the "mouse" bit, so Linux
        // tries this one: 1 means the mouse port's clock line is stuck.
        0xA9 => self.push(.{ .value = 0x01 }),
        0xAA => self.push(.{ .value = 0x55 }),
        0xAB => self.push(.{ .value = 0x00 }),
        0xAD => self.ctr |= ctr_keyboard_disabled,
        0xAE => self.ctr &= ~ctr_keyboard_disabled,
        0xF0...0xFF => if (value & 1 == 0) {
            self.reset_requested = true; // pulse output bit 0: reset (0xFE)
        },
        else => {},
    }
}

fn status(self: *const I8042) u8 {
    var value: u8 = status_system;
    if (self.last_was_command) value |= status_command;
    if (self.queue_len > 0) value |= status_output_full | self.queue[self.queue_start].flags;
    return value;
}

fn push(self: *I8042, byte: Byte) void {
    if (self.queue_len == self.queue.len) return; // full: dropped, like the chip
    self.queue[(self.queue_start + self.queue_len) % self.queue.len] = byte;
    self.queue_len += 1;
}

// ---------------------------------------------------------------------------
// Tests: Linux's own sequences from drivers/input/serio/i8042.c.
// ---------------------------------------------------------------------------

/// What `i8042_command` does: send the command, its data, read the answer.
fn linuxCommand(chip: *I8042, cmd: u8, param: ?u8) ?u8 {
    chip.write(command_port, cmd);
    if (param) |p| chip.write(data_port, p);
    if (chip.read(command_port) & status_output_full == 0) return null;
    return chip.read(data_port);
}

test "nothing waiting at first, so Linux's flush finishes at once" {
    var chip: I8042 = .{};
    try std.testing.expectEqual(@as(u8, 0), chip.read(command_port) & status_output_full);
}

test "the command byte reads back what was written" {
    var chip: I8042 = .{};
    const ctr = linuxCommand(&chip, 0x20, null).?;
    _ = linuxCommand(&chip, 0x60, ctr | ctr_keyboard_interrupt);
    try std.testing.expectEqual(ctr | ctr_keyboard_interrupt, linuxCommand(&chip, 0x20, null).?);
}

test "self-test passes" {
    var chip: I8042 = .{};
    try std.testing.expectEqual(@as(?u8, 0x55), linuxCommand(&chip, 0xAA, null));
}

test "the mouse check finds no mouse" {
    var chip: I8042 = .{};
    // AUX_LOOP: the echo comes back without the mouse bit, so the loop
    // test fails...
    chip.write(command_port, 0xD3);
    chip.write(data_port, 0x5A);
    try std.testing.expectEqual(@as(u8, 0), chip.read(command_port) & status_aux_data);
    _ = chip.read(data_port);
    // ...and AUX_TEST reports the port broken.
    try std.testing.expectEqual(@as(?u8, 0x01), linuxCommand(&chip, 0xA9, null));
}

test "a byte for the missing keyboard times out, with an interrupt if enabled" {
    var chip: I8042 = .{};
    _ = linuxCommand(&chip, 0x60, ctr_keyboard_interrupt);
    chip.write(data_port, 0xF2); // "identify yourself"
    try std.testing.expect(chip.read(command_port) & status_timeout != 0);
    try std.testing.expect(chip.keyboardInterrupt());
    try std.testing.expectEqual(@as(u8, 0xFF), chip.read(data_port));
    try std.testing.expect(!chip.keyboardInterrupt());
}

test "0xFE resets the CPU" {
    var chip: I8042 = .{};
    chip.write(command_port, 0xFE);
    try std.testing.expect(chip.reset_requested);
}

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
