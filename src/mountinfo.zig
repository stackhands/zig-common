//! Parsing `/proc/self/mountinfo` (and per-PID `mountinfo`) lines.
//! The mount point, root and source fields use the kernel's `\ooo` octal
//! escapes. Mount options stay as written.
const std = @import("std");

const Allocator = std.mem.Allocator;

/// One mount entry. `options` is null when the line has no sixth field before
/// the ` - ` separator.
pub const Entry = struct {
    mount_id: u64 = 0,
    root: []const u8,
    target: []const u8,
    options: ?[]const u8,
    fstype: []const u8,
    source: []const u8,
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
        try list.append(a, .{
            .mount_id = std.fmt.parseInt(u64, fields[0], 10) catch 0,
            .root = try unescape(a, fields[3]),
            .target = try unescape(a, fields[4]),
            .options = if (n >= 6) fields[5] else null,
            .fstype = fstype,
            .source = try unescape(a, source),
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
