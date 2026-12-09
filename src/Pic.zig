//! An imitation of the PC's interrupt controller: two Intel 8259 chips.
//!
//! Devices don't interrupt the CPU directly. Each has an interrupt line
//! (IRQ) into this controller, which decides which request goes first and
//! tells the CPU an interrupt *vector*: a number that selects the handler.
//!
//!   master chip  ports 0x20/0x21  IRQs 0-7   (IRQ 0 timer, IRQ 4 COM1, ...)
//!   slave chip   ports 0xA0/0xA1  IRQs 8-15  (wired into the master's IRQ 2)
//!
//! Linux sets each chip up with four "initialization command words":
//!   ICW1 (to the command port, bit 4 set): start setup
//!   ICW2: the vector for IRQ 0 of this chip (Linux uses 0x30 and 0x38)
//!   ICW3: how the two chips are wired together
//!   ICW4: mode details
//! and then talks to it with "operation command words":
//!   OCW1 (data port): which IRQs to ignore (the mask)
//!   OCW2 (command port): "end of interrupt" when a handler finishes
//!   OCW3 (command port): which status register a read returns
//!
//! Each chip tracks requests in three 8-bit registers, one bit per IRQ:
//!   IRR  requested and waiting
//!   ISR  being handled right now (set when the CPU takes it)
//!   IMR  masked: ignored
//! Lower IRQ numbers have higher priority. A request waits while an
//! interrupt of equal or higher priority is still being handled.
//!
//! In 0.2 Linux checked for this chip, found nothing ("Using NULL legacy
//! PIC"), and so couldn't give the serial port an interrupt. Without that,
//! the terminal can't receive keystrokes.

const std = @import("std");

const Pic = @This();

pub const master_command: u16 = 0x20;
pub const master_data: u16 = 0x21;
pub const slave_command: u16 = 0xA0;
pub const slave_data: u16 = 0xA1;
/// "Edge/level control" registers, one per chip. Stored, not used.
pub const elcr_ports = [2]u16{ 0x4D0, 0x4D1 };

const cascade_irq: u3 = 2; // the master's IRQ 2 is the slave chip

/// One 8259 chip.
pub const Chip = struct {
    irr: u8 = 0,
    isr: u8 = 0,
    imr: u8 = 0xFF, // everything masked until set up
    vector_base: u8 = 0,
    /// The level each IRQ line had last time, to spot rising edges.
    lines: u8 = 0,
    /// Which init word comes next on the data port (0 = setup finished).
    init_step: u2 = 0,
    expects_icw4: bool = false,
    /// ICW1 said there's only one chip, so no ICW3 follows.
    single: bool = false,
    /// OCW3: whether a command-port read returns ISR (true) or IRR.
    read_isr: bool = false,
    elcr: u8 = 0,

    /// An IRQ line changed. A rising edge records a request.
    fn setLine(self: *Chip, irq: u3, high: bool) void {
        const bit = @as(u8, 1) << irq;
        if (high and self.lines & bit == 0) self.irr |= bit;
        if (high) self.lines |= bit else self.lines &= ~bit;
    }

    /// The IRQ that would go to the CPU now, if any.
    fn highestRequest(self: *const Chip) ?u3 {
        const ready = self.irr & ~self.imr;
        for (0..8) |i| {
            const bit = @as(u8, 1) << @intCast(i);
            if (self.isr & bit != 0) return null; // a higher priority is in service
            if (ready & bit != 0) return @intCast(i);
        }
        return null;
    }

    fn writeCommand(self: *Chip, value: u8) void {
        if (value & 0x10 != 0) { // ICW1: start setup
            self.* = .{ .elcr = self.elcr, .lines = self.lines, .imr = 0 };
            self.expects_icw4 = value & 0x01 != 0;
            self.single = value & 0x02 != 0;
            self.init_step = 1;
        } else if (value & 0x08 != 0) { // OCW3
            if (value & 0x02 != 0) self.read_isr = value & 0x01 != 0;
        } else { // OCW2: end of interrupt
            const specific = value & 0x40 != 0;
            const is_eoi = value & 0x20 != 0;
            if (!is_eoi) return;
            if (specific) {
                self.isr &= ~(@as(u8, 1) << @truncate(value));
            } else if (self.isr != 0) {
                // Clear the highest-priority interrupt in service.
                self.isr &= self.isr - 1;
            }
        }
    }

    fn writeData(self: *Chip, value: u8) void {
        switch (self.init_step) {
            0 => self.imr = value, // OCW1: the mask
            1 => { // ICW2: vector base (low 3 bits are ignored)
                self.vector_base = value & 0xF8;
                self.init_step = if (!self.single) 2 else if (self.expects_icw4) 3 else 0;
            },
            2 => { // ICW3: wiring. Nothing to store.
                self.init_step = if (self.expects_icw4) 3 else 0;
            },
            3 => self.init_step = 0, // ICW4: mode. Nothing to store.
        }
    }

    fn readCommand(self: *const Chip) u8 {
        return if (self.read_isr) self.isr else self.irr;
    }
};

// The two chips: the fields of this struct ----------------------------------

master: Chip = .{},
slave: Chip = .{},
/// How many interrupts each IRQ line has delivered to the CPU (new in
/// 0.3.1, for the report at the end of a run).
delivered: [16]u32 = @splat(0),

pub fn owns(port: u16) bool {
    return switch (port) {
        master_command, master_data, slave_command, slave_data, elcr_ports[0], elcr_ports[1] => true,
        else => false,
    };
}

/// A device's interrupt line changed. `irq` is 0-15.
pub fn setLine(self: *Pic, irq: u4, high: bool) void {
    if (irq < 8) {
        self.master.setLine(@intCast(irq), high);
    } else {
        self.slave.setLine(@intCast(irq - 8), high);
    }
}

/// A short pulse on an IRQ line, as a timer tick produces.
pub fn pulse(self: *Pic, irq: u4) void {
    self.setLine(irq, true);
    self.setLine(irq, false);
}

/// Is there an interrupt for the CPU? Doesn't change anything.
pub fn hasRequest(self: *const Pic) bool {
    return self.vectorFor(self.master.highestRequest() orelse return false) != null;
}

fn vectorFor(self: *const Pic, master_irq: u3) ?u8 {
    if (master_irq != cascade_irq) return self.master.vector_base + master_irq;
    const slave_irq = self.slave.highestRequest() orelse return null;
    return self.slave.vector_base + slave_irq;
}

/// The CPU takes the highest-priority interrupt: mark it "in service" and
/// return its vector. Returns null if nothing is waiting.
pub fn acknowledge(self: *Pic) ?u8 {
    const master_irq = self.master.highestRequest() orelse return null;
    const master_bit = @as(u8, 1) << master_irq;
    if (master_irq != cascade_irq) {
        self.master.irr &= ~master_bit;
        self.master.isr |= master_bit;
        self.delivered[master_irq] += 1;
        return self.master.vector_base + master_irq;
    }
    const slave_irq = self.slave.highestRequest() orelse return null;
    const slave_bit = @as(u8, 1) << slave_irq;
    self.slave.irr &= ~slave_bit;
    self.slave.isr |= slave_bit;
    // The cascade line stays requested while the slave has more waiting.
    if (self.slave.irr & ~self.slave.imr == 0) self.master.irr &= ~master_bit;
    self.master.isr |= master_bit;
    self.delivered[@as(usize, slave_irq) + 8] += 1;
    return self.slave.vector_base + slave_irq;
}

pub fn write(self: *Pic, port: u16, value: u8) void {
    switch (port) {
        master_command => self.master.writeCommand(value),
        master_data => self.master.writeData(value),
        slave_command => self.slave.writeCommand(value),
        slave_data => self.slave.writeData(value),
        elcr_ports[0] => self.master.elcr = value,
        elcr_ports[1] => self.slave.elcr = value,
        else => unreachable,
    }
    // The slave's requests show up on the master's cascade line.
    self.master.setLine(cascade_irq, self.slave.irr & ~self.slave.imr != 0);
}

pub fn read(self: *const Pic, port: u16) u8 {
    return switch (port) {
        master_command => self.master.readCommand(),
        master_data => self.master.imr,
        slave_command => self.slave.readCommand(),
        slave_data => self.slave.imr,
        elcr_ports[0] => self.master.elcr,
        elcr_ports[1] => self.slave.elcr,
        else => unreachable,
    };
}

/// Called after device lines change, so slave requests reach the master.
pub fn updateCascade(self: *Pic) void {
    self.master.setLine(cascade_irq, self.slave.irr & ~self.slave.imr != 0);
}

// ---------------------------------------------------------------------------
// Tests: Linux's own setup sequence (arch/x86/kernel/i8259.c).
// ---------------------------------------------------------------------------

fn linuxSetup(pic: *Pic) void {
    // probe_8259A: mask everything except the cascade, read it back.
    pic.write(slave_data, 0xFF);
    pic.write(master_data, 0xFB);
    // init_8259A
    pic.write(master_data, 0xFF);
    pic.write(slave_data, 0xFF);
    pic.write(master_command, 0x11); // ICW1: setup, ICW4 follows
    pic.write(master_data, 0x30); // ICW2: IRQ 0 is vector 0x30
    pic.write(master_data, 0x04); // ICW3: slave on IRQ 2
    pic.write(master_data, 0x01); // ICW4: 8086 mode
    pic.write(slave_command, 0x11);
    pic.write(slave_data, 0x38);
    pic.write(slave_data, 0x02);
    pic.write(slave_data, 0x01);
    // ...then restore the masks: everything off except the cascade.
    pic.write(master_data, 0xFB);
    pic.write(slave_data, 0xFF);
}

test "Linux's presence check reads the mask back" {
    var pic: Pic = .{};
    pic.write(master_data, 0xFB);
    try std.testing.expectEqual(@as(u8, 0xFB), pic.read(master_data));
}

test "a serial interrupt becomes vector 0x34, then waits for end-of-interrupt" {
    var pic: Pic = .{};
    linuxSetup(&pic);
    pic.write(master_data, ~@as(u8, 1 << 4)); // unmask IRQ 4 only

    pic.setLine(4, true);
    try std.testing.expect(pic.hasRequest());
    try std.testing.expectEqual(@as(?u8, 0x34), pic.acknowledge());
    try std.testing.expect(!pic.hasRequest());

    // Line still high: no new edge, so no new request even after EOI.
    pic.write(master_command, 0x64); // specific EOI for IRQ 4
    try std.testing.expect(!pic.hasRequest());

    // Line drops and rises again: a new request.
    pic.setLine(4, false);
    pic.setLine(4, true);
    try std.testing.expectEqual(@as(?u8, 0x34), pic.acknowledge());
}

test "masked interrupts wait until unmasked" {
    var pic: Pic = .{};
    linuxSetup(&pic); // everything masked except the cascade
    pic.pulse(0);
    try std.testing.expect(!pic.hasRequest());
    pic.write(master_data, 0xFE); // unmask IRQ 0
    try std.testing.expectEqual(@as(?u8, 0x30), pic.acknowledge());
}

test "higher priority goes first, lower waits for end-of-interrupt" {
    var pic: Pic = .{};
    linuxSetup(&pic);
    pic.write(master_data, 0x00);
    pic.pulse(4);
    pic.pulse(0);
    try std.testing.expectEqual(@as(?u8, 0x30), pic.acknowledge()); // timer first
    try std.testing.expect(!pic.hasRequest()); // serial waits: timer in service
    pic.write(master_command, 0x20); // non-specific EOI
    try std.testing.expectEqual(@as(?u8, 0x34), pic.acknowledge());
}

test "slave interrupts arrive through the master's cascade line" {
    var pic: Pic = .{};
    linuxSetup(&pic);
    pic.write(master_data, 0xFB); // only the cascade unmasked
    pic.write(slave_data, 0xFE); // IRQ 8 unmasked
    pic.pulse(8);
    pic.updateCascade();
    try std.testing.expectEqual(@as(?u8, 0x38), pic.acknowledge());
}

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
