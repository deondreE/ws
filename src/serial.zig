//! An imitation of the 16550 UART, the serial chip behind COM1 on every PC.
//!
//! Linux doesn't just write bytes to the serial port. Its driver first
//! checks that a real chip is there: it reads status registers, writes and
//! reads back a scratch register, turns on "loopback" mode to see its own
//! signals echoed, and looks at FIFO bits to work out the chip model. We
//! answer the way a real 16550A would, so Linux trusts the port and prints
//! its log to it.
//!
//! The chip has 8 registers at consecutive I/O ports (0x3F8-0x3FF for COM1).
//! What a port means depends on whether it's read or written, and on the
//! DLAB bit ("divisor latch access") in the line control register:
//!
//!   offset  read                     write
//!   ------  -----------------------  -------------------------
//!   0       receive buffer           transmit (DLAB=1: divisor low)
//!   1       interrupt enable         interrupt enable (DLAB=1: divisor high)
//!   2       interrupt identification FIFO control
//!   3       line control             line control
//!   4       modem control            modem control
//!   5       line status              -
//!   6       modem status             -
//!   7       scratch                  scratch
//!
//! What we don't imitate yet: receiving input (typing into the guest) and
//! interrupts. Linux works without both by checking the status register in
//! a loop before each byte it sends.

const std = @import("std");

pub const com1_base: u16 = 0x3F8;
pub const register_count = 8;

const lcr_divisor_latch: u8 = 1 << 7; // DLAB.
const mcr_loopback: u8 = 1 << 4;
const fcr_enable_fifo = 1 << 0;

// Line status: "ready to send" bits. We send instantly, so always ready.
const lsr_transmit_holding_empty: u8 = 1 << 5;
const lsr_transmitter_empty: u8 = 1 << 6;

const iir_no_interrupt: u8 = 0x01;
const iir_fields_enabled: u8 = 0xC0;

const msr_connected: u8 = 0x80 | 0x20 | 0x10;

pub const Uart = struct {
    base: u16 = com1_base,

    interrupt_enable: u8 = 0,
    line_control: u8 = 0,
    modem_control: u8 = 0,
    scratch: u8 = 0,
    divisor: u16 = 0,
    fifo_enabled: bool = false,

    pub fn owns(self: *const Uart, port: u16) bool {
        return port >= self.base and port < self.base + register_count;
    }

    pub fn dlab(self: *const Uart) bool {
        return self.line_control & lcr_divisor_latch != 0;
    }

    pub fn write(self: *Uart, port: u16, value: u8) ?u8 {
        switch (port - self.base) {
            0 => {
                if (self.dlab()) {
                    self.divisor = (self.divisor & 0xFF00) | value;
                    return null;
                }
                if (self.modem_control & mcr_loopback != 0) return null;
                return value;
            },
            1 => if (self.dlab()) {
                self.divisor = (self.divisor & 0x00FF) | (@as(u16, value) << 8);
            } else {
                self.interrupt_enable = value & 0x0F;
            },
            2 => self.fifo_enabled = value & fcr_enable_fifo != 0,
            3 => self.line_control = value,
            4 => self.modem_control = value & 0x1F,
            7 => self.scratch = value,
            else => {},
        }
        return null;
    }

    pub fn read(self: *Uart, port: u16) u8 {
        return switch (port - self.base) {
            0 => if (self.dlab()) @truncate(self.divisor) else 0,
            1 => if (self.dlab()) @truncate(self.divisor >> 8) else self.interrupt_enable,
            2 => iir_no_interrupt | (if (self.fifo_enabled) iir_fields_enabled else 0),
            3 => self.line_control,
            4 => self.modem_control,
            5 => lsr_transmit_holding_empty | lsr_transmitter_empty,
            6 => self.modemStatus(),
            7 => self.scratch,
            else => unreachable,
        };
    }

    fn modemStatus(self: *const Uart) u8 {
        if (self.modem_control & mcr_loopback == 0) return msr_connected;
        const mcr = self.modem_control;
        var msr: u8 = 0;
        if (mcr & 0x02 != 0) msr |= 0x10; // RTS -> CTS
        if (mcr & 0x01 != 0) msr |= 0x20; // DTR -> DSR
        if (mcr & 0x04 != 0) msr |= 0x40; // OUT1 -> RI
        if (mcr & 0x08 != 0) msr |= 0x80; // OUT2 -> DCD
        return msr;
    }
};

test "writing to the transmit register produces a byte to print" {
    var uart: Uart = .{};
    try std.testing.expectEqual(@as(?u8, 'A'), uart.write(com1_base, 'A'));
}

test "line status always says ready to send" {
    var uart: Uart = .{};
    try std.testing.expect(uart.read(com1_base + 5) & lsr_transmit_holding_empty != 0);
}

test "divisor latch: same ports, different registers" {
    var uart: Uart = .{};
    _ = uart.write(com1_base + 3, lcr_divisor_latch); // DLAB on
    try std.testing.expectEqual(@as(?u8, null), uart.write(com1_base, 0x01)); // not a character
    _ = uart.write(com1_base + 1, 0x00);
    try std.testing.expectEqual(@as(u16, 1), uart.divisor); // 115200 baud
    _ = uart.write(com1_base + 3, 0x03); // DLAB off, 8 data bits
    try std.testing.expectEqual(@as(?u8, 'x'), uart.write(com1_base, 'x'));
}

test "scratch register keeps what was written" {
    var uart: Uart = .{};
    _ = uart.write(com1_base + 7, 0xA5);
    try std.testing.expectEqual(@as(u8, 0xA5), uart.read(com1_base + 7));
}

test "loopback mirrors modem control into modem status" {
    var uart: Uart = .{};
    // Linux's check: loopback + OUT2 + RTS, expect DCD + CTS back.
    _ = uart.write(com1_base + 4, mcr_loopback | 0x08 | 0x02);
    try std.testing.expectEqual(@as(u8, 0x80 | 0x10), uart.read(com1_base + 6) & 0xF0);
    // Characters sent in loopback mode are not printed.
    try std.testing.expectEqual(@as(?u8, null), uart.write(com1_base, 'z'));
}

test "enabling FIFOs makes the chip identify as a 16550A" {
    var uart: Uart = .{};
    _ = uart.write(com1_base + 2, fcr_enable_fifo);
    try std.testing.expectEqual(@as(u8, 0xC1), uart.read(com1_base + 2));
}

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
