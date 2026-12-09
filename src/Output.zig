//! Guest output, written to the console by its own thread (new in 0.4.2).
//!
//! Writing to the Windows console takes a millisecond or more. In 0.4 the
//! run loop did it itself, between two trips into the guest. A guest that
//! is timing something sees that as one instruction taking a millisecond:
//! Linux 4.19 measures the CPU's speed by timing thousands of reads of the
//! PC timer, and gives up if any one of them takes ten times longer than
//! the fastest ("tsc: Unable to calibrate against PIT"). Then it doesn't
//! trust its fastest clock, and keeps time in coarse 10 ms steps.
//!
//! Now the run loop only copies bytes into a ring buffer, and this thread
//! writes them out. `writer` is what the run loop writes to; it behaves
//! like any other `std.Io.Writer`.
//!
//! One writer thread (the run loop) and one reader thread (this one), so no
//! lock: the same scheme as Console.InputQueue.

const std = @import("std");

const Output = @This();

pub const capacity = 64 * 1024;

ring: [capacity]u8 = undefined,
/// Total bytes ever pushed. Only the run loop changes it.
head: std.atomic.Value(usize) = .init(0),
/// Total bytes ever written out. Only the output thread changes it.
tail: std.atomic.Value(usize) = .init(0),
running: std.atomic.Value(bool) = .init(false),
thread: ?std.Thread = null,
/// Where the bytes end up. Only the output thread touches it while running.
target: *std.Io.Writer,
/// How the output thread waits when there's nothing to write.
idle: Idle,

/// The run loop's side.
writer: std.Io.Writer = .{
    .vtable = &.{ .drain = drain },
    .buffer = &.{},
},
writer_buffer: [512]u8 = undefined,

/// A short pause, about half a millisecond. Injected, so tests can use a
/// plain yield and ws can use its high-resolution Windows timer.
pub const Idle = struct {
    context: ?*anyopaque = null,
    pauseFn: *const fn (context: ?*anyopaque) void = yieldPause,

    fn pause(self: Idle) void {
        self.pauseFn(self.context);
    }

    fn yieldPause(_: ?*anyopaque) void {
        std.Thread.yield() catch {};
    }
};

/// Call once `self` is at its final address.
pub fn init(self: *Output) void {
    self.writer.buffer = &self.writer_buffer;
    self.writer.end = 0;
}

pub fn start(self: *Output) !void {
    self.running.store(true, .release);
    self.thread = try std.Thread.spawn(.{}, loop, .{self});
}

/// Waits until everything written so far is out, then stops the thread.
pub fn stop(self: *Output) void {
    self.writer.flush() catch {};
    self.running.store(false, .release);
    if (self.thread) |thread| thread.join();
    self.thread = null;
    // Anything pushed after the thread stopped (there shouldn't be any).
    _ = self.writeOut() catch 0;
    self.target.flush() catch {};
}

fn loop(self: *Output) void {
    self.loopOrFail() catch {}; // the console went away: nothing to do
}

fn loopOrFail(self: *Output) std.Io.Writer.Error!void {
    while (true) {
        // Read `running` first: if it was already false, every byte pushed
        // before the stop is visible to the writeOut below.
        const still_running = self.running.load(.acquire);
        if (try self.writeOut() > 0) {
            try self.target.flush();
            continue;
        }
        if (!still_running) return;
        self.idle.pause();
    }
}

/// Output thread: moves everything waiting into `target`. Returns how
/// many bytes it moved.
fn writeOut(self: *Output) std.Io.Writer.Error!usize {
    const tail = self.tail.load(.monotonic);
    const head = self.head.load(.acquire);
    if (head == tail) return 0;
    var start_at = tail;
    while (start_at != head) {
        const offset = start_at % capacity;
        const len = @min(head - start_at, capacity - offset);
        try self.target.writeAll(self.ring[offset..][0..len]);
        start_at += len;
    }
    self.tail.store(head, .release); // free the space
    return head - tail;
}

/// Run loop: copies `bytes` into the ring, waiting for room if the
/// console can't keep up.
fn push(self: *Output, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len > 0) {
        const head = self.head.load(.monotonic);
        const free = capacity - (head - self.tail.load(.acquire));
        if (free == 0) {
            std.Thread.yield() catch {};
            continue;
        }
        const offset = head % capacity;
        const len = @min(rest.len, free, capacity - offset);
        @memcpy(self.ring[offset..][0..len], rest[0..len]);
        self.head.store(head + len, .release); // publish
        rest = rest[len..];
    }
}

fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
    const self: *Output = @alignCast(@fieldParentPtr("writer", w));
    self.push(w.buffer[0..w.end]);
    w.end = 0;
    var consumed: usize = 0;
    for (data[0 .. data.len - 1]) |bytes| {
        self.push(bytes);
        consumed += bytes.len;
    }
    const last = data[data.len - 1];
    for (0..splat) |_| self.push(last);
    return consumed + last.len * splat;
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "everything written arrives, in order, even far more than the ring holds" {
    var sink: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sink.deinit();
    const output = try std.testing.allocator.create(Output);
    defer std.testing.allocator.destroy(output);
    output.* = .{ .target = &sink.writer, .idle = .{} };
    output.init();
    try output.start();

    var expected: std.ArrayList(u8) = .empty;
    defer expected.deinit(std.testing.allocator);
    for (0..20_000) |i| {
        try output.writer.print("line {d}\n", .{i});
        try expected.print(std.testing.allocator, "line {d}\n", .{i});
        if (i % 7 == 0) try output.writer.flush();
    }
    try output.writer.splatByteAll('x', 100);
    try expected.appendNTimes(std.testing.allocator, 'x', 100);
    output.stop();

    try std.testing.expect(expected.items.len > capacity * 2);
    try std.testing.expectEqualStrings(expected.items, sink.written());
}

test "stop with nothing written" {
    var sink: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sink.deinit();
    var output: Output = .{ .target = &sink.writer, .idle = .{} };
    output.init();
    try output.start();
    output.stop();
    try std.testing.expectEqual(@as(usize, 0), sink.written().len);
}

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
