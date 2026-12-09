//! Getting files out of the VM: `--out <guest path>:<host folder>` (new in 0.4.2).
//!
//! When the command (or shell) ends, /init runs `tar` over the requested
//! paths and writes the archive to the second serial port, COM1's sibling
//! COM2 (/dev/ttyS1, I/O port 0x2F8). ws collects every byte written there
//! (Devices.zig) and, after the run, unpacks the archive on the host.
//!
//!   --out /app/dist:.\dist          the folder's contents go into .\dist
//!   --out /app/report.xml:out.xml   one file, saved under that name
//!
//! A serial port moves about a byte per VM exit, a few hundred KiB per
//! second: right for build results, test reports and logs. Bulk data will
//! want a shared-memory device later.

const std = @import("std");
const initramfs = @import("initramfs.zig");

pub const Spec = struct {
    /// In the guest, cleaned up: "app/dist".
    guest: []const u8,
    /// On the host, as given: ".\dist".
    host: []const u8,
};

/// Splits "<guest>:<host>" at the first ':' (guest paths have none; a
/// Windows host path may: "C:\out").
pub fn parseSpec(text: []const u8) ?Spec {
    if (text.len == 0 or text[0] != '/') return null;
    const colon = std.mem.indexOfScalar(u8, text, ':') orelse return null;
    const host = text[colon + 1 ..];
    if (host.len == 0) return null;
    const guest = initramfs.guestPath(text[0..colon]) catch return null;
    return .{ .guest = guest, .host = host };
}

/// The guest side, run by /init: archive every path onto /dev/ttyS1.
/// `raw` stops the terminal layer from turning "\n" into "\r\n".
pub fn guestScript(allocator: std.mem.Allocator, specs: []const Spec) ![]u8 {
    var script: std.Io.Writer.Allocating = .init(allocator);
    defer script.deinit();
    const w = &script.writer;
    w.writeAll("# Files for --out, written by ws (src/outbox.zig).\n" ++
        "stty -F /dev/ttyS1 raw -echo 2>/dev/null\n" ++
        "tar -cf - -C /") catch return error.OutOfMemory;
    for (specs) |spec| {
        w.writeByte(' ') catch return error.OutOfMemory;
        initramfs.writeQuoted(w, spec.guest) catch return error.OutOfMemory;
    }
    w.writeAll(" >/dev/ttyS1\n") catch return error.OutOfMemory;
    return script.toOwnedSlice();
}

pub const Summary = struct {
    files: usize = 0,
    bytes: u64 = 0,
    /// Links and anything outside the requested paths.
    skipped: usize = 0,
};

/// Unpacks the archive the guest sent into the host folders of `specs`,
/// relative to `dir`.
pub fn extract(
    io: std.Io,
    allocator: std.mem.Allocator,
    dir: std.Io.Dir,
    archive: []const u8,
    specs: []const Spec,
) !Summary {
    var summary: Summary = .{};
    var reader: std.Io.Reader = .fixed(archive);
    var name_buffer: [4096]u8 = undefined;
    var link_buffer: [4096]u8 = undefined;
    var it: std.tar.Iterator = .init(&reader, .{ .file_name_buffer = &name_buffer, .link_name_buffer = &link_buffer });
    while (it.next() catch return error.BadArchive) |entry| {
        const host_path = (try hostPath(allocator, specs, entry.name)) orelse {
            summary.skipped += 1;
            continue;
        };
        defer allocator.free(host_path);
        switch (entry.kind) {
            .directory => try dir.createDirPath(io, host_path),
            .file => {
                if (std.fs.path.dirname(host_path)) |parent| try dir.createDirPath(io, parent);
                const file = try dir.createFile(io, host_path, .{});
                defer file.close(io);
                var buffer: [64 * 1024]u8 = undefined;
                var file_writer = file.writer(io, &buffer);
                it.streamRemaining(entry, &file_writer.interface) catch |err| switch (err) {
                    error.ReadFailed, error.EndOfStream => return error.BadArchive,
                    error.WriteFailed => return file_writer.err orelse error.WriteFailed,
                };
                file_writer.interface.flush() catch return file_writer.err orelse error.WriteFailed;
                summary.files += 1;
                summary.bytes += entry.size;
            },
            .sym_link => summary.skipped += 1,
        }
    }
    return summary;
}

/// Where an archive entry goes on the host, or null if it isn't under any
/// requested path. Refuses names that climb out with "..".
fn hostPath(allocator: std.mem.Allocator, specs: []const Spec, raw_name: []const u8) !?[]u8 {
    var name = std.mem.trimEnd(u8, raw_name, "/");
    while (std.mem.startsWith(u8, name, "./")) name = name[2..];
    name = std.mem.trimStart(u8, name, "/");
    if (name.len == 0) return null;
    _ = initramfs.guestPath(name) catch return error.UnsafePath;
    for (specs) |spec| {
        if (std.mem.eql(u8, name, spec.guest)) return try allocator.dupe(u8, spec.host);
        if (name.len > spec.guest.len and std.mem.startsWith(u8, name, spec.guest) and name[spec.guest.len] == '/') {
            const relative = name[spec.guest.len + 1 ..];
            return try std.fmt.allocPrint(allocator, "{s}/{s}", .{ std.mem.trimEnd(u8, spec.host, "/\\"), relative });
        }
    }
    return null;
}

test "specs: guest path first, Windows drive letters stay on the host side" {
    const a = parseSpec("/app/dist:C:\\out\\dist").?;
    try std.testing.expectEqualStrings("app/dist", a.guest);
    try std.testing.expectEqualStrings("C:\\out\\dist", a.host);
    try std.testing.expect(parseSpec("app:x") == null); // guest must be absolute
    try std.testing.expect(parseSpec("/app:") == null);
    try std.testing.expect(parseSpec("/../etc:x") == null);
}

test "the guest script quotes every path" {
    const script = try guestScript(std.testing.allocator, &.{
        .{ .guest = "app/dist", .host = "d" },
        .{ .guest = "it's here", .host = "e" },
    });
    defer std.testing.allocator.free(script);
    try std.testing.expect(std.mem.endsWith(u8, script, "tar -cf - -C / 'app/dist' 'it'\\''s here' >/dev/ttyS1\n"));
}

test "archive names map into the host folders" {
    const specs = [_]Spec{
        .{ .guest = "app/dist", .host = "out\\" },
        .{ .guest = "app/report.xml", .host = "report.xml" },
    };
    const a = std.testing.allocator;
    const p1 = (try hostPath(a, &specs, "app/dist/js/main.js")).?;
    defer a.free(p1);
    try std.testing.expectEqualStrings("out/js/main.js", p1);
    const p2 = (try hostPath(a, &specs, "app/report.xml")).?;
    defer a.free(p2);
    try std.testing.expectEqualStrings("report.xml", p2);
    try std.testing.expect((try hostPath(a, &specs, "app/distraction")) == null);
    try std.testing.expectError(error.UnsafePath, hostPath(a, &specs, "app/dist/../../evil"));
}

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
