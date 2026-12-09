//! Building a startup file system ("initramfs") for Linux.
//!
//! Linux can start from a file system that lives entirely in memory: the
//! bootloader loads an archive next to the kernel, Linux unpacks it into a
//! RAM disk, and runs `/init` from it. No disk needed. That's how we get a
//! shell before ws has any disks.
//!
//! The archive format is "cpio newc": for each file, a 110-byte text header
//! of hex numbers, the file's name, then its contents, each padded to a
//! multiple of 4 bytes. A last entry named "TRAILER!!!" ends the archive.
//!
//! The archive `shell` builds:
//!
//!   /init            a short script, below: the first program Linux runs
//!   /bin/busybox     one program that acts as ~300 Unix tools (sh, ls, ...)
//!   /dev/console     where Linux connects the first program's input/output
//!   /dev/port        the I/O ports as a file: how /init reports an exit code
//!   /etc/passwd      one user, root, so the prompt and `whoami` know a name
//!   /etc/group       its group
//!   /etc/ws/command  the command to run, if one was given (new in 0.4)
//!   /etc/ws/out      sends files back to ws for --out (new in 0.4.2)
//!   /bin /sbin /usr/bin /usr/sbin /proc /sys /dev /tmp /root /etc   (folders)
//!   ...plus any files copied in from the host with --copy (new in 0.4)
//!
//! Exit codes (new in 0.4): when the command or shell ends, /init writes its
//! exit code to I/O port 0x501 through /dev/port. That's the same exit port
//! the built-in programs use, so ws ends the run with the guest's own exit
//! code, like `docker run`. In 0.3 leaving the shell with `exit` ended
//! /init itself, and Linux panicked ("Attempted to kill init!").

const std = @import("std");

/// The first program Linux runs. BusyBox is one program that acts as
/// hundreds: `busybox ls` lists files, and so does a link named `ls`
/// pointing at it. `--install -s` creates those links.
pub const init_script =
    \\#!/bin/busybox sh
    \\# The first program Linux runs. Written by ws (src/initramfs.zig).
    \\/bin/busybox mount -t proc proc /proc
    \\/bin/busybox --install -s
    \\export PATH=/bin:/sbin:/usr/bin:/usr/sbin
    \\mount -t sysfs sysfs /sys
    \\mount -t devtmpfs devtmpfs /dev 2>/dev/null
    \\mkdir -p /dev/pts && mount -t devpts devpts /dev/pts
    \\hostname ws
    \\export HOME=/root
    \\cd /root
    \\
    \\# Hands an exit code to ws: one byte written to I/O port 0x501 (1281),
    \\# through /dev/port. ws then lets the terminal's output drain, and ends
    \\# the run with that code. We wait here meanwhile.
    \\report_exit() {
    \\    if [ "$1" -eq 0 ]; then head -c 1 /dev/zero; else printf "\\$(printf %03o "$1")"; fi |
    \\        dd of=/dev/port bs=1 seek=1281 count=1 2>/dev/null &&
    \\        while :; do sleep 1; done
    \\    # Only reached if that failed: stop the VM the slow way.
    \\    echo "ws: couldn't report exit code $1 through /dev/port" >&2
    \\    poweroff -f
    \\}
    \\
    \\# --out: send the requested files back to ws (see src/outbox.zig).
    \\send_out() {
    \\    [ -f /etc/ws/out ] && sh /etc/ws/out
    \\}
    \\
    \\# A command given to ws after `--`: run it, report its exit code.
    \\if [ -f /etc/ws/command ]; then
    \\    if [ -f /etc/ws/interactive ]; then
    \\        # setsid + cttyhack: a proper terminal, so Ctrl-C works.
    \\        setsid cttyhack sh /etc/ws/command
    \\    else
    \\        sh /etc/ws/command </dev/null
    \\    fi
    \\    code=$?
    \\    send_out
    \\    report_exit $code
    \\fi
    \\
    \\echo
    \\echo "Welcome to ws: this shell runs inside your VM."
    \\echo "Try: uname -a, ls /, cat /proc/cpuinfo"
    \\echo "Leave: 'exit' stops the VM (its code becomes ws's); Ctrl-] quits ws."
    \\echo
    \\export PS1='\u@\h:\w\$ '
    \\started=$(date +%s)
    \\setsid cttyhack sh
    \\code=$?
    \\# A shell that ends within a second never got to read a command: say
    \\# so, and offer one without job control instead (0.4.2).
    \\if [ $(( $(date +%s) - started )) -le 1 ]; then
    \\    echo "ws: the shell ended at once (exit code $code). Starting one without job control;" >&2
    \\    echo "ws: please report the line above, and what 'ls -l /dev/ttyS0 /dev/console' shows." >&2
    \\    sh -i </dev/console >/dev/console 2>&1
    \\    code=$?
    \\fi
    \\send_out
    \\report_exit $code
    \\
;

/// File types and permissions, as stored in the `mode` field.
pub const mode = struct {
    pub const directory: u32 = 0o040_755;
    pub const executable: u32 = 0o100_755;
    pub const regular: u32 = 0o100_644;
    pub const character_device: u32 = 0o020_600;
    const type_mask: u32 = 0o170_000;
};

/// A command to run instead of the interactive shell (new in 0.4).
pub const Command = struct {
    /// The program and its arguments, exactly as given: no shell parsing.
    argv: []const []const u8,
    /// Environment variables, each "NAME=value".
    env: []const []const u8 = &.{},
    /// Folder to run in. Default: /root.
    workdir: ?[]const u8 = null,
    /// Give the command the terminal (your keyboard) instead of /dev/null.
    interactive: bool = false,
};

/// A file to add to the archive (new in 0.4).
pub const File = struct {
    /// Where it goes in the guest, e.g. "/app/main.sh".
    path: []const u8,
    contents: []const u8,
    file_mode: u32 = mode.executable,
};

pub const ShellOptions = struct {
    command: ?Command = null,
    /// Extra files; folders above them are created as needed.
    files: []const File = &.{},
    /// The script that sends --out files back (outbox.guestScript).
    out_script: ?[]const u8 = null,
    /// End with the trailer. False when more pieces (copycache.zig
    /// fragments) follow: then `trailer` ends the whole archive.
    finish: bool = true,
};

/// The entry that ends an archive.
pub fn trailer(allocator: std.mem.Allocator) ![]u8 {
    var archive: Archive = .{ .allocator = allocator };
    try archive.finish();
    return archive.bytes.toOwnedSlice(allocator);
}

pub const Error = error{ OutOfMemory, InvalidPath, InvalidEnvironment };

/// Builds the shell archive around a static BusyBox binary.
pub fn shell(allocator: std.mem.Allocator, busybox: []const u8, options: ShellOptions) Error![]u8 {
    var archive: Archive = .{ .allocator = allocator };
    defer archive.directories.deinit(allocator);
    errdefer archive.bytes.deinit(allocator);

    for ([_][]const u8{ "bin", "sbin", "usr/bin", "usr/sbin", "proc", "sys", "dev", "tmp", "root", "etc/ws" }) |dir| {
        try archive.addDirectoryTree(dir);
    }
    // Device files, needed before (or without) devtmpfs on /dev.
    try archive.add("dev/console", mode.character_device, .{ .major = 5, .minor = 1 }, "");
    try archive.add("dev/port", mode.character_device, .{ .major = 1, .minor = 4 }, "");
    try archive.add("etc/passwd", mode.regular, .{}, "root:x:0:0:root:/root:/bin/sh\n");
    try archive.add("etc/group", mode.regular, .{}, "root:x:0:\n");
    try archive.add("bin/busybox", mode.executable, .{}, busybox);
    try archive.add("init", mode.executable, .{}, init_script);

    if (options.command) |command| {
        const script = try commandScript(allocator, command);
        defer allocator.free(script);
        try archive.add("etc/ws/command", mode.regular, .{}, script);
        if (command.interactive) try archive.add("etc/ws/interactive", mode.regular, .{}, "");
    }
    if (options.out_script) |script| try archive.add("etc/ws/out", mode.regular, .{}, script);
    // Last, so copied files can replace anything above.
    for (options.files) |file| {
        const path = try guestPath(file.path);
        if (file.file_mode & mode.type_mask == mode.directory & mode.type_mask) {
            try archive.addDirectoryTree(path); // an empty folder
            continue;
        }
        if (std.mem.lastIndexOfScalar(u8, path, '/')) |slash| try archive.addDirectoryTree(path[0..slash]);
        try archive.add(path, file.file_mode, .{}, file.contents);
    }
    if (options.finish) try archive.finish();
    return archive.bytes.toOwnedSlice(allocator);
}

/// The shell script for /etc/ws/command. Every argument is single-quoted,
/// so spaces, `$` and quotes reach the program exactly as typed on Windows.
pub fn commandScript(allocator: std.mem.Allocator, command: Command) Error![]u8 {
    var script: std.Io.Writer.Allocating = .init(allocator);
    defer script.deinit();
    const w = &script.writer;
    writeScript(w, command) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    return script.toOwnedSlice();
}

fn writeScript(w: *std.Io.Writer, command: Command) (std.Io.Writer.Error || Error)!void {
    try w.writeAll("# The command given to ws after `--`. Written by ws (src/initramfs.zig).\n");
    for (command.env) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse return error.InvalidEnvironment;
        if (!isName(pair[0..eq])) return error.InvalidEnvironment;
        try w.print("export {s}=", .{pair[0..eq]});
        try writeQuoted(w, pair[eq + 1 ..]);
        try w.writeByte('\n');
    }
    if (command.workdir) |dir| {
        try w.writeAll("mkdir -p ");
        try writeQuoted(w, dir);
        try w.writeAll(" && cd ");
        try writeQuoted(w, dir);
        try w.writeAll(" || exit 1\n");
    }
    try w.writeAll("exec");
    for (command.argv) |arg| {
        try w.writeByte(' ');
        try writeQuoted(w, arg);
    }
    try w.writeByte('\n');
}

/// Writes `text` so sh reads it back unchanged: inside single quotes
/// nothing is special except the quote itself, written as '\''.
pub fn writeQuoted(w: *std.Io.Writer, text: []const u8) std.Io.Writer.Error!void {
    try w.writeByte('\'');
    for (text) |c| {
        if (c == '\'') try w.writeAll("'\\''") else try w.writeByte(c);
    }
    try w.writeByte('\'');
}

/// A valid environment variable name: letters, digits, `_`, not starting
/// with a digit.
fn isName(name: []const u8) bool {
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

/// Turns "/app/x.sh" or "app\\x.sh" into the archive's "app/x.sh". Refuses
/// paths that climb out with "..", and empty ones.
pub fn guestPath(path: []const u8) Error![]const u8 {
    const trimmed = std.mem.trim(u8, path, "/");
    if (trimmed.len == 0) return error.InvalidPath;
    var parts = std.mem.splitScalar(u8, trimmed, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidPath;
        if (std.mem.indexOfScalar(u8, part, 0) != null) return error.InvalidPath;
    }
    return trimmed;
}

pub const CopySpec = struct { host: []const u8, guest: []const u8 };

/// Splits "host:guest" at the last ":/", so Windows drive letters
/// ("C:\src:/app") stay with the host path.
pub fn splitCopy(spec: []const u8) ?CopySpec {
    const colon = std.mem.lastIndexOf(u8, spec, ":/") orelse return null;
    if (colon == 0) return null;
    return .{ .host = spec[0..colon], .guest = spec[colon + 1 ..] };
}

pub const Device = struct { major: u32 = 0, minor: u32 = 0 };

/// A cpio "newc" archive being written.
pub const Archive = struct {
    allocator: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,
    next_inode: u32 = 1,
    /// Folders already in the archive. Linux won't create a missing parent
    /// folder while unpacking, so every file's folders must come first.
    directories: std.StringHashMapUnmanaged(void) = .empty,

    /// Appends one file, folder or device.
    pub fn add(self: *Archive, name: []const u8, file_mode: u32, device: Device, contents: []const u8) !void {
        // The header: "070701" then 13 numbers as 8 hex digits each.
        const fields = [13]u32{
            self.next_inode, // inode number
            file_mode, // type and permissions
            0, // owner: root
            0, // group: root
            if (file_mode & mode.type_mask == mode.directory & mode.type_mask) 2 else 1, // links
            0, // modification time
            @intCast(contents.len), // size
            0, // device the file lives on (major)
            0, // (minor)
            device.major, // for device files: which device
            device.minor,
            @intCast(name.len + 1), // name length, including the 0 byte
            0, // checksum: unused in "newc"
        };
        self.next_inode += 1;

        var header: [110]u8 = undefined;
        @memcpy(header[0..6], "070701");
        for (fields, 0..) |field, i| {
            _ = std.fmt.bufPrint(header[6 + i * 8 ..][0..8], "{x:0>8}", .{field}) catch unreachable;
        }
        try self.bytes.appendSlice(self.allocator, &header);
        try self.bytes.appendSlice(self.allocator, name);
        try self.bytes.append(self.allocator, 0);
        try self.padTo4();
        try self.bytes.appendSlice(self.allocator, contents);
        try self.padTo4();
    }

    /// Adds a folder and every folder above it that isn't there yet.
    pub fn addDirectoryTree(self: *Archive, path: []const u8) !void {
        var end: usize = 0;
        while (end < path.len) {
            end = if (std.mem.indexOfScalarPos(u8, path, end + 1, '/')) |slash| slash else path.len;
            const dir = path[0..end];
            const entry = try self.directories.getOrPut(self.allocator, dir);
            if (entry.found_existing) continue;
            try self.add(dir, mode.directory, .{}, "");
        }
    }

    /// Ends the archive.
    pub fn finish(self: *Archive) !void {
        try self.add("TRAILER!!!", 0, .{}, "");
    }

    fn padTo4(self: *Archive) !void {
        while (self.bytes.items.len % 4 != 0) try self.bytes.append(self.allocator, 0);
    }
};

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

test "a header is 110 bytes of hex, then the name, padded to 4" {
    var archive: Archive = .{ .allocator = std.testing.allocator };
    defer archive.bytes.deinit(std.testing.allocator);
    try archive.add("init", mode.executable, .{}, "hi");

    const bytes = archive.bytes.items;
    try std.testing.expectEqualStrings("070701", bytes[0..6]);
    try std.testing.expectEqualStrings("000081ed", bytes[14..22]); // mode 0100755
    try std.testing.expectEqualStrings("00000002", bytes[54..62]); // size 2
    try std.testing.expectEqualStrings("00000005", bytes[94..102]); // "init" + 0
    try std.testing.expectEqualStrings("init", bytes[110..114]);
    // 110 + 5 = 115, padded to 116; then "hi", padded to 120.
    try std.testing.expectEqualStrings("hi", bytes[116..118]);
    try std.testing.expectEqual(@as(usize, 120), bytes.len);
}

test "the shell archive contains init and busybox, and ends with a trailer" {
    const archive = try shell(std.testing.allocator, "fake busybox", .{});
    defer std.testing.allocator.free(archive);
    try std.testing.expect(std.mem.indexOf(u8, archive, "bin/busybox") != null);
    try std.testing.expect(std.mem.indexOf(u8, archive, "setsid cttyhack sh\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, archive, "etc/ws/command\x00") == null);
    try std.testing.expect(std.mem.endsWith(u8, std.mem.trimEnd(u8, archive, "\x00"), "TRAILER!!!"));
}

test "the shell no longer ends /init with exec, so `exit` can't panic Linux" {
    try std.testing.expect(std.mem.indexOf(u8, init_script, "exec setsid") == null);
    try std.testing.expect(std.mem.endsWith(u8, init_script, "report_exit $code\n"));
}

test "a command is quoted so sh reads every argument back exactly" {
    const script = try commandScript(std.testing.allocator, .{
        .argv = &.{ "echo", "it's", "$HOME", "a b" },
        .env = &.{"GREETING=hello world"},
        .workdir = "/app",
    });
    defer std.testing.allocator.free(script);
    try std.testing.expect(std.mem.indexOf(u8, script, "export GREETING='hello world'\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, script, "cd '/app' || exit 1\n") != null);
    try std.testing.expect(std.mem.endsWith(u8, script, "exec 'echo' 'it'\\''s' '$HOME' 'a b'\n"));
}

test "bad environment variables are refused" {
    try std.testing.expectError(error.InvalidEnvironment, commandScript(std.testing.allocator, .{ .argv = &.{"x"}, .env = &.{"NOEQUALS"} }));
    try std.testing.expectError(error.InvalidEnvironment, commandScript(std.testing.allocator, .{ .argv = &.{"x"}, .env = &.{"1X=y"} }));
}

test "guest paths are cleaned up, and can't climb out" {
    try std.testing.expectEqualStrings("app/run.sh", try guestPath("/app/run.sh"));
    try std.testing.expectEqualStrings("app", try guestPath("app/"));
    try std.testing.expectError(error.InvalidPath, guestPath("/"));
    try std.testing.expectError(error.InvalidPath, guestPath("/app/../etc/passwd"));
    try std.testing.expectError(error.InvalidPath, guestPath("/a//b"));
}

test "copied files get their folders, each folder once" {
    const archive = try shell(std.testing.allocator, "bb", .{
        .command = .{ .argv = &.{"/app/run.sh"} },
        .files = &.{
            .{ .path = "/app/lib/one", .contents = "1" },
            .{ .path = "/app/lib/two", .contents = "2" },
        },
    });
    defer std.testing.allocator.free(archive);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, archive, "app/lib\x00"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, archive, "app\x00"));
    // Folders come before the files inside them.
    try std.testing.expect(std.mem.indexOf(u8, archive, "app/lib\x00").? < std.mem.indexOf(u8, archive, "app/lib/one").?);
    try std.testing.expect(std.mem.indexOf(u8, archive, "exec '/app/run.sh'") != null);
}

test "--copy splits at the last ':/', keeping drive letters on the host side" {
    const a = splitCopy("C:\\src\\app:/app").?;
    try std.testing.expectEqualStrings("C:\\src\\app", a.host);
    try std.testing.expectEqualStrings("/app", a.guest);
    const b = splitCopy("C:/src/app:/opt/app").?;
    try std.testing.expectEqualStrings("C:/src/app", b.host);
    try std.testing.expectEqualStrings("/opt/app", b.guest);
    try std.testing.expect(splitCopy("app") == null);
    try std.testing.expect(splitCopy(":/app") == null);
}

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
