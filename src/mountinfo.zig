//! Parsing `/proc/self/mountinfo` (and per-PID `mountinfo`) lines.
//! The mount point, root and source fields use the kernel's `\ooo` octal
//! escapes. Mount options stay as written.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// One mount entry. `options` is null when the line has no sixth field before
/// the ` - ` separator; `super_options` is null when the line has no third
/// field after it.
pub const Entry = struct {
    mount_id: u64 = 0,
    /// The `major:minor` device number as written, or empty in an `Entry`
    /// built without one.
    device: []const u8 = "",
    root: []const u8,
    target: []const u8,
    options: ?[]const u8,
    fstype: []const u8,
    source: []const u8,
    /// Per-superblock mount options (the third field after ` - `), kept as
    /// written, or null when absent or omitted in a constructed `Entry`.
    super_options: ?[]const u8 = null,
};

/// Decode kernel `\ooo` octal escapes (three octal digits, the first at most
/// `3`). Any other sequence, including `\+40` or `\400`, stays as written.
/// A string with no backslash is returned as itself without allocating.
pub fn unescape(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    if (std.mem.findScalar(u8, s, '\\') == null) return s;
    const buf = try a.alloc(u8, s.len);
    return unescapeInto(s, buf) orelse unreachable;
}

/// Decode `src` into `dest` with the `\ooo` rules of `unescape`.
/// Returns the slice written, or null when `dest` is shorter than the decoded
/// output. Decoded length is at most `src.len`.
pub fn unescapeInto(src: []const u8, dest: []u8) ?[]u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < src.len) {
        if (src[i] == '\\' and i + 3 < src.len and octDigit(src[i + 1]) and octDigit(src[i + 2]) and octDigit(src[i + 3]) and src[i + 1] <= '3') {
            if (n >= dest.len) return null;
            dest[n] = ((src[i + 1] - '0') << 6) | ((src[i + 2] - '0') << 3) | (src[i + 3] - '0');
            n += 1;
            i += 4;
            continue;
        }
        if (n >= dest.len) return null;
        dest[n] = src[i];
        n += 1;
        i += 1;
    }
    return dest[0..n];
}

fn octDigit(c: u8) bool {
    return c >= '0' and c <= '7';
}

/// Parse every line with a mount point, a filesystem type and a source.
/// Optional fields after the mount options are ignored; malformed or short
/// lines are skipped.
pub fn entries(a: Allocator, text: []const u8) Allocator.Error![]const Entry {
    var list: std.ArrayList(Entry) = .empty;
    errdefer list.deinit(a);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const sep = std.mem.find(u8, line, " - ") orelse continue;
        var head = std.mem.tokenizeScalar(u8, line[0..sep], ' ');
        var fields: [6][]const u8 = undefined;
        var n: usize = 0;
        while (head.next()) |f| {
            if (n < fields.len) fields[n] = f;
            n += 1;
        }
        if (n < 5) continue;
        var tail = std.mem.tokenizeScalar(u8, line[sep + 3 ..], ' ');
        const fstype = tail.next() orelse continue;
        const source = tail.next() orelse continue;
        const super_options = tail.next();
        try list.append(a, .{
            .mount_id = std.fmt.parseInt(u64, fields[0], 10) catch 0,
            .device = fields[2],
            .root = try unescape(a, fields[3]),
            .target = try unescape(a, fields[4]),
            .options = if (n >= 6) fields[5] else null,
            .fstype = fstype,
            .source = try unescape(a, source),
            .super_options = super_options,
        });
    }
    return list.items;
}

const norm_cap: usize = 4096;

fn normalizeAbs(path: []const u8, buf: *[norm_cap]u8) ?[]const u8 {
    if (path.len == 0 or path[0] != '/') return null;
    var n: usize = 0;
    var i: usize = 0;
    while (i < path.len) {
        while (i < path.len and path[i] == '/') i += 1;
        if (i >= path.len) break;
        const start = i;
        while (i < path.len and path[i] != '/') i += 1;
        const comp = path[start..i];
        if (comp.len == 1 and comp[0] == '.') continue;
        if (comp.len == 2 and comp[0] == '.' and comp[1] == '.') {
            while (n > 0 and buf[n - 1] != '/') n -= 1;
            if (n > 0) n -= 1;
            continue;
        }
        if (n + 1 + comp.len > buf.len) return null;
        buf[n] = '/';
        n += 1;
        @memcpy(buf[n..][0..comp.len], comp);
        n += comp.len;
    }
    if (n == 0) {
        buf[0] = '/';
        return buf[0..1];
    }
    return buf[0..n];
}

fn coversNormalized(target: []const u8, path: []const u8) bool {
    if (target.len == 1 and target[0] == '/') return true;
    if (!std.mem.startsWith(u8, path, target)) return false;
    return path.len == target.len or path[target.len] == '/';
}

/// True when `target` is an ancestor mount point of (or equal to) `path`.
/// Both strings are lexically normalized first: repeated slashes collapse,
/// and `.` and `..` are resolved. A path that is not absolute does not match.
pub fn mountCovers(target: []const u8, path: []const u8) bool {
    var tbuf: [norm_cap]u8 = undefined;
    var pbuf: [norm_cap]u8 = undefined;
    const nt = normalizeAbs(target, &tbuf) orelse return false;
    const np = normalizeAbs(path, &pbuf) orelse return false;
    return coversNormalized(nt, np);
}

/// Return the deepest mount entry in `list` whose `target` covers `path`.
/// When multiple mounts share the exact same deepest target (overmounts),
/// returns the last entry in `list` (the active top mount).
pub fn holdingMount(list: []const Entry, path: []const u8) ?Entry {
    var pbuf: [norm_cap]u8 = undefined;
    const np = normalizeAbs(path, &pbuf) orelse return null;
    var best: ?Entry = null;
    var best_len: usize = 0;
    var tbuf: [norm_cap]u8 = undefined;
    for (list) |e| {
        const nt = normalizeAbs(e.target, &tbuf) orelse continue;
        if (!coversNormalized(nt, np)) continue;
        if (best == null or nt.len >= best_len) {
            best = e;
            best_len = nt.len;
        }
    }
    return best;
}

/// Where a path lies on the device of the mount that covers it.
pub const DevicePath = struct {
    /// The mount entry that `holdingMount` selects for the path.
    mount: Entry,
    /// The location on the mount's device. The caller owns this slice.
    path: []u8,
};

/// Return the mount that `holdingMount` selects for `path` and the location
/// of `path` on that mount's device.
/// Returns null for a relative path, a path that no entry covers, and a
/// normalized path past 4096 bytes.
/// The location is the mount's `root` without trailing slashes, followed by
/// the part of the normalized `path` below the normalized `target`.
/// A path equal to that target adds nothing after `root`.
/// An empty location is returned as `/`.
/// `root` is otherwise kept as written, so a root such as `net:[4026531840]`
/// or `/gone//deleted` stays in the result.
/// The caller owns the returned `path`.
pub fn devicePath(a: Allocator, list: []const Entry, path: []const u8) Allocator.Error!?DevicePath {
    const held = holdingMount(list, path) orelse return null;
    var pbuf: [norm_cap]u8 = undefined;
    var tbuf: [norm_cap]u8 = undefined;
    const np = normalizeAbs(path, &pbuf) orelse unreachable;
    const nt = normalizeAbs(held.target, &tbuf) orelse unreachable;
    const below: []const u8 = if (np.len == nt.len)
        ""
    else if (nt.len == 1)
        np
    else
        np[nt.len..];
    const root = std.mem.trimEnd(u8, held.root, "/");
    const joined = if (root.len == 0 and below.len == 0)
        try a.dupe(u8, "/")
    else
        try std.mem.concat(a, u8, &.{ root, below });
    return .{ .mount = held, .path = joined };
}

/// Return the mount entry whose `mount_id` equals `mnt_id` (matching
/// `statx.stx_mnt_id` on Linux 5.8+). Exact integer match, immune to
/// overmounts and path-prefix ambiguity.
pub fn findById(list: []const Entry, mnt_id: u64) ?Entry {
    if (mnt_id == 0) return null;
    for (list) |e| {
        if (e.mount_id == mnt_id) return e;
    }
    return null;
}

test "mountinfo unescape decodes octal and keeps invalid escapes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\36 35 0:35 / /cvmfs/software.eessi.io rw,nosuid shared:1 - fuse cvmfs2 rw
        \\51 22 0:51 /mnt/with\040space /mnt/with\040space ro - tmpfs tmp\040fs ro
        \\52 22 0:52 / /mnt/lit\+40_1\1_0 rw - xfs /dev/sdb1 rw
        \\1 2 0:1 / /only-five - tmpfs tmpfs rw
        \\short
        \\
    ;
    const list = try entries(a, text);
    try std.testing.expectEqual(@as(usize, 4), list.len);
    try std.testing.expectEqualStrings("/cvmfs/software.eessi.io", list[0].target);
    try std.testing.expectEqualStrings("/", list[0].root);
    try std.testing.expectEqualStrings("rw,nosuid", list[0].options.?);
    try std.testing.expectEqualStrings("fuse", list[0].fstype);
    try std.testing.expectEqualStrings("cvmfs2", list[0].source);
    try std.testing.expectEqualStrings("/mnt/with space", list[1].target);
    try std.testing.expectEqualStrings("/mnt/with space", list[1].root);
    try std.testing.expectEqualStrings("tmp fs", list[1].source);
    try std.testing.expectEqualStrings("/mnt/lit\\+40_1\\1_0", list[2].target);
    try std.testing.expect(list[3].options == null);
    try std.testing.expectEqualStrings("/only-five", list[3].target);
    try std.testing.expectEqualStrings("a\tb\nc\\d e", try unescape(a, "a\\011b\\012c\\134d\\040e"));
    try std.testing.expectEqualStrings("\xff", try unescape(a, "\\377"));
    try std.testing.expectEqualStrings("\\400", try unescape(a, "\\400"));
    try std.testing.expectEqualStrings("\\+40", try unescape(a, "\\+40"));
    try std.testing.expectEqualStrings("\\04", try unescape(a, "\\04"));
    var small: [1]u8 = undefined;
    try std.testing.expect(unescapeInto("ab", &small) == null);
    var exact: [1]u8 = undefined;
    try std.testing.expectEqualStrings("\xff", unescapeInto("\\377", &exact).?);
}

test "holdingMount chooses deepest mount and honors overmounts" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\1 0 8:1 / / rw - ext4 /dev/sda1 rw
        \\2 1 0:2 / /scratch rw - nfs server:/scratch rw
        \\3 2 0:3 / /scratch rw - tmpfs tmpfs rw
        \\4 1 0:4 / /scratch2 rw - xfs /dev/sdb1 rw
    ;
    const list = try entries(a, text);
    const m1 = holdingMount(list, "/scratch/job1").?;
    try std.testing.expectEqualStrings("tmpfs", m1.fstype);
    const m2 = holdingMount(list, "/scratch2/job2").?;
    try std.testing.expectEqualStrings("xfs", m2.fstype);
    const m3 = holdingMount(list, "/etc/hosts").?;
    try std.testing.expectEqualStrings("ext4", m3.fstype);
    try std.testing.expect(holdingMount(list, "relative/path") == null);
    try std.testing.expectEqual(@as(u64, 3), m1.mount_id);
    try std.testing.expectEqualStrings("nfs", findById(list, 2).?.fstype);
    try std.testing.expectEqualStrings("tmpfs", findById(list, 3).?.fstype);
    try std.testing.expect(findById(list, 0) == null);
    try std.testing.expect(findById(list, 999) == null);
    try std.testing.expect(!mountCovers("/data", "/data/../etc/cron.d/job"));
    try std.testing.expect(!mountCovers("/data", "/data/./../../etc/cron.d/job"));
    try std.testing.expect(mountCovers("/data", "/data/./job"));
    try std.testing.expect(!mountCovers("/scratch", "/scratch2/job"));
    const dotdot = holdingMount(list, "/scratch/../etc/hosts").?;
    try std.testing.expectEqualStrings("ext4", dotdot.fstype);
    const escaped = try unescape(a, "/scratch/\\056\\056/etc");
    const via_octal = holdingMount(list, escaped).?;
    try std.testing.expectEqualStrings("ext4", via_octal.fstype);
}

test "fuzz mountinfo entries" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [512]u8 = undefined;
            const n = smith.slice(&buf);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const parsed = try entries(arena.allocator(), buf[0..n]);
            for (parsed) |e| {
                _ = mountCovers(e.target, "/tmp/test");
            }
        }
    }.run, .{});
}

test "unescape keeps a plain string, a doubled backslash and a full buffer" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const plain: []const u8 = "fuse";
    const same = try unescape(a, plain);
    try std.testing.expectEqualStrings("fuse", same);
    try std.testing.expect(plain.ptr == same.ptr);
    try std.testing.expectEqualStrings("\\ ", try unescape(a, "\\\\040"));
    var small: [1]u8 = undefined;
    try std.testing.expect(unescapeInto("\\040\\040", &small) == null);
    var room: [4]u8 = undefined;
    try std.testing.expectEqualStrings(" ", unescapeInto("\\040", &room).?);
    try std.testing.expectEqualStrings("a b", unescapeInto("a\\040b", &room).?);
}

test "entries keeps the device field as written" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\22 1 8:1 / / rw - ext4 /dev/sda1 rw
        \\40 22 0:52 /data /apps rw shared:3 - nfs4 server:/export rw
        \\41 22 259:65535 / /five - tmpfs tmpfs rw
        \\42 22 0\0727 / /odd rw - tmpfs tmpfs rw
        \\43 22 0:9 / /no-separator rw tmpfs tmpfs rw
        \\
    ;
    const list = try entries(a, text);
    try std.testing.expectEqual(@as(usize, 4), list.len);
    try std.testing.expectEqualStrings("8:1", list[0].device);
    try std.testing.expectEqualStrings("0:52", list[1].device);
    try std.testing.expectEqualStrings("259:65535", list[2].device);
    try std.testing.expectEqualStrings("0\\0727", list[3].device);
    try std.testing.expectEqualStrings("0:52", holdingMount(list, "/apps/x").?.device);
    try std.testing.expectEqualStrings("259:65535", findById(list, 41).?.device);
    const built: Entry = .{ .root = "/", .target = "/", .options = null, .fstype = "tmpfs", .source = "tmpfs" };
    try std.testing.expectEqualStrings("", built.device);
    try std.testing.expect(built.super_options == null);
}

test "entries keeps per-superblock options as written" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\29 1 0:26 /@ / rw,noatime shared:1 - btrfs /dev/mapper/cryptroot rw,compress=zstd:3,ssd,discard=async,space_cache=v2,user_subvol_rm_allowed,subvolid=256,subvol=/@
        \\30 29 0:27 / /bare rw - tmpfs tmpfs
        \\
    ;
    const list = try entries(a, text);
    try std.testing.expectEqual(@as(usize, 2), list.len);
    try std.testing.expectEqualStrings(
        "rw,compress=zstd:3,ssd,discard=async,space_cache=v2,user_subvol_rm_allowed,subvolid=256,subvol=/@",
        list[0].super_options.?,
    );
    try std.testing.expect(list[1].super_options == null);
    try std.testing.expectEqualStrings(
        list[0].super_options.?,
        holdingMount(list, "/etc/fstab").?.super_options.?,
    );
    try std.testing.expectEqualStrings(
        list[0].super_options.?,
        findById(list, 29).?.super_options.?,
    );
}

fn expectDevicePath(list: []const Entry, path: []const u8, device: []const u8, want: []const u8) !void {
    const got = (try devicePath(std.testing.allocator, list, path)) orelse return error.TestUnexpectedResult;
    defer std.testing.allocator.free(got.path);
    try std.testing.expectEqualStrings(device, got.mount.device);
    try std.testing.expectEqualStrings(want, got.path);
}

test "devicePath maps a path through the mount that covers it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text =
        \\22 1 8:1 / / rw - ext4 /dev/sda1 rw
        \\40 22 0:52 /data /apps rw - nfs4 server:/export rw
        \\41 22 0:52 /data/software/my\040tree /mnt/a\134b rw - nfs4 server:/export rw
        \\42 22 0:60 / /over rw - tmpfs tmpfs rw
        \\43 42 0:61 /top /over rw - tmpfs tmpfs rw
        \\44 22 0:4 net:[4026531840] /run/netns/one rw - nsfs nsfs rw
        \\45 22 0:62 /gone//deleted /stale rw - tmpfs tmpfs rw
        \\46 22 0:63 /\377 /raw\377 rw - tmpfs tmpfs rw
        \\
    ;
    const list = try entries(arena.allocator(), text);
    try expectDevicePath(list, "/apps/software/my tree", "0:52", "/data/software/my tree");
    try expectDevicePath(list, "/apps", "0:52", "/data");
    try expectDevicePath(list, "/mnt/a\\b/x", "0:52", "/data/software/my tree/x");
    try expectDevicePath(list, "/appsx", "8:1", "/appsx");
    try expectDevicePath(list, "/", "8:1", "/");
    try expectDevicePath(list, "/over/x", "0:61", "/top/x");
    try expectDevicePath(list, "/run/netns/one", "0:4", "net:[4026531840]");
    try expectDevicePath(list, "/stale/x", "0:62", "/gone//deleted/x");
    try expectDevicePath(list, "/raw\xff/\xfe", "0:63", "/\xff/\xfe");
    try std.testing.expect((try devicePath(std.testing.allocator, &.{}, "/etc")) == null);
    try std.testing.expect((try devicePath(std.testing.allocator, list[1..2], "/etc")) == null);
    try std.testing.expect((try devicePath(std.testing.allocator, list, "apps/x")) == null);
    try std.testing.expect((try devicePath(std.testing.allocator, list, "")) == null);
}

test "devicePath takes the remainder from the normalized path" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text =
        \\22 1 8:1 / / rw - ext4 /dev/sda1 rw
        \\40 22 0:52 /data/ /apps/ rw - nfs4 server:/export rw
        \\
    ;
    const list = try entries(arena.allocator(), text);
    try expectDevicePath(list, "/apps/../etc", "8:1", "/etc");
    try expectDevicePath(list, "/etc/../apps/x", "0:52", "/data/x");
    try expectDevicePath(list, "//apps/./x/", "0:52", "/data/x");
    try expectDevicePath(list, "/apps/x/..", "0:52", "/data");
    try expectDevicePath(list, "/../../etc//y", "8:1", "/etc/y");
    try expectDevicePath(list, "/apps/..", "8:1", "/");
}

test "devicePath joins a mount at / without adding a slash" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const text =
        \\22 1 8:1 /data/ / rw - ext4 /dev/sda1 rw
        \\23 22 0:4 net:[1] /// rw - nsfs nsfs rw
        \\24 23 8:2 /new/ / rw - ext4 /dev/sdb1 rw
        \\30 22 0:52 /sub/ /apps/ rw - nfs4 server:/export rw
        \\
    ;
    const list = try entries(arena.allocator(), text);
    try expectDevicePath(list, "/", "8:2", "/new");
    try expectDevicePath(list, "/./", "8:2", "/new");
    try expectDevicePath(list, "///", "8:2", "/new");
    try expectDevicePath(list, "/x", "8:2", "/new/x");
    try expectDevicePath(list, "/../../x", "8:2", "/new/x");
    try expectDevicePath(list, "/apps", "0:52", "/sub");
    try expectDevicePath(list, "/apps/", "0:52", "/sub");
    try expectDevicePath(list, "//apps/./y/", "0:52", "/sub/y");
    const only_root = list[0..1];
    try expectDevicePath(only_root, "/", "8:1", "/data");
    try expectDevicePath(only_root, "/\xff", "8:1", "/data/\xff");
    const ns = [_]Entry{.{ .device = "0:4", .root = "net:[1]", .target = "/", .options = null, .fstype = "nsfs", .source = "nsfs" }};
    try expectDevicePath(&ns, "/", "0:4", "net:[1]");
    try expectDevicePath(&ns, "/a", "0:4", "net:[1]/a");
    try expectDevicePath(&ns, "/./a/..", "0:4", "net:[1]");
    const deleted = [_]Entry{.{ .device = "0:62", .root = "/gone//deleted", .target = "/", .options = null, .fstype = "tmpfs", .source = "tmpfs" }};
    try expectDevicePath(&deleted, "/", "0:62", "/gone//deleted");
    try expectDevicePath(&deleted, "/y", "0:62", "/gone//deleted/y");
    const ff = [_]Entry{.{ .device = "0:63", .root = "/\xff/", .target = "/", .options = null, .fstype = "tmpfs", .source = "tmpfs" }};
    try expectDevicePath(&ff, "/", "0:63", "/\xff");
    try expectDevicePath(&ff, "/\xfe", "0:63", "/\xff/\xfe");
    try expectDevicePath(&ff, "/../../\xfe", "0:63", "/\xff/\xfe");
    const slashy = [_]Entry{.{ .device = "9:9", .root = "///", .target = "///", .options = null, .fstype = "tmpfs", .source = "tmpfs" }};
    try expectDevicePath(&slashy, "/", "9:9", "/");
    try expectDevicePath(&slashy, "/a", "9:9", "/a");
}

test "devicePath refuses a path longer than the lookup buffer" {
    const root = [_]Entry{.{ .device = "8:1", .root = "/", .target = "/", .options = null, .fstype = "ext4", .source = "/dev/sda1" }};
    var long: [norm_cap + 1]u8 = @splat('a');
    long[0] = '/';
    try expectDevicePath(&root, long[0..norm_cap], "8:1", long[0..norm_cap]);
    try std.testing.expect((try devicePath(std.testing.allocator, &root, &long)) == null);
    const data = [_]Entry{.{ .device = "8:1", .root = "/data/", .target = "/", .options = null, .fstype = "ext4", .source = "/dev/sda1" }};
    var slashes: [norm_cap + 8]u8 = @splat('/');
    try expectDevicePath(&data, &slashes, "8:1", "/data");
}

fn devicePathTwice(a: Allocator) !void {
    const list = [_]Entry{.{ .device = "8:1", .root = "/", .target = "/mnt", .options = null, .fstype = "ext4", .source = "/dev/sda1" }};
    for ([_][]const u8{ "/mnt", "/mnt/x" }) |path| {
        const got = (try devicePath(a, &list, path)) orelse return error.TestUnexpectedResult;
        a.free(got.path);
    }
}

test "devicePath reports a failed allocation" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, devicePathTwice, .{});
}
