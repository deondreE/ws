//! The Windows terminal, connected to the guest's serial port.
//!
//! Normally Windows' console waits for Enter, prints what you type and
//! handles Ctrl-C itself. A guest shell needs every key as it's pressed, so
//! `enterRawMode` turns all of that off, and turns on "virtual terminal"
//! mode in both directions: arrow keys arrive as the escape codes Linux
//! expects, and colours and cursor moves from Linux are drawn properly.
//! `restore` puts everything back.
//!
//! A background thread reads keys and puts them in `queue`. The VM's run
//! loop takes them out and feeds them to the serial chip (see Devices.zig).
//! Because the CPU might be busy or asleep in the guest, the thread also
//! calls `wake` after each key, which makes the VM stop and look.
//!
//! Ctrl-] quits ws, like telnet. Ctrl-C goes to the guest.
//!
//! See bottom of file for license notice.

const std = @import("std");
const kernel32 = @import("kernel32.zig");

const Console = @This();

/// Ctrl-] (ASCII "group separator").
pub const quit_key: u8 = 0x1D;

input: ?kernel32.HANDLE,
output: ?kernel32.HANDLE,
/// What to put back in `restore`; null if it wasn't a console (a pipe or
/// a file), which we leave alone.
saved_input_mode: ?u32 = null,
saved_output_mode: ?u32 = null,
saved_input_code_page: u32 = 0,
saved_output_code_page: u32 = 0,
/// Points at `shared.queue`, which outlives every run.
queue: *InputQueue = &shared.queue,

/// Something to call when input arrives: in practice, "kick the VM".
pub const Waker = struct {
    context: *anyopaque,
    wakeFn: *const fn (context: *anyopaque) void,

    fn wake(self: Waker) void {
        self.wakeFn(self.context);
    }
};

pub fn enterRawMode() Console {
    // A fresh run starts with an empty queue and no quit request. The key
    // thread may still be running from an earlier run in this process.
    shared.queue.drain();
    var console: Console = .{
        .input = kernel32.GetStdHandle(kernel32.STD_INPUT_HANDLE),
        .output = kernel32.GetStdHandle(kernel32.STD_OUTPUT_HANDLE),
        .saved_input_code_page = kernel32.GetConsoleCP(),
        .saved_output_code_page = kernel32.GetConsoleOutputCP(),
    };
    // UTF-8 both ways, so accents and symbols survive the trip.
    _ = kernel32.SetConsoleCP(kernel32.CP_UTF8);
    _ = kernel32.SetConsoleOutputCP(kernel32.CP_UTF8);

    if (console.input) |handle| {
        var mode: u32 = 0;
        if (kernel32.GetConsoleMode(handle, &mode) != 0) {
            console.saved_input_mode = mode;
            const off = kernel32.ENABLE_PROCESSED_INPUT | kernel32.ENABLE_LINE_INPUT | kernel32.ENABLE_ECHO_INPUT;
            _ = kernel32.SetConsoleMode(handle, (mode & ~off) | kernel32.ENABLE_VIRTUAL_TERMINAL_INPUT);
        }
    }
    if (console.output) |handle| {
        var mode: u32 = 0;
        if (kernel32.GetConsoleMode(handle, &mode) != 0) {
            console.saved_output_mode = mode;
            _ = kernel32.SetConsoleMode(handle, mode | kernel32.ENABLE_PROCESSED_OUTPUT |
                kernel32.ENABLE_VIRTUAL_TERMINAL_PROCESSING);
        }
    }
    return console;
}

pub fn restore(self: *Console) void {
    // First cut the key thread off from the VM, which is about to go.
    setWaker(null);
    if (self.input) |handle| if (self.saved_input_mode) |mode| {
        _ = kernel32.SetConsoleMode(handle, mode);
    };
    if (self.output) |handle| if (self.saved_output_mode) |mode| {
        _ = kernel32.SetConsoleMode(handle, mode);
    };
    _ = kernel32.SetConsoleCP(self.saved_input_code_page);
    _ = kernel32.SetConsoleOutputCP(self.saved_output_code_page);
}

/// Starts the background thread that reads keys. It runs until ws exits:
/// it's usually blocked waiting for a key, and Windows ends it with the
/// process.
pub fn startReading(self: *Console, waker: Waker) !void {
    const handle = self.input orelse return;
    setWaker(waker);
    if (shared.thread_started) return;
    const thread = try std.Thread.spawn(.{}, readLoop, .{ handle, self.queue });
    thread.detach();
    shared.thread_started = true;
}

/// What the key thread shares with the rest of ws. A global, because the
/// thread may still be blocked in ReadFile long after the run that started
/// it has ended.
const Shared = struct {
    queue: InputQueue = .{},
    waker: ?Waker = null,
    /// A tiny spin lock around `waker`: it's held only while calling or
    /// changing it, so clearing the waker waits out a wake in progress.
    waker_lock: std.atomic.Value(bool) = .init(false),
    thread_started: bool = false,

    fn lock(self: *Shared) void {
        while (self.waker_lock.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.atomic.spinLoopHint();
        }
    }

    fn unlock(self: *Shared) void {
        self.waker_lock.store(false, .release);
    }
};

var shared: Shared = .{};

fn setWaker(waker: ?Waker) void {
    shared.lock();
    defer shared.unlock();
    shared.waker = waker;
}

fn wakeVm() void {
    shared.lock();
    defer shared.unlock();
    if (shared.waker) |waker| waker.wake();
}

fn readLoop(handle: kernel32.HANDLE, queue: *InputQueue) void {
    var buffer: [256]u8 = undefined;
    while (true) {
        var count: u32 = 0;
        if (kernel32.ReadFile(handle, &buffer, buffer.len, &count, null) == 0 or count == 0) return; // end of input
        for (buffer[0..count]) |byte| {
            if (byte == quit_key) {
                queue.quit_requested.store(true, .release);
                wakeVm();
                return;
            }
            // If the guest isn't reading, wait for room rather than drop
            // keys, but give up once nobody is listening any more.
            while (!queue.push(byte)) {
                if (queue.quitRequested()) return;
                wakeVm();
                kernel32.Sleep(1);
            }
        }
        wakeVm();
    }
}

/// Bytes from the key-reading thread to the VM's run loop.
///
/// A ring buffer with one writer and one reader needs no lock: the writer
/// only moves `head`, the reader only moves `tail`, and atomic loads and
/// stores make each side see the other's progress safely.
pub const InputQueue = struct {
    const capacity = 4096;

    buffer: [capacity]u8 = undefined,
    /// Total bytes ever written. Only the writer changes it.
    head: std.atomic.Value(usize) = .init(0),
    /// Total bytes ever read. Only the reader changes it.
    tail: std.atomic.Value(usize) = .init(0),
    /// Set when the user pressed the quit key.
    quit_requested: std.atomic.Value(bool) = .init(false),

    /// Writer side. Returns false if full.
    pub fn push(self: *InputQueue, byte: u8) bool {
        const head = self.head.load(.monotonic);
        if (head - self.tail.load(.acquire) == capacity) return false;
        self.buffer[head % capacity] = byte;
        self.head.store(head + 1, .release); // publish the byte
        return true;
    }

    /// Reader side. Returns null if empty.
    pub fn pop(self: *InputQueue) ?u8 {
        const tail = self.tail.load(.monotonic);
        if (tail == self.head.load(.acquire)) return null;
        const byte = self.buffer[tail % capacity];
        self.tail.store(tail + 1, .release); // free the slot
        return byte;
    }

    /// Reader side: throws away everything waiting, and the quit request.
    pub fn drain(self: *InputQueue) void {
        while (self.pop()) |_| {}
        self.quit_requested.store(false, .release);
    }

    pub fn quitRequested(self: *const InputQueue) bool {
        return self.quit_requested.load(.acquire);
    }
};

test "input queue: first in, first out" {
    var queue: InputQueue = .{};
    try std.testing.expect(queue.push('l'));
    try std.testing.expect(queue.push('s'));
    try std.testing.expectEqual(@as(?u8, 'l'), queue.pop());
    try std.testing.expectEqual(@as(?u8, 's'), queue.pop());
    try std.testing.expectEqual(@as(?u8, null), queue.pop());
}

test "input queue: refuses bytes when full" {
    var queue: InputQueue = .{};
    for (0..InputQueue.capacity) |_| try std.testing.expect(queue.push('x'));
    try std.testing.expect(!queue.push('y'));
    _ = queue.pop();
    try std.testing.expect(queue.push('y'));
}

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
