//! The programs that run *inside* the VM.
//!
//! There's no operating system in the guest yet, just 64-bit x86 machine
//! code. boot.zig has already switched the CPU into 64-bit mode, so these
//! bytes are the first thing it runs.
//!
//! Guests talk to the host through two I/O ports:
//!
//!   0x3F8  serial port (COM1): each byte written is printed by ws
//!   0x501  exit port: the byte written is the guest's exit code; the run ends
//!
//! Every `out` instruction stops the guest and hands control to our code
//! (a "VM exit"). That loop is the heart of every virtual machine monitor.

const std = @import("std");

pub const serial_port: u16 = @import("Uart.zig").com1_base;
pub const exit_port: u16 = @import("Devices.zig").exit_port;

pub const Program = struct {
    name: []const u8,
    description: []const u8,
    image: []const u8,
};

/// Every program `ws run` knows about.
pub const programs = [_]Program{
    .{
        .name = "hello",
        .description = "prints a message and exits with code 0",
        .image = &printAndExit("Hello from 64-bit long mode!\n", 0),
    },
    .{
        .name = "fail",
        .description = "prints an error and exits with code 3",
        .image = &printAndExit("Something went wrong in the guest.\n", 3),
    },
    .{
        .name = "spin",
        .description = "loops forever, so the time limit has to stop it",
        .image = &spin,
    },
};

pub fn find(name: []const u8) ?Program {
    for (programs) |program| {
        if (std.mem.eql(u8, program.name, name)) return program;
    }
    return null;
}

// ---------------------------------------------------------------------------
// The programs, as machine code
// ---------------------------------------------------------------------------

/// Machine code that prints `text`, then exits with `exit_code`.
///
/// Assembly, with each instruction's offset from the start of the program:
///
///   +0x00  mov dx, 0x3F8            ; DX = serial port
///   +0x04  lea rsi, [rip + text]    ; RSI = address of the first character
///   +0x0B  next:
///          lodsb                    ; AL = byte at [RSI], then RSI += 1
///   +0x0C  test al, al              ; is it the 0 terminator?
///   +0x0E  jz done                  ; yes: jump to `done`
///   +0x10  out dx, al               ; write AL to the serial port -> VM exit
///   +0x11  jmp next                 ; go round again
///   +0x13  done:
///          mov al, exit_code        ; AL = exit code
///   +0x15  mov dx, 0x501            ; DX = exit port
///   +0x19  out dx, al               ; report it -> VM exit, run ends
///   +0x1A  hlt                      ; never reached under ws
///   +0x1B  text: "...", 0
///
/// `lea rsi, [rip + text]` finds the text *relative to the current
/// instruction*, so the program works wherever it's loaded.
fn printAndExit(comptime text: []const u8, comptime exit_code: u8) [print_and_exit_len + text.len + 1]u8 {
    const code = [print_and_exit_len]u8{
        0x66, 0xBA, lo(serial_port), hi(serial_port), // mov dx, 0x3F8
        0x48, 0x8D, 0x35, // lea rsi, [rip + ...
        text_offset, 0x00, 0x00, 0x00, // ... text_offset] (a 32-bit offset)
        0xAC, // lodsb
        0x84, 0xC0, // test al, al
        0x74, 0x03, // jz +3 (to done)
        0xEE, // out dx, al
        0xEB, 0xF8, // jmp -8 (to next)
        0xB0, exit_code, // mov al, exit_code
        0x66, 0xBA, lo(exit_port), hi(exit_port), // mov dx, 0x501
        0xEE, // out dx, al
        0xF4, // hlt
    };
    return code ++ text[0..text.len].* ++ [_]u8{0};
}

const print_and_exit_len = 0x1B;

/// Distance from the end of the `lea` instruction (offset 0x0B) to the text.
const text_offset: u8 = print_and_exit_len - 0x0B;

/// `jmp $`: jump to itself forever. It never causes a VM exit, so only the
/// watchdog can stop it.
const spin = [_]u8{ 0xEB, 0xFE };

fn lo(value: u16) u8 {
    return @truncate(value);
}

fn hi(value: u16) u8 {
    return @truncate(value >> 8);
}

// ---------------------------------------------------------------------------
// Tests. A tiny interpreter for exactly the instructions above lets us check
// every program, including every jump offset, without a hypervisor.
// ---------------------------------------------------------------------------

const Cpu = struct {
    mem: []u8,
    rip: u64,
    rsi: u64 = 0,
    al: u8 = 0,
    dx: u16 = 0,
    zero_flag: bool = false,

    const Result = struct { output: []const u8, exit_code: ?u8 };

    fn byte(self: *Cpu, offset: u64) u8 {
        return self.mem[self.rip + offset];
    }

    fn jumpRelative(self: *Cpu, instruction_len: u64, rel: i8) void {
        const next: i64 = @intCast(self.rip + instruction_len);
        self.rip = @intCast(next + rel);
    }

    /// Runs until the program exits or halts, collecting its serial output.
    fn run(self: *Cpu, out: []u8) !Result {
        var len: usize = 0;
        for (0..10_000) |_| {
            switch (self.byte(0)) {
                0x66 => { // mov dx, imm16
                    if (self.byte(1) != 0xBA) return error.UnknownInstruction;
                    self.dx = std.mem.readInt(u16, self.mem[self.rip + 2 ..][0..2], .little);
                    self.rip += 4;
                },
                0x48 => { // lea rsi, [rip + rel32]
                    if (self.byte(1) != 0x8D or self.byte(2) != 0x35) return error.UnknownInstruction;
                    const rel = std.mem.readInt(i32, self.mem[self.rip + 3 ..][0..4], .little);
                    self.rip += 7;
                    self.rsi = @intCast(@as(i64, @intCast(self.rip)) + rel);
                },
                0xAC => { // lodsb
                    self.al = self.mem[self.rsi];
                    self.rsi += 1;
                    self.rip += 1;
                },
                0x84 => { // test al, al
                    self.zero_flag = self.al == 0;
                    self.rip += 2;
                },
                0x74 => { // jz rel8
                    if (self.zero_flag) {
                        self.jumpRelative(2, @bitCast(self.byte(1)));
                    } else {
                        self.rip += 2;
                    }
                },
                0xB0 => { // mov al, imm8
                    self.al = self.byte(1);
                    self.rip += 2;
                },
                0xEE => { // out dx, al
                    switch (self.dx) {
                        serial_port => {
                            out[len] = self.al;
                            len += 1;
                        },
                        exit_port => return .{ .output = out[0..len], .exit_code = self.al },
                        else => return error.WrongPort,
                    }
                    self.rip += 1;
                },
                0xEB => self.jumpRelative(2, @bitCast(self.byte(1))), // jmp rel8
                0xF4 => return .{ .output = out[0..len], .exit_code = null }, // hlt
                else => return error.UnknownInstruction,
            }
        }
        return error.NeverHalted;
    }
};

fn runInInterpreter(program_name: []const u8, load_address: usize, out: []u8) !Cpu.Result {
    const program = find(program_name).?;
    const mem = try std.testing.allocator.alloc(u8, 0x9000);
    defer std.testing.allocator.free(mem);
    @memset(mem, 0);
    @memcpy(mem[load_address..][0..program.image.len], program.image);

    var cpu: Cpu = .{ .mem = mem, .rip = load_address };
    const result = try cpu.run(out);
    // `out` outlives `mem`, so the result stays valid.
    return result;
}

test "hello prints its message and exits with code 0" {
    var out: [128]u8 = undefined;
    const result = try runInInterpreter("hello", 0x8000, &out);
    try std.testing.expectEqualStrings("Hello from 64-bit long mode!\n", result.output);
    try std.testing.expectEqual(@as(?u8, 0), result.exit_code);
}

test "fail exits with code 3" {
    var out: [128]u8 = undefined;
    const result = try runInInterpreter("fail", 0x8000, &out);
    try std.testing.expectEqualStrings("Something went wrong in the guest.\n", result.output);
    try std.testing.expectEqual(@as(?u8, 3), result.exit_code);
}

test "spin never stops on its own" {
    var out: [128]u8 = undefined;
    try std.testing.expectError(error.NeverHalted, runInInterpreter("spin", 0x8000, &out));
}

test "programs are position independent" {
    // Loaded somewhere else, hello must still find its text.
    var out: [128]u8 = undefined;
    const result = try runInInterpreter("hello", 0x100, &out);
    try std.testing.expectEqualStrings("Hello from 64-bit long mode!\n", result.output);
}

test "program names are unique" {
    for (programs, 0..) |a, i| {
        for (programs[i + 1 ..]) |b| try std.testing.expect(!std.mem.eql(u8, a.name, b.name));
    }
}

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
