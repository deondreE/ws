//! The program that runs *inside* the VM.
//!
//! There's no operating system in the guest yet, just 64-bit x86 machine
//! code. boot.zig has already switched the CPU into 64-bit mode, so this is
//! the first thing it runs. The program walks through a message one byte at
//! a time and writes each byte to I/O port 0x3F8, the classic serial port
//! (COM1).
//!
//! Every `out` instruction stops the guest and hands control to our code
//! (a "VM exit"). We print the byte and resume the guest. That loop is the
//! heart of every virtual machine monitor.
//!
//! Assembly, with each instruction's offset from the start of the program:
//!
//!   +0x00  mov dx, 0x3F8            ; DX = serial port number
//!   +0x04  lea rsi, [rip + message] ; RSI = address of the first character
//!   +0x0B  next:
//!          lodsb                    ; AL = byte at [RSI], then RSI += 1
//!   +0x0C  test al, al              ; is it the 0 terminator?
//!   +0x0E  jz done                  ; yes: jump to `hlt`
//!   +0x10  out dx, al               ; write AL to the port -> VM exit
//!   +0x11  jmp next                 ; go round again
//!   +0x13  done:
//!          hlt                      ; stop the CPU -> VM exit
//!   +0x14  message: "...", 0
//!
//! `lea rsi, [rip + message]` finds the message *relative to the current
//! instruction*, a 64-bit-only feature. So this program works wherever it's
//! loaded; boot.zig picks the address.

const std = @import("std");

/// I/O port the guest writes characters to.
pub const serial_port: u16 = 0x3F8;

pub const message = "Hello from 64-bit long mode!\n";

const code_len = 0x14;

/// Distance from the end of the `lea` instruction (offset 0x0B) to the message.
const message_offset: u32 = code_len - 0x0B;

const code = [code_len]u8{
    0x66, 0xBA, @truncate(serial_port), @truncate(serial_port >> 8), // mov dx, 0x3F8
    0x48, 0x8D, 0x35, // lea rsi, [rip + ...
    @truncate(message_offset),       @truncate(message_offset >> 8), // ... message_offset]
    @truncate(message_offset >> 16), @truncate(message_offset >> 24),
    0xAC, // lodsb
    0x84, 0xC0, // test al, al
    0x74, 0x03, // jz +3 (to hlt)
    0xEE, // out dx, al
    0xEB, 0xF8, // jmp -8 (to lodsb)
    0xF4, // hlt
};

/// The complete program: code followed by the 0-terminated message.
pub const image = code ++ message.* ++ [_]u8{0};

// ---------------------------------------------------------------------------
// Tests. A tiny interpreter for exactly the 8 instructions above lets us
// check the program, including every jump offset, without a hypervisor.
// ---------------------------------------------------------------------------

const Cpu = struct {
    mem: []u8,
    rip: u64,
    rsi: u64 = 0,
    al: u8 = 0,
    dx: u16 = 0,
    zero_flag: bool = false,

    fn byte(self: *Cpu, offset: u64) u8 {
        return self.mem[self.rip + offset];
    }

    fn jumpRelative(self: *Cpu, instruction_len: u64, rel: i8) void {
        const next: i64 = @intCast(self.rip + instruction_len);
        self.rip = @intCast(next + rel);
    }

    /// Runs until `hlt`, collecting everything written to the serial port.
    fn run(self: *Cpu, out: []u8) ![]u8 {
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
                0xEE => { // out dx, al
                    if (self.dx != serial_port) return error.WrongPort;
                    out[len] = self.al;
                    len += 1;
                    self.rip += 1;
                },
                0xEB => self.jumpRelative(2, @bitCast(self.byte(1))), // jmp rel8
                0xF4 => return out[0..len], // hlt
                else => return error.UnknownInstruction,
            }
        }
        return error.NeverHalted;
    }
};

test "guest program prints the message and halts" {
    var mem: [0x9000]u8 = @splat(0);
    const load_address = 0x8000; // the same address boot.zig uses
    @memcpy(mem[load_address..][0..image.len], &image);

    var cpu: Cpu = .{ .mem = &mem, .rip = load_address };
    var out: [128]u8 = undefined;
    try std.testing.expectEqualStrings(message, try cpu.run(&out));
}

test "program is position independent" {
    // Loaded somewhere else, it must still find its message.
    var mem: [0x9000]u8 = @splat(0);
    @memcpy(mem[0x100..][0..image.len], &image);

    var cpu: Cpu = .{ .mem = &mem, .rip = 0x100 };
    var out: [128]u8 = undefined;
    try std.testing.expectEqualStrings(message, try cpu.run(&out));
}
