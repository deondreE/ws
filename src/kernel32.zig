//! The few Windows functions ws calls directly, declared by hand.
//!
//! No C headers and no C library: each `extern "kernel32" fn` names a
//! function exported by kernel32.dll, which every Windows program can use.
//! (Moved here from whp.zig in 0.3, when the console functions joined them.)

pub const BOOL = c_int;
pub const HANDLE = *anyopaque;

// Loading DLLs ---------------------------------------------------------------

pub const LOAD_LIBRARY_SEARCH_SYSTEM32: u32 = 0x0000_0800;

pub extern "kernel32" fn LoadLibraryExW(
    name: [*:0]const u16,
    reserved: ?*anyopaque,
    flags: u32,
) callconv(.winapi) ?*anyopaque;

pub extern "kernel32" fn GetProcAddress(
    module: *anyopaque,
    name: [*:0]const u8,
) callconv(.winapi) ?*const anyopaque;

// Memory ---------------------------------------------------------------------

pub const MEM_COMMIT: u32 = 0x0000_1000;
pub const MEM_RESERVE: u32 = 0x0000_2000;
pub const MEM_RELEASE: u32 = 0x0000_8000;
pub const PAGE_READWRITE: u32 = 0x04;

pub extern "kernel32" fn VirtualAlloc(
    address: ?*anyopaque,
    size: usize,
    allocation_type: u32,
    protect: u32,
) callconv(.winapi) ?*anyopaque;

pub extern "kernel32" fn VirtualFree(
    address: *anyopaque,
    size: usize,
    free_type: u32,
) callconv(.winapi) BOOL;

// Time -----------------------------------------------------------------------

/// Pauses the calling thread. Windows rounds up to its timer resolution,
/// often 1 to 16 ms.
pub extern "kernel32" fn Sleep(milliseconds: u32) callconv(.winapi) void;

// Precise waits (new in 0.3.1): a "waitable timer" with high resolution
// wakes a thread within about half a millisecond, where Sleep(1) may take 16.

pub const CREATE_WAITABLE_TIMER_HIGH_RESOLUTION: u32 = 0x0000_0002;
pub const TIMER_ALL_ACCESS: u32 = 0x001F_0003;
pub const INFINITE: u32 = 0xFFFF_FFFF;

pub extern "kernel32" fn CreateWaitableTimerExW(
    attributes: ?*anyopaque,
    name: ?[*:0]const u16,
    flags: u32,
    access: u32,
) callconv(.winapi) ?HANDLE;

/// `due_time` in 100 ns units; negative means "from now".
pub extern "kernel32" fn SetWaitableTimer(
    timer: HANDLE,
    due_time: *const i64,
    period_ms: i32,
    completion_routine: ?*anyopaque,
    completion_argument: ?*anyopaque,
    resume_system: BOOL,
) callconv(.winapi) BOOL;

pub extern "kernel32" fn WaitForSingleObject(handle: HANDLE, milliseconds: u32) callconv(.winapi) u32;
pub extern "kernel32" fn CloseHandle(handle: HANDLE) callconv(.winapi) BOOL;

/// Sleeps for a number of nanoseconds, as precisely as Windows allows.
pub const PreciseSleeper = struct {
    timer: ?HANDLE,

    pub fn init() PreciseSleeper {
        // High resolution needs Windows 10 (version 1803) or later; fall
        // back to an ordinary timer, then to Sleep.
        const timer = CreateWaitableTimerExW(null, null, CREATE_WAITABLE_TIMER_HIGH_RESOLUTION, TIMER_ALL_ACCESS) orelse
            CreateWaitableTimerExW(null, null, 0, TIMER_ALL_ACCESS);
        return .{ .timer = timer };
    }

    pub fn deinit(self: *PreciseSleeper) void {
        if (self.timer) |timer| _ = CloseHandle(timer);
    }

    pub fn sleepNs(self: *PreciseSleeper, ns: u64) void {
        const timer = self.timer orelse return Sleep(@intCast(@max(1, ns / 1_000_000)));
        const due: i64 = -@as(i64, @intCast(@max(1, ns / 100))); // relative, 100 ns units
        if (SetWaitableTimer(timer, &due, 0, null, null, 0) == 0) return Sleep(1);
        _ = WaitForSingleObject(timer, INFINITE);
    }
};

// The console (new in 0.3) ---------------------------------------------------

pub const STD_INPUT_HANDLE: u32 = @bitCast(@as(i32, -10));
pub const STD_OUTPUT_HANDLE: u32 = @bitCast(@as(i32, -11));

/// Input modes.
pub const ENABLE_PROCESSED_INPUT: u32 = 0x0001; // Ctrl-C handled by Windows
pub const ENABLE_LINE_INPUT: u32 = 0x0002; // wait for Enter
pub const ENABLE_ECHO_INPUT: u32 = 0x0004; // Windows prints what you type
pub const ENABLE_VIRTUAL_TERMINAL_INPUT: u32 = 0x0200; // arrow keys as escape codes

/// Output modes.
pub const ENABLE_PROCESSED_OUTPUT: u32 = 0x0001;
pub const ENABLE_VIRTUAL_TERMINAL_PROCESSING: u32 = 0x0004; // understand escape codes

pub const CP_UTF8: u32 = 65001;

pub extern "kernel32" fn GetStdHandle(which: u32) callconv(.winapi) ?HANDLE;
pub extern "kernel32" fn GetConsoleMode(console: HANDLE, mode: *u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetConsoleMode(console: HANDLE, mode: u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetConsoleCP(code_page: u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn SetConsoleOutputCP(code_page: u32) callconv(.winapi) BOOL;
pub extern "kernel32" fn GetConsoleCP() callconv(.winapi) u32;
pub extern "kernel32" fn GetConsoleOutputCP() callconv(.winapi) u32;

pub extern "kernel32" fn ReadFile(
    file: HANDLE,
    buffer: [*]u8,
    bytes_to_read: u32,
    bytes_read: ?*u32,
    overlapped: ?*anyopaque,
) callconv(.winapi) BOOL;

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
