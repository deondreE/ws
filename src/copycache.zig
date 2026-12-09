//! Getting --copy files into the VM fast, and keeping start-up time flat
//! however many files you copy (new in 0.4.3).
//!
//! Docker's way: copy or share the files at every start, so a container
//! with many files starts slowly. ws's way:
//!
//!   1. Look, don't read. A --copy folder is listed and every file's size
//!      and modification time collected (in parallel). On Windows that
//!      costs far less than opening files to read them, which wakes up
//!      the antivirus scanner.
//!   2. Fingerprint that list. If an archive piece (a "fragment": the cpio
//!      entries for that folder) with the same fingerprint is in the cache,
//!      use it: one sequential read, straight into the VM's memory. No file
//!      in the folder is opened.
//!   3. Otherwise build a new fragment, reusing the contents of every file
//!      that didn't change since the last one, and read only the files that
//!      did. Editing one file in a 10,000-file tree reads one file.
//!
//! The cache keeps one fragment per --copy (host path + guest path): a new
//! one replaces the old. Files are trusted to be unchanged when their size
//! and modification time are, like `make` and `rsync` do.
//!
//!   <cache>/<copy id>-<fingerprint>.cpio      the fragment
//!   <cache>/<copy id>-<fingerprint>.manifest  what's in it, one line per file:
//!                                             "<size> <mtime ns> <guest path>"
//! See bottom of file for license notice.
const std = @import("std");
const builtin = @import("builtin");
const initramfs = @import("initramfs.zig");
/// Windows: list with sizes and times in one go (see winscan.zig).
const winscan = if (builtin.os.tag == .windows) @import("winscan.zig") else void;

pub const Spec = initramfs.CopySpec;

/// One piece of the initramfs: bytes in memory, or a cached fragment to
/// read from the cache folder straight into the VM.
pub const Part = union(enum) {
    bytes: []const u8,
    cached: struct { name: []const u8, size: u64 },

    pub fn len(self: Part) u64 {
        return switch (self) {
            .bytes => |b| b.len,
            .cached => |c| c.size,
        };
    }
};

pub const Stats = struct {
    /// Files in all the --copy folders.
    files: usize = 0,
    bytes: u64 = 0,
    /// Files actually opened and read this time.
    read_files: usize = 0,
    read_bytes: u64 = 0,
    /// --copy arguments served whole from the cache / built (again).
    hits: usize = 0,
    misses: usize = 0,
};

/// Which file failed, if one did.
pub const Failure = struct { path: []const u8, err: anyerror };

pub const Options = struct {
    /// Where fragments are kept. Null: no cache, read everything.
    cache: ?std.Io.Dir = null,
    max_threads: usize = 16,
};

pub fn prepare(
    io: std.Io,
    arena: std.mem.Allocator,
    specs: []const Spec,
    options: Options,
    stats: *Stats,
    failure: *?Failure,
) ![]Part {
    var parts: std.ArrayList(Part) = .empty;
    for (specs) |spec| {
        try parts.append(arena, try prepareOne(io, arena, spec, options, stats, failure));
    }
    return parts.items;
}

/// A file or folder found by `scan`.
const Entry = struct {
    /// In the guest, without the leading '/': "app/src/main.c".
    guest: []const u8,
    /// On the host. Null for folders.
    host: ?[]const u8,
    size: u64 = 0,
    mtime_ns: i96 = 0,
    contents: ?[]const u8 = null,

    fn lessThan(_: void, a: Entry, b: Entry) bool {
        return std.mem.order(u8, a.guest, b.guest) == .lt;
    }
};

fn prepareOne(
    io: std.Io,
    arena: std.mem.Allocator,
    spec: Spec,
    options: Options,
    stats: *Stats,
    failure: *?Failure,
) !Part {
    const guest_root = try initramfs.guestPath(spec.guest);
    const entries = try scan(io, arena, spec.host, guest_root, options.max_threads, failure);
    std.mem.sort(Entry, entries, {}, Entry.lessThan);
    for (entries) |e| if (e.host != null) {
        stats.files += 1;
        stats.bytes += e.size;
    };

    const id = copyId(spec);
    const fingerprint = fingerprintOf(guest_root, entries);
    const name = try std.fmt.allocPrint(arena, "{s}-{s}", .{ id, fingerprint });

    const cache = options.cache orelse {
        stats.misses += 1;
        try readContents(io, entries, options.max_threads, stats, failure);
        return .{ .bytes = try buildFragment(arena, guest_root, entries) };
    };

    // 2. The same files as last time: use the fragment as it is.
    const cpio_name = try std.fmt.allocPrint(arena, "{s}.cpio", .{name});
    if (cache.statFile(io, cpio_name, .{})) |stat| {
        stats.hits += 1;
        return .{ .cached = .{ .name = cpio_name, .size = stat.size } };
    } else |_| {}

    // 3. Something changed: reuse what didn't.
    stats.misses += 1;
    var previous = loadPrevious(io, arena, cache, &id) catch PreviousFragment{};
    for (entries) |*e| {
        if (e.host == null) continue;
        const old = previous.files.get(e.guest) orelse continue;
        if (old.size == e.size and old.mtime_ns == e.mtime_ns) e.contents = old.contents;
    }
    try readContents(io, entries, options.max_threads, stats, failure);
    const fragment = try buildFragment(arena, guest_root, entries);

    // Save it for next time. A cache that can't be written just means
    // reading again next time.
    if (manifestOf(arena, entries)) |manifest| {
        saveFragment(io, cache, name, fragment, manifest, &id) catch {};
    } else |_| {}
    return .{ .bytes = fragment };
}

/// Lists `host` (a file or a folder, recursively) with sizes and times.
fn scan(
    io: std.Io,
    arena: std.mem.Allocator,
    host: []const u8,
    guest_root: []const u8,
    max_threads: usize,
    failure: *?Failure,
) ![]Entry {
    var entries: std.ArrayList(Entry) = .empty;
    const root = std.Io.Dir.cwd().statFile(io, host, .{}) catch |err| {
        failure.* = .{ .path = host, .err = err };
        return error.CopyFailed;
    };
    if (root.kind != .directory) {
        try entries.append(arena, .{ .guest = guest_root, .host = host, .size = root.size, .mtime_ns = root.mtime.nanoseconds });
        return entries.items;
    }
    try entries.append(arena, .{ .guest = guest_root, .host = null });

    if (builtin.os.tag == .windows) windows: {
        const absolute = std.Io.Dir.cwd().realPathFileAlloc(io, host, arena) catch break :windows;
        const listed = winscan.scan(arena, absolute) catch break :windows;
        for (listed) |l| {
            const guest = try std.fmt.allocPrint(arena, "{s}/{s}", .{ guest_root, l.relative });
            try entries.append(arena, .{
                .guest = guest,
                .host = if (l.is_directory) null else try std.fmt.allocPrint(arena, "{s}/{s}", .{ host, l.relative }),
                .size = l.size,
                .mtime_ns = l.mtime_ns,
            });
        }
        return entries.items;
    }

    var dir = std.Io.Dir.cwd().openDir(io, host, .{ .iterate = true }) catch |err| {
        failure.* = .{ .path = host, .err = err };
        return error.CopyFailed;
    };
    defer dir.close(io);
    var walker = try dir.walk(arena);
    defer walker.deinit();
    while (walker.next(io) catch |err| {
        failure.* = .{ .path = host, .err = err };
        return error.CopyFailed;
    }) |entry| {
        // Windows separates folders with '\'; Linux wants '/'.
        const relative = try arena.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, relative, '\\', '/');
        const guest = try std.fmt.allocPrint(arena, "{s}/{s}", .{ guest_root, relative });
        switch (entry.kind) {
            .directory => try entries.append(arena, .{ .guest = guest, .host = null }),
            .file => try entries.append(arena, .{
                .guest = guest,
                .host = try std.fmt.allocPrint(arena, "{s}/{s}", .{ host, entry.path }),
            }),
            else => {}, // links and devices: skipped
        }
    }

    // Sizes and times, on several threads: each is a round trip to the
    // file system, and they overlap well.
    var job: Job = .{ .io = io, .entries = entries.items, .action = .stat };
    job.run(max_threads);
    if (job.failed()) |f| {
        failure.* = f;
        return error.CopyFailed;
    }
    return entries.items;
}

/// Reads every file that has no contents yet.
fn readContents(io: std.Io, entries: []Entry, max_threads: usize, stats: *Stats, failure: *?Failure) !void {
    var job: Job = .{ .io = io, .entries = entries, .action = .read };
    job.run(max_threads);
    if (job.failed()) |f| {
        failure.* = f;
        return error.CopyFailed;
    }
    stats.read_files += job.done_files.load(.monotonic);
    stats.read_bytes += job.done_bytes.load(.monotonic);
}

/// The same work for many files, shared by up to `max_threads` threads.
const Job = struct {
    io: std.Io,
    entries: []Entry,
    action: enum { stat, read },
    next: std.atomic.Value(usize) = .init(0),
    done_files: std.atomic.Value(usize) = .init(0),
    done_bytes: std.atomic.Value(u64) = .init(0),
    failed_index: std.atomic.Value(usize) = .init(none),
    failure: anyerror = error.Unexpected,

    const none = std.math.maxInt(usize);

    fn run(self: *Job, max_threads: usize) void {
        const cpus = std.Thread.getCpuCount() catch 4;
        const helper_count = @min(@max(cpus, 2), @max(max_threads, 1), 16) - 1;
        var helpers: [15]?std.Thread = @splat(null);
        for (helpers[0..helper_count]) |*h| h.* = std.Thread.spawn(.{}, work, .{self}) catch null;
        self.work(); // this thread helps too
        for (helpers[0..helper_count]) |h| if (h) |thread| thread.join();
    }

    fn failed(self: *const Job) ?Failure {
        const i = self.failed_index.load(.acquire);
        if (i == none) return null;
        return .{ .path = self.entries[i].host.?, .err = self.failure };
    }

    fn work(self: *Job) void {
        // The arena isn't thread-safe. File contents live until ws exits.
        const allocator = std.heap.smp_allocator;
        while (self.failed_index.load(.monotonic) == none) {
            const i = self.next.fetchAdd(1, .monotonic);
            if (i >= self.entries.len) return;
            const e = &self.entries[i];
            const path = e.host orelse continue;
            switch (self.action) {
                .stat => {
                    const stat = std.Io.Dir.cwd().statFile(self.io, path, .{}) catch |err| return self.fail(i, err);
                    e.size = stat.size;
                    e.mtime_ns = stat.mtime.nanoseconds;
                },
                .read => {
                    if (e.contents != null) continue;
                    const contents = std.Io.Dir.cwd().readFileAlloc(self.io, path, allocator, .limited(1 << 32)) catch |err| return self.fail(i, err);
                    e.contents = contents;
                    // It may have changed since the scan; the bytes win.
                    e.size = contents.len;
                    _ = self.done_files.fetchAdd(1, .monotonic);
                    _ = self.done_bytes.fetchAdd(contents.len, .monotonic);
                },
            }
        }
    }

    fn fail(self: *Job, index: usize, err: anyerror) void {
        if (self.failed_index.cmpxchgStrong(none, index, .acq_rel, .monotonic) == null) self.failure = err;
    }
};

/// The cpio entries for one --copy: its parent folders, then everything
/// in it. No trailer: fragments are joined, then one trailer ends them.
fn buildFragment(arena: std.mem.Allocator, guest_root: []const u8, entries: []const Entry) ![]u8 {
    var archive: initramfs.Archive = .{ .allocator = arena };
    if (std.mem.lastIndexOfScalar(u8, guest_root, '/')) |slash| try archive.addDirectoryTree(guest_root[0..slash]);
    for (entries) |e| {
        if (e.host == null) {
            try archive.addDirectoryTree(e.guest);
        } else {
            if (std.mem.lastIndexOfScalar(u8, e.guest, '/')) |slash| try archive.addDirectoryTree(e.guest[0..slash]);
            try archive.add(e.guest, initramfs.mode.executable, .{}, e.contents.?);
        }
    }
    return archive.bytes.items;
}

/// Names a --copy: the same host path to the same guest path is the same
/// copy from run to run, whatever its contents.
fn copyId(spec: Spec) [32]u8 {
    var hasher: std.crypto.hash.Blake3 = .init(.{});
    hasher.update(spec.host);
    hasher.update("\x00");
    hasher.update(spec.guest);
    return hexOf(&hasher);
}

/// Changes whenever any file is added, removed, resized or touched.
fn fingerprintOf(guest_root: []const u8, entries: []const Entry) [32]u8 {
    var hasher: std.crypto.hash.Blake3 = .init(.{});
    hasher.update("ws copy fragment v1\x00");
    hasher.update(guest_root);
    for (entries) |e| {
        var meta: [1 + 8 + 12]u8 = undefined;
        meta[0] = if (e.host == null) 'd' else 'f';
        std.mem.writeInt(u64, meta[1..9], e.size, .little);
        std.mem.writeInt(i96, meta[9..21], e.mtime_ns, .little);
        hasher.update(&meta);
        hasher.update(e.guest);
        hasher.update("\x00");
    }
    return hexOf(&hasher);
}

fn hexOf(hasher: *std.crypto.hash.Blake3) [32]u8 {
    var digest: [16]u8 = undefined;
    hasher.final(&digest);
    return std.fmt.bytesToHex(digest, .lower);
}

fn manifestOf(arena: std.mem.Allocator, entries: []const Entry) ![]u8 {
    var manifest: std.Io.Writer.Allocating = .init(arena);
    for (entries) |e| {
        const host = e.host orelse continue;
        _ = host;
        if (std.mem.indexOfScalar(u8, e.guest, '\n') != null) return error.Uncacheable;
        manifest.writer.print("{d} {d} {s}\n", .{ e.contents.?.len, e.mtime_ns, e.guest }) catch return error.OutOfMemory;
    }
    return manifest.written();
}

/// Writes the new fragment and manifest, then removes this copy's old ones.
fn saveFragment(io: std.Io, cache: std.Io.Dir, name: []const u8, fragment: []const u8, manifest: []const u8, id: []const u8) !void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    // The manifest goes last: a fragment without one is never trusted.
    const cpio = try std.fmt.bufPrint(&buffer, "{s}.cpio", .{name});
    try writeAtomically(io, cache, cpio, fragment);
    var buffer2: [std.fs.max_path_bytes]u8 = undefined;
    const man = try std.fmt.bufPrint(&buffer2, "{s}.manifest", .{name});
    try writeAtomically(io, cache, man, manifest);

    var it = cache.iterate();
    var old: [8][std.fs.max_path_bytes]u8 = undefined;
    var old_lens: [8]usize = undefined;
    var old_count: usize = 0;
    while (try it.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, id) or std.mem.startsWith(u8, entry.name, name)) continue;
        if (old_count == old.len) break;
        @memcpy(old[old_count][0..entry.name.len], entry.name);
        old_lens[old_count] = entry.name.len;
        old_count += 1;
    }
    for (old[0..old_count], old_lens[0..old_count]) |*o, l| cache.deleteFile(io, o[0..l]) catch {};
}

fn writeAtomically(io: std.Io, dir: std.Io.Dir, name: []const u8, bytes: []const u8) !void {
    var buffer: [std.fs.max_path_bytes]u8 = undefined;
    const temporary = try std.fmt.bufPrint(&buffer, "{s}.tmp", .{name});
    try dir.writeFile(io, .{ .sub_path = temporary, .data = bytes });
    try dir.rename(temporary, dir, name, io);
}

const PreviousFragment = struct {
    files: std.StringHashMapUnmanaged(struct { size: u64, mtime_ns: i96, contents: []const u8 }) = .empty,
};

/// The last fragment saved for this copy, if any: what each file was.
fn loadPrevious(io: std.Io, arena: std.mem.Allocator, cache: std.Io.Dir, id: []const u8) !PreviousFragment {
    var previous: PreviousFragment = .{};
    var manifest_name: ?[]const u8 = null;
    var it = cache.iterate();
    while (try it.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, id) and std.mem.endsWith(u8, entry.name, ".manifest")) {
            manifest_name = try arena.dupe(u8, entry.name);
            break;
        }
    }
    const name = manifest_name orelse return previous;
    const manifest = try cache.readFileAlloc(io, name, arena, .limited(1 << 30));
    const cpio_name = try std.fmt.allocPrint(arena, "{s}.cpio", .{name[0 .. name.len - ".manifest".len]});
    const fragment = try cache.readFileAlloc(io, cpio_name, arena, .limited(1 << 34));

    // Every regular file's contents, by name.
    var contents: std.StringHashMapUnmanaged([]const u8) = .empty;
    var pos: usize = 0;
    while (pos + 110 <= fragment.len) {
        const header = fragment[pos..][0..110];
        if (!std.mem.eql(u8, header[0..6], "070701")) return error.BadFragment;
        const file_mode = try hexField(header, 1);
        const size = try hexField(header, 6);
        const name_size = try hexField(header, 11);
        const name_start = pos + 110;
        if (name_size == 0 or name_start + name_size > fragment.len) return error.BadFragment;
        const entry_name = fragment[name_start..][0 .. name_size - 1];
        const data_start = std.mem.alignForward(usize, name_start + name_size, 4);
        if (data_start + size > fragment.len) return error.BadFragment;
        if (file_mode & 0o170_000 == 0o100_000) try contents.put(arena, entry_name, fragment[data_start..][0..size]);
        pos = std.mem.alignForward(usize, data_start + size, 4);
    }

    var lines = std.mem.splitScalar(u8, manifest, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var fields = std.mem.splitScalar(u8, line, ' ');
        const size = try std.fmt.parseInt(u64, fields.next() orelse return error.BadFragment, 10);
        const mtime = try std.fmt.parseInt(i96, fields.next() orelse return error.BadFragment, 10);
        const path = fields.rest();
        const data = contents.get(path) orelse continue;
        if (data.len != size) continue;
        try previous.files.put(arena, path, .{ .size = size, .mtime_ns = mtime, .contents = data });
    }
    return previous;
}

fn hexField(header: *const [110]u8, index: usize) !u32 {
    return std.fmt.parseInt(u32, header[6 + index * 8 ..][0..8], 16) catch error.BadFragment;
}

// ---------------------------------------------------------------------------
// Tests, on a real folder.
// ---------------------------------------------------------------------------

const testing = std.testing;

fn writeTestFile(dir: std.Io.Dir, path: []const u8, data: []const u8) !void {
    if (std.fs.path.dirname(path)) |parent| try dir.createDirPath(testing.io, parent);
    try dir.writeFile(testing.io, .{ .sub_path = path, .data = data });
}

/// Joins the parts into one archive, as the VM would see it.
fn assemble(arena: std.mem.Allocator, cache: std.Io.Dir, parts: []const Part) ![]u8 {
    var all: std.ArrayList(u8) = .empty;
    for (parts) |part| switch (part) {
        .bytes => |b| try all.appendSlice(arena, b),
        .cached => |c| try all.appendSlice(arena, try cache.readFileAlloc(testing.io, c.name, arena, .unlimited)),
    };
    return all.items;
}

/// The contents of file `name` in a joined archive.
fn fileIn(archive: []const u8, name: []const u8) ?[]const u8 {
    var pos: usize = 0;
    var found: ?[]const u8 = null;
    while (pos + 110 <= archive.len) {
        const header = archive[pos..][0..110];
        const size = hexField(header, 6) catch return null;
        const name_size = hexField(header, 11) catch return null;
        const entry_name = archive[pos + 110 ..][0 .. name_size - 1];
        const data_start = std.mem.alignForward(usize, pos + 110 + name_size, 4);
        if (std.mem.eql(u8, entry_name, name)) found = archive[data_start..][0..size];
        pos = std.mem.alignForward(usize, data_start + size, 4);
    }
    return found;
}

test "second start with unchanged files: served from the cache, nothing read" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "src/main.c", "int main(void) { return 0; }\n");
    try writeTestFile(tmp.dir, "src/lib/util.c", "int util;\n");
    try tmp.dir.createDirPath(testing.io, "src/empty");
    try tmp.dir.createDirPath(testing.io, "cache");
    const cache = try tmp.dir.openDir(testing.io, "cache", .{ .iterate = true });

    const root = try tmp.dir.realPathFileAlloc(testing.io, "src", arena);
    const specs = [_]Spec{.{ .host = root, .guest = "/app/src" }};
    var failure: ?Failure = null;

    var first: Stats = .{};
    const parts1 = try prepare(testing.io, arena, &specs, .{ .cache = cache }, &first, &failure);
    try testing.expectEqual(@as(usize, 2), first.files);
    try testing.expectEqual(@as(usize, 2), first.read_files);
    try testing.expectEqual(@as(usize, 1), first.misses);
    const archive1 = try assemble(arena, cache, parts1);
    try testing.expectEqualStrings("int util;\n", fileIn(archive1, "app/src/lib/util.c").?);
    try testing.expect(std.mem.indexOf(u8, archive1, "app/src/empty\x00") != null);
    try testing.expect(std.mem.indexOf(u8, archive1, "app\x00") != null); // parent folder

    var second: Stats = .{};
    const parts2 = try prepare(testing.io, arena, &specs, .{ .cache = cache }, &second, &failure);
    try testing.expectEqual(@as(usize, 1), second.hits);
    try testing.expectEqual(@as(usize, 0), second.read_files);
    try testing.expect(parts2[0] == .cached);
    try testing.expectEqualSlices(u8, archive1, try assemble(arena, cache, parts2));
}

test "one changed file: only it is read, the rest reused; old fragment removed" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    for (0..50) |i| {
        var name: [32]u8 = undefined;
        try writeTestFile(tmp.dir, try std.fmt.bufPrint(&name, "tree/f{d}.txt", .{i}), "same\n");
    }
    try tmp.dir.createDirPath(testing.io, "cache");
    const cache = try tmp.dir.openDir(testing.io, "cache", .{ .iterate = true });
    const root = try tmp.dir.realPathFileAlloc(testing.io, "tree", arena);
    const specs = [_]Spec{.{ .host = root, .guest = "/t" }};
    var failure: ?Failure = null;

    var first: Stats = .{};
    _ = try prepare(testing.io, arena, &specs, .{ .cache = cache }, &first, &failure);
    try testing.expectEqual(@as(usize, 50), first.read_files);

    // A different size, so the change shows even on a coarse clock.
    try writeTestFile(tmp.dir, "tree/f7.txt", "changed!\n");
    var second: Stats = .{};
    const parts = try prepare(testing.io, arena, &specs, .{ .cache = cache }, &second, &failure);
    try testing.expectEqual(@as(usize, 1), second.misses);
    try testing.expectEqual(@as(usize, 1), second.read_files);
    const archive = try assemble(arena, cache, parts);
    try testing.expectEqualStrings("changed!\n", fileIn(archive, "t/f7.txt").?);
    try testing.expectEqualStrings("same\n", fileIn(archive, "t/f8.txt").?);

    // One fragment and one manifest left.
    var count: usize = 0;
    var it = cache.iterate();
    while (try it.next(testing.io)) |_| count += 1;
    try testing.expectEqual(@as(usize, 2), count);
}

test "without a cache everything is read; a missing path is reported" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try writeTestFile(tmp.dir, "one.sh", "#!/bin/sh\necho hi\n");
    const file = try tmp.dir.realPathFileAlloc(testing.io, "one.sh", arena);
    var failure: ?Failure = null;
    var stats: Stats = .{};
    const parts = try prepare(testing.io, arena, &.{.{ .host = file, .guest = "/usr/bin/one" }}, .{}, &stats, &failure);
    try testing.expectEqualStrings("#!/bin/sh\necho hi\n", fileIn(parts[0].bytes, "usr/bin/one").?);

    const missing = try std.fmt.allocPrint(arena, "{s}.nope", .{file});
    try testing.expectError(error.CopyFailed, prepare(testing.io, arena, &.{.{ .host = missing, .guest = "/x" }}, .{}, &stats, &failure));
    try testing.expectEqualStrings(missing, failure.?.path);
}

// This file is part of WS.
// // // This program is free software: you can redistribute it and/or modify
// // it under the terms of the GNU General Public License as published by
// // the Free Software Foundation, either version 2 of the License, or // (at your option) any later version.
// // See the LICENSE file in the project root for the full license text.
// // // SPDX-License-Identifier: GPL-2.0-or-later
