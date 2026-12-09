//! Listing a folder tree on Windows with every file's size and time, without
//! opening a single file (new in 0.4.3).
//!
//! The portable way (walk, then stat each file) asks the file system once
//! per file. FindFirstFileExW returns size and last-write time with each
//! name, many names per call (FIND_FIRST_EX_LARGE_FETCH), so checking a
//! 20,000-file tree for changes costs one listing per folder.
//!
//! Paths go through "\\?\" so trees deeper than 260 characters work.
//! Links and junctions (reparse points) are skipped, as the portable
//! scanner skips links: they could loop, or lead out of the tree.

const std = @import("std");

pub const BOOL = c_int;
pub const HANDLE = *anyopaque;
const INVALID_HANDLE_VALUE: usize = std.math.maxInt(usize);

const FILE_ATTRIBUTE_DIRECTORY: u32 = 0x10;
const FILE_ATTRIBUTE_REPARSE_POINT: u32 = 0x400;
const FindExInfoBasic: c_int = 1;
const FindExSearchNameMatch: c_int = 0;
const FIND_FIRST_EX_LARGE_FETCH: u32 = 2;
const ERROR_FILE_NOT_FOUND: u32 = 2;
const ERROR_NO_MORE_FILES: u32 = 18;

const FILETIME = extern struct { low: u32, high: u32 };

const WIN32_FIND_DATAW = extern struct {
    attributes: u32,
    creation_time: FILETIME,
    last_access_time: FILETIME,
    last_write_time: FILETIME,
    size_high: u32,
    size_low: u32,
    reserved0: u32,
    reserved1: u32,
    file_name: [260]u16,
    alternate_file_name: [14]u16,
};

comptime {
    // As in minwinbase.h.
    std.debug.assert(@sizeOf(WIN32_FIND_DATAW) == 592);
}

extern "kernel32" fn FindFirstFileExW(
    file_name: [*:0]const u16,
    info_level: c_int,
    find_data: *WIN32_FIND_DATAW,
    search_op: c_int,
    search_filter: ?*anyopaque,
    flags: u32,
) callconv(.winapi) usize;
extern "kernel32" fn FindNextFileW(find: usize, find_data: *WIN32_FIND_DATAW) callconv(.winapi) BOOL;
extern "kernel32" fn FindClose(find: usize) callconv(.winapi) BOOL;
extern "kernel32" fn GetLastError() callconv(.winapi) u32;

pub const Entry = struct {
    /// Relative to the root, with '/' between folders.
    relative: []const u8,
    is_directory: bool,
    size: u64,
    /// Last write time, in nanoseconds since 1970 (as std.Io.File.Stat).
    mtime_ns: i96,
};

/// Lists everything under `root` (an absolute path), folders included.
pub fn scan(arena: std.mem.Allocator, root: []const u8) ![]Entry {
    var entries: std.ArrayList(Entry) = .empty;
    try scanFolder(arena, root, "", &entries);
    return entries.items;
}

fn scanFolder(arena: std.mem.Allocator, root: []const u8, relative: []const u8, entries: *std.ArrayList(Entry)) !void {
    // "\\?\C:\root\relative\*"
    const pattern = try std.fmt.allocPrint(arena, "\\\\?\\{s}{s}{s}\\*", .{
        std.mem.trimEnd(u8, root, "\\/"),
        if (relative.len == 0) "" else "\\",
        relative,
    });
    std.mem.replaceScalar(u8, pattern[4..], '/', '\\');
    const pattern_w = try std.unicode.wtf8ToWtf16LeAllocZ(arena, pattern);

    var data: WIN32_FIND_DATAW = undefined;
    const find = FindFirstFileExW(pattern_w, FindExInfoBasic, &data, FindExSearchNameMatch, null, FIND_FIRST_EX_LARGE_FETCH);
    if (find == INVALID_HANDLE_VALUE) {
        if (GetLastError() == ERROR_FILE_NOT_FOUND) return; // empty
        return error.CantListFolder;
    }
    defer _ = FindClose(find);

    var subfolders: std.ArrayList([]const u8) = .empty;
    while (true) {
        const name_w = std.mem.sliceTo(&data.file_name, 0);
        const skip = std.mem.eql(u16, name_w, &.{'.'}) or std.mem.eql(u16, name_w, &.{ '.', '.' }) or
            data.attributes & FILE_ATTRIBUTE_REPARSE_POINT != 0;
        if (!skip) {
            const name = try std.unicode.wtf16LeToWtf8Alloc(arena, name_w);
            const path = if (relative.len == 0) name else try std.fmt.allocPrint(arena, "{s}/{s}", .{ relative, name });
            const is_directory = data.attributes & FILE_ATTRIBUTE_DIRECTORY != 0;
            try entries.append(arena, .{
                .relative = path,
                .is_directory = is_directory,
                .size = if (is_directory) 0 else @as(u64, data.size_high) << 32 | data.size_low,
                .mtime_ns = unixNanoseconds(data.last_write_time),
            });
            if (is_directory) try subfolders.append(arena, path);
        }
        if (FindNextFileW(find, &data) == 0) {
            if (GetLastError() == ERROR_NO_MORE_FILES) break;
            return error.CantListFolder;
        }
    }
    for (subfolders.items) |sub| try scanFolder(arena, root, sub, entries);
}

/// FILETIME counts 100 ns steps since 1601; Zig's file times count
/// nanoseconds since 1970. Same value either way the time is read.
fn unixNanoseconds(time: FILETIME) i96 {
    const ticks: i96 = @as(i96, time.high) << 32 | time.low;
    const ticks_1601_to_1970: i96 = 116_444_736_000_000_000;
    return (ticks - ticks_1601_to_1970) * 100;
}

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
