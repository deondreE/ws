//! An imitation of the 16550 UART, the serial chip behind COM1 on every PC.
//!
//! This file is a struct: its top-level fields below are the chip's state,
//! and `const Uart = @This();` gives the type a name inside the file. Other
//! files use it with `const Uart = @import("Uart.zig");`.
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
//! Interrupts (new in 0.3): the chip raises its interrupt line (IRQ 4 for
//! COM1) when it has received a character, or when it's ready to send the
//! next one, if Linux has asked for that interrupt in the interrupt enable
//! register. Linux's terminal driver depends on both: it reads typed
//! characters when the "received" interrupt arrives, and sends the shell's
//! output a few characters per "ready to send" interrupt.

const std = @import("std");

const Uart = @This();

pub const com1_base: u16 = 0x3F8;
pub const com1_irq: u4 = 4;
/// The second serial port: ws's data channel for --out (0.4.2).
pub const com2_base: u16 = 0x2F8;
pub const com2_irq: u4 = 3;
pub const register_count = 8;

/// Bigger than a real 16550's 16-byte FIFO, so fast typing or pasting
/// doesn't drop characters while Linux catches up.
pub const receive_capacity = 256;

// Register bits ------------------------------------------------------------

const ier_received_data: u8 = 1 << 0; // interrupt when a character arrives
const ier_transmit_empty: u8 = 1 << 1; // interrupt when ready to send

const iir_no_interrupt: u8 = 0x01;
const iir_transmit_empty: u8 = 0x02;
const iir_received_data: u8 = 0x04;
const iir_fifos_enabled: u8 = 0xC0; // how Linux spots a 16550A

const fcr_enable_fifo: u8 = 1 << 0;
const fcr_clear_receive: u8 = 1 << 1;

const lcr_divisor_latch: u8 = 1 << 7; // DLAB

const mcr_out2: u8 = 1 << 3; // on PCs, connects the chip to its interrupt line
const mcr_loopback: u8 = 1 << 4;

const lsr_data_ready: u8 = 1 << 0;
const lsr_transmit_holding_empty: u8 = 1 << 5;
const lsr_transmitter_empty: u8 = 1 << 6;

/// Modem status when not in loopback: the "other end" is connected and
/// ready (Data Carrier Detect, Data Set Ready, Clear To Send).
const msr_connected: u8 = 0x80 | 0x20 | 0x10;

// The chip's state: these fields are the struct ------------------------------

base: u16 = com1_base,

interrupt_enable: u8 = 0,
line_control: u8 = 0,
modem_control: u8 = 0,
scratch: u8 = 0,
divisor: u16 = 0,
fifo_enabled: bool = false,

/// Characters received and not yet read by the guest, oldest first.
received: [receive_capacity]u8 = undefined,
received_start: usize = 0,
received_len: usize = 0,

/// A "ready to send" interrupt is waiting to be noticed. Set whenever the
/// transmit register empties (immediately, since we send instantly);
/// cleared when Linux reads it from the interrupt identification register.
transmit_empty_pending: bool = false,

// Talking to the host --------------------------------------------------------

/// Is `port` one of this chip's 8 registers?
pub fn owns(self: *const Uart, port: u16) bool {
    return port >= self.base and port < self.base + register_count;
}

/// A character typed on the host. Returns false if the buffer is full.
pub fn receive(self: *Uart, char: u8) bool {
    if (self.received_len == receive_capacity) return false;
    self.received[(self.received_start + self.received_len) % receive_capacity] = char;
    self.received_len += 1;
    return true;
}

pub fn receiveSpace(self: *const Uart) usize {
    return receive_capacity - self.received_len;
}

/// The chip's interrupt line: high while an enabled interrupt is waiting.
/// On a PC the line only reaches the interrupt controller when Linux has
/// switched on the OUT2 signal.
pub fn interruptLine(self: *const Uart) bool {
    if (self.modem_control & mcr_out2 == 0) return false;
    return self.pendingInterrupt() != iir_no_interrupt;
}

// Talking to the guest -------------------------------------------------------

/// The guest wrote `value` to `port`. Returns the byte to print, if the
/// write was a character being sent.
pub fn write(self: *Uart, port: u16, value: u8) ?u8 {
    switch (port - self.base) {
        0 => {
            if (self.dlab()) {
                self.divisor = (self.divisor & 0xFF00) | value;
                return null;
            }
            // We "send" instantly, so the transmit register is empty again.
            self.transmit_empty_pending = true;
            // In loopback mode, sent bytes come straight back as input.
            if (self.modem_control & mcr_loopback != 0) {
                _ = self.receive(value);
                return null;
            }
            return value;
        },
        1 => if (self.dlab()) {
            self.divisor = (self.divisor & 0x00FF) | (@as(u16, value) << 8);
        } else {
            const was_enabled = self.interrupt_enable & ier_transmit_empty != 0;
            self.interrupt_enable = value & 0x0F;
            // Enabling "ready to send" while ready raises it at once.
            if (!was_enabled and value & ier_transmit_empty != 0) self.transmit_empty_pending = true;
        },
        2 => {
            self.fifo_enabled = value & fcr_enable_fifo != 0;
            if (value & fcr_clear_receive != 0) self.received_len = 0;
        },
        3 => self.line_control = value,
        4 => self.modem_control = value & 0x1F,
        7 => self.scratch = value,
        else => {}, // 5 and 6 are read-only
    }
    return null;
}

/// The guest read `port`.
pub fn read(self: *Uart, port: u16) u8 {
    return switch (port - self.base) {
        0 => if (self.dlab()) @truncate(self.divisor) else self.takeReceived(),
        1 => if (self.dlab()) @truncate(self.divisor >> 8) else self.interrupt_enable,
        2 => self.readInterruptIdentification(),
        3 => self.line_control,
        4 => self.modem_control,
        5 => self.lineStatus(),
        6 => self.modemStatus(),
        7 => self.scratch,
        else => unreachable,
    };
}

// Internals ------------------------------------------------------------------

fn dlab(self: *const Uart) bool {
    return self.line_control & lcr_divisor_latch != 0;
}

fn takeReceived(self: *Uart) u8 {
    if (self.received_len == 0) return 0;
    const char = self.received[self.received_start];
    self.received_start = (self.received_start + 1) % receive_capacity;
    self.received_len -= 1;
    return char;
}

/// The highest-priority enabled interrupt, as the IIR would report it.
fn pendingInterrupt(self: *const Uart) u8 {
    if (self.interrupt_enable & ier_received_data != 0 and self.received_len > 0) return iir_received_data;
    if (self.interrupt_enable & ier_transmit_empty != 0 and self.transmit_empty_pending) return iir_transmit_empty;
    return iir_no_interrupt;
}

fn readInterruptIdentification(self: *Uart) u8 {
    const pending = self.pendingInterrupt();
    // Reading the IIR is how the guest acknowledges "ready to send".
    if (pending == iir_transmit_empty) self.transmit_empty_pending = false;
    return pending | (if (self.fifo_enabled) iir_fifos_enabled else 0);
}

fn lineStatus(self: *const Uart) u8 {
    var status = lsr_transmit_holding_empty | lsr_transmitter_empty;
    if (self.received_len > 0) status |= lsr_data_ready;
    return status;
}

/// In loopback mode, the chip wires its outputs back to its inputs.
/// Linux checks this to confirm a real UART is present.
fn modemStatus(self: *const Uart) u8 {
    if (self.modem_control & mcr_loopback == 0) return msr_connected;
    const mcr = self.modem_control;
    var msr: u8 = 0;
    if (mcr & 0x02 != 0) msr |= 0x10; // RTS  -> CTS
    if (mcr & 0x01 != 0) msr |= 0x20; // DTR  -> DSR
    if (mcr & 0x04 != 0) msr |= 0x40; // OUT1 -> RI
    if (mcr & 0x08 != 0) msr |= 0x80; // OUT2 -> DCD
    return msr;
}

// ---------------------------------------------------------------------------
// Tests: the same checks Linux's 8250 driver makes.
// ---------------------------------------------------------------------------

test "writing to the transmit register produces a byte to print" {
    var uart: Uart = .{};
    try std.testing.expectEqual(@as(?u8, 'A'), uart.write(com1_base, 'A'));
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
    _ = uart.write(com1_base + 4, mcr_loopback | 0x08 | 0x02);
    try std.testing.expectEqual(@as(u8, 0x80 | 0x10), uart.read(com1_base + 6) & 0xF0);
    try std.testing.expectEqual(@as(?u8, null), uart.write(com1_base, 'z'));
}

test "enabling FIFOs makes the chip identify as a 16550A" {
    var uart: Uart = .{};
    _ = uart.write(com1_base + 2, fcr_enable_fifo);
    try std.testing.expectEqual(@as(u8, 0xC1), uart.read(com1_base + 2));
}

test "typed characters are read back in order and raise the interrupt" {
    var uart: Uart = .{};
    _ = uart.write(com1_base + 4, mcr_out2); // connect the interrupt line
    _ = uart.write(com1_base + 1, ier_received_data);
    try std.testing.expect(!uart.interruptLine());

    try std.testing.expect(uart.receive('l'));
    try std.testing.expect(uart.receive('s'));
    try std.testing.expect(uart.interruptLine());
    try std.testing.expect(uart.read(com1_base + 5) & lsr_data_ready != 0);
    try std.testing.expectEqual(@as(u8, iir_received_data), uart.read(com1_base + 2) & 0x0F);

    try std.testing.expectEqual(@as(u8, 'l'), uart.read(com1_base));
    try std.testing.expectEqual(@as(u8, 's'), uart.read(com1_base));
    try std.testing.expect(!uart.interruptLine());
}

test "ready-to-send interrupt: raised when enabled, cleared by reading IIR" {
    var uart: Uart = .{};
    _ = uart.write(com1_base + 4, mcr_out2);
    _ = uart.write(com1_base + 1, ier_transmit_empty);
    try std.testing.expect(uart.interruptLine());
    try std.testing.expectEqual(@as(u8, iir_transmit_empty), uart.read(com1_base + 2) & 0x0F);
    try std.testing.expect(!uart.interruptLine());
    // Sending a character empties the register again: another interrupt.
    _ = uart.write(com1_base, 'x');
    try std.testing.expect(uart.interruptLine());
}

test "without OUT2 the interrupt never reaches the line" {
    var uart: Uart = .{};
    _ = uart.write(com1_base + 1, ier_received_data);
    _ = uart.receive('a');
    try std.testing.expect(!uart.interruptLine());
}

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
