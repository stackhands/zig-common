//! Per-filesystem Linux capability detection, tuning, and native metadata
//! probes built on `fstatfs(2)`, `/proc/self/mountinfo`, and `fgetxattr(2)`.
//!
//! Covers local filesystems (`ext4`, `xfs`, `btrfs`, `f2fs`, `zfs`, `bcachefs`,
//! `tmpfs`, `overlay`), HPC parallel filesystems (`gpfs`, `lustre`, `beegfs`,
//! `ceph`, `panfs`), network filesystems (`nfs`, `cifs`/`smb3`, `afs`, `9p`),
//! and FUSE-backed mounts (`cvmfs`, `gvfs`, `sshfs`, `fuse-overlayfs`,
//! `virtiofs`, `glusterfs`).
//!
//! Non-FUSE filesystems are classified in one O(1) `fstatfs(2)` syscall with
//! zero `/proc` I/O. Only `FUSE_SUPER_MAGIC` mounts consult `mountinfo` to
//! distinguish CernVM-FS, GVFS, SSHFS, virtiofs, and generic FUSE daemons.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const fsx = @import("fsx.zig");
const mountinfo = @import("mountinfo.zig");
const test_support = @import("test_support.zig");

const Allocator = std.mem.Allocator;

/// Linux `statfs.f_type` filesystem magic constants (`<linux/magic.h>` plus
/// widely deployed HPC parallel filesystems).
pub const Magic = struct {
    pub const ext4: u64 = 0xEF53;
    pub const xfs: u64 = 0x58465342;
    pub const btrfs: u64 = 0x9123683E;
    pub const f2fs: u64 = 0xF2F52010;
    pub const zfs: u64 = 0x2FC12FC1;
    pub const bcachefs: u64 = 0xCA451A4E;
    pub const tmpfs: u64 = 0x01021994;
    pub const ramfs: u64 = 0x858458F6;
    pub const hugetlbfs: u64 = 0x958458F6;
    pub const overlayfs: u64 = 0x794C7630;
    pub const squashfs: u64 = 0x73717368;
    pub const erofs: u64 = 0xE0F5E1E2;
    pub const gpfs: u64 = 0x47504653; // "GPFS" (IBM Spectrum Scale)
    pub const lustre: u64 = 0x0BD00BD0; // LL_SUPER_MAGIC
    pub const beegfs: u64 = 0x19830326;
    pub const ceph: u64 = 0x00C36400;
    pub const panfs: u64 = 0xAAD7AAEA;
    pub const nfs: u64 = 0x6969;
    pub const cifs: u64 = 0xFF534D42;
    pub const smb2: u64 = 0xFE534D42;
    pub const smb: u64 = 0x517B;
    pub const afs_fs: u64 = 0x6B414653;
    pub const afs_super: u64 = 0x5346414F;
    pub const v9fs: u64 = 0x01021997;
    pub const fuse: u64 = 0x65735546;
    pub const fuse_ctl: u64 = 0x65735543;
    pub const autofs: u64 = 0x0187;
    pub const proc: u64 = 0x9FA0;
    pub const sysfs: u64 = 0x62656572;
    pub const cgroup2: u64 = 0x63677270;
};

/// `statfs.f_flags` mount flag bits (`<linux/statfs.h>`).
pub const ST = struct {
    pub const rdonly: u64 = 0x0001;
    pub const nosuid: u64 = 0x0002;
    pub const nodev: u64 = 0x0004;
    pub const noexec: u64 = 0x0008;
    pub const synchronous: u64 = 0x0010;
    pub const noatime: u64 = 0x0400;
    pub const nodiratime: u64 = 0x0800;
    pub const relatime: u64 = 0x1000;
};

/// Specific filesystem family identified from kernel magic and/or mountinfo.
pub const FsKind = enum {
    ext4,
    xfs,
    btrfs,
    f2fs,
    zfs,
    bcachefs,
    tmpfs,
    ramfs,
    overlay,
    squashfs,
    erofs,
    gpfs,
    lustre,
    beegfs,
    ceph,
    panfs,
    wekafs,
    nfs,
    cifs,
    afs,
    v9fs,
    cvmfs,
    gvfs,
    sshfs,
    fuse_overlayfs,
    virtiofs,
    glusterfs,
    fuse_other,
    autofs,
    pseudo,
    unknown,

    pub fn name(self: FsKind) []const u8 {
        return switch (self) {
            .v9fs => "9p",
            .fuse_overlayfs => "fuse-overlayfs",
            .fuse_other => "fuse",
            else => @tagName(self),
        };
    }

    /// True for cluster-wide parallel HPC filesystems (GPFS, Lustre, BeeGFS,
    /// CephFS, PanFS, WekaFS).
    pub fn isParallelHpc(self: FsKind) bool {
        return switch (self) {
            .gpfs, .lustre, .beegfs, .ceph, .panfs, .wekafs => true,
            else => false,
        };
    }

    /// True for virtual FUSE mounts (`cvmfs`, `gvfs`, `sshfs`, `glusterfs`,
    /// `fuse-overlayfs`, `virtiofs`, or generic `fuse`).
    pub fn isVirtualFuse(self: FsKind) bool {
        return switch (self) {
            .cvmfs, .gvfs, .sshfs, .glusterfs, .fuse_overlayfs, .virtiofs, .fuse_other => true,
            else => false,
        };
    }
};

/// Broad operational storage class.
pub const Locality = enum {
    local_disk,
    memory,
    network_parallel,
    network_shared,
    content_addressed_ro,
    virtual_desktop_fuse,
    read_only_image,
    overlay,
    pseudo,
    unknown,
};

/// Per-filesystem capabilities, mount flags, and I/O tuning hints.
pub const Profile = struct {
    kind: FsKind = .unknown,
    locality: Locality = .unknown,
    magic: u64 = 0,
    block_size: u64 = 4096,
    fragment_size: u64 = 4096,
    name_max: u64 = 255,
    readonly: bool = false,
    noexec: bool = false,
    nosuid: bool = false,
    nodev: bool = false,
    inodes_counted: bool = true,
    /// True when `ioctl(FICLONE)` CoW reflinks are worth attempting before byte copy.
    supports_ficlone: bool = false,
    /// True when `O_TMPFILE` + `linkat` is natively supported (avoids EOPNOTSUPP RPCs).
    supports_o_tmpfile: bool = false,
    /// Fast hint whether `renameat2(RENAME_EXCHANGE)` is expected to work.
    supports_rename_exchange_hint: bool = true,
    /// True when POSIX `flock`/`fcntl` advisory locks are supported.
    supports_posix_locks: bool = true,
    /// True on IBM Spectrum Scale (GPFS), where unlisted `system.nfs4_acl` is mode-derived.
    has_gpfs_virtual_nfs4_acl: bool = false,
    /// True on CernVM-FS, where `user.revision`, `user.proxy`, `user.nioerr`, etc. are virtual xattrs.
    has_cvmfs_xattrs: bool = false,
    /// True on Lustre, where `lustre.lov` exposes OST stripe geometry.
    has_lustre_lov_xattr: bool = false,
    /// True when per-file `fsync` carries high MDS/NSD latency (prefer deferred flush / `syncfs`).
    prefer_deferred_sync: bool = false,
    /// True when metadata-only tree walks benefit from `AT_STATX_DONT_SYNC` (skips Lustre OST glimpse / NFS getattr).
    prefer_dont_sync_statx: bool = false,
    /// Recommended `io_uring` `IORING_OP_STATX` ring depth (0 disables ring overhead on tmpfs/gvfs).
    uring_batch_depth: u16 = 0,
    /// Tuned streaming I/O buffer size in bytes (`[64 KiB, 4 MiB]`).
    io_chunk_size: usize = 256 * 1024,

    /// True for shared network, parallel cluster, or content-addressed filesystems.
    pub fn isShared(self: Profile) bool {
        return switch (self.locality) {
            .network_parallel, .network_shared, .content_addressed_ro => true,
            else => false,
        };
    }

    /// True when this mount is unsuitable as a build workspace or install prefix
    /// (GVFS virtual desktop mounts, read-only images, CVMFS, pseudo-filesystems,
    /// or mounts marked `ro`/`noexec`).
    pub fn isUnsafeWorkspace(self: Profile) bool {
        if (self.readonly or self.noexec) return true;
        return switch (self.locality) {
            .virtual_desktop_fuse, .content_addressed_ro, .read_only_image, .pseudo => true,
            else => false,
        };
    }

    /// True for node-local block disks (ext4, XFS, Btrfs, F2FS, ZFS, bcachefs).
    pub fn isNodeLocalDisk(self: Profile) bool {
        return self.locality == .local_disk;
    }

    /// Recommended `statx(2)` `AT_*` flags for this filesystem. Always passes
    /// `AT_NO_AUTOMOUNT`, adds `AT_SYMLINK_NOFOLLOW` when `!follow`, and adds
    /// `AT_STATX_DONT_SYNC` when the profile recommends avoiding MDS/OST
    /// sync round trips.
    pub fn statxFlags(self: Profile, follow: bool) u32 {
        var flags: u32 = linux.AT.NO_AUTOMOUNT | (if (follow) @as(u32, 0) else linux.AT.SYMLINK_NOFOLLOW);
        if (self.prefer_dont_sync_statx) flags |= linux.AT.STATX_DONT_SYNC;
        return flags;
    }

    /// True when the mount is writable, executable, and safe for build outputs.
    pub fn canWriteExecutable(self: Profile) bool {
        return !self.isUnsafeWorkspace();
    }

    /// Workspace storage class string matching `eb-local`'s conventions while
    /// distinguishing GVFS virtual desktop mounts from node-local disks.
    pub fn workspaceClass(self: Profile) []const u8 {
        return switch (self.locality) {
            .network_parallel, .network_shared, .content_addressed_ro => "shared",
            .virtual_desktop_fuse => "virtual",
            else => "node-local",
        };
    }
};

/// Classify a Linux `statfs.f_type` magic value without reading `/proc`.
pub fn classifyMagic(magic: u64) FsKind {
    return switch (magic) {
        Magic.ext4 => .ext4,
        Magic.xfs => .xfs,
        Magic.btrfs => .btrfs,
        Magic.f2fs => .f2fs,
        Magic.zfs => .zfs,
        Magic.bcachefs => .bcachefs,
        Magic.tmpfs => .tmpfs,
        Magic.ramfs, Magic.hugetlbfs => .ramfs,
        Magic.overlayfs => .overlay,
        Magic.squashfs => .squashfs,
        Magic.erofs => .erofs,
        Magic.gpfs => .gpfs,
        Magic.lustre => .lustre,
        Magic.beegfs => .beegfs,
        Magic.ceph => .ceph,
        Magic.panfs => .panfs,
        Magic.nfs => .nfs,
        Magic.cifs, Magic.smb2, Magic.smb => .cifs,
        Magic.afs_fs, Magic.afs_super => .afs,
        Magic.v9fs => .v9fs,
        Magic.fuse => .fuse_other,
        Magic.autofs => .autofs,
        Magic.fuse_ctl, Magic.proc, Magic.sysfs, Magic.cgroup2 => .pseudo,
        else => .unknown,
    };
}

/// Classify a filesystem from `/proc/self/mountinfo` (`fstype`, `source`, `target`).
/// Resolves FUSE sub-types including CernVM-FS (`cvmfs2` / `fuse.cvmfs`),
/// GVFS (`fuse.gvfsd-fuse` / `gvfsd-fuse`), SSHFS, FUSE-overlayfs, GlusterFS,
/// Ceph-FUSE, and virtiofs.
pub fn classifyMount(fstype: []const u8, source: []const u8, target: []const u8) FsKind {
    // Explicit CVMFS checks first (covers both `fuse` + source `cvmfs2` and `fuse.cvmfs`).
    if (std.mem.indexOf(u8, fstype, "cvmfs") != null) return .cvmfs;
    if ((std.mem.eql(u8, fstype, "fuse") or std.mem.startsWith(u8, fstype, "fuse.")) and
        (std.mem.eql(u8, source, "cvmfs2") or std.mem.startsWith(u8, source, "cvmfs2")))
        return .cvmfs;

    // GVFS (GNOME Virtual File System FUSE daemon).
    if (std.mem.indexOf(u8, fstype, "gvfs") != null or
        std.mem.eql(u8, source, "gvfsd-fuse") or
        std.mem.startsWith(u8, source, "gvfsd-fuse"))
        return .gvfs;
    if ((std.mem.eql(u8, fstype, "fuse") or std.mem.startsWith(u8, fstype, "fuse.")) and
        (std.mem.endsWith(u8, target, "/gvfs") or std.mem.indexOf(u8, target, "/gvfs/") != null))
        return .gvfs;

    // Other named FUSE / virtiofs / network mounts.
    if (std.mem.eql(u8, fstype, "fuse.sshfs") or std.mem.eql(u8, fstype, "sshfs")) return .sshfs;
    if (std.mem.eql(u8, fstype, "fuse.fuse-overlayfs") or std.mem.eql(u8, fstype, "fuse-overlayfs") or std.mem.eql(u8, source, "fuse-overlayfs")) return .fuse_overlayfs;
    if (std.mem.eql(u8, fstype, "virtiofs")) return .virtiofs;
    if (std.mem.eql(u8, fstype, "fuse.glusterfs") or std.mem.eql(u8, fstype, "glusterfs")) return .glusterfs;
    if (std.mem.eql(u8, fstype, "fuse.ceph") or std.mem.eql(u8, fstype, "ceph")) return .ceph;
    if (std.mem.eql(u8, fstype, "gpfs") or std.mem.eql(u8, fstype, "mmfs")) return .gpfs;
    if (std.mem.eql(u8, fstype, "lustre")) return .lustre;
    if (std.mem.eql(u8, fstype, "beegfs") or std.mem.eql(u8, fstype, "fhgfs")) return .beegfs;
    if (std.mem.eql(u8, fstype, "panfs")) return .panfs;
    if (std.mem.eql(u8, fstype, "wekafs") or std.mem.eql(u8, fstype, "fuse.wekafs")) return .wekafs;
    if (std.mem.eql(u8, fstype, "nfs") or std.mem.eql(u8, fstype, "nfs4")) return .nfs;
    if (std.mem.eql(u8, fstype, "cifs") or std.mem.eql(u8, fstype, "smb") or std.mem.eql(u8, fstype, "smb2") or std.mem.eql(u8, fstype, "smb3") or std.mem.eql(u8, fstype, "smbfs")) return .cifs;
    if (std.mem.eql(u8, fstype, "afs") or std.mem.eql(u8, fstype, "openafs")) return .afs;
    if (std.mem.eql(u8, fstype, "9p")) return .v9fs;
    if (std.mem.eql(u8, fstype, "ext4") or std.mem.eql(u8, fstype, "ext3") or std.mem.eql(u8, fstype, "ext2")) return .ext4;
    if (std.mem.eql(u8, fstype, "xfs")) return .xfs;
    if (std.mem.eql(u8, fstype, "btrfs")) return .btrfs;
    if (std.mem.eql(u8, fstype, "f2fs")) return .f2fs;
    if (std.mem.eql(u8, fstype, "zfs")) return .zfs;
    if (std.mem.eql(u8, fstype, "bcachefs")) return .bcachefs;
    if (std.mem.eql(u8, fstype, "tmpfs") or std.mem.eql(u8, fstype, "devtmpfs")) return .tmpfs;
    if (std.mem.eql(u8, fstype, "ramfs")) return .ramfs;
    if (std.mem.eql(u8, fstype, "overlay") or std.mem.eql(u8, fstype, "overlayfs")) return .overlay;
    if (std.mem.eql(u8, fstype, "squashfs")) return .squashfs;
    if (std.mem.eql(u8, fstype, "erofs")) return .erofs;
    if (std.mem.eql(u8, fstype, "autofs")) return .autofs;
    if (std.mem.eql(u8, fstype, "proc") or std.mem.eql(u8, fstype, "sysfs") or std.mem.eql(u8, fstype, "cgroup2") or std.mem.eql(u8, fstype, "cgroup")) return .pseudo;
    if (std.mem.eql(u8, fstype, "fuse") or std.mem.startsWith(u8, fstype, "fuse.") or std.mem.eql(u8, fstype, "fuseblk")) return .fuse_other;
    return .unknown;
}

/// Build a complete `Profile` for a known `FsKind` without requiring a syscall.
pub fn defaultsFor(kind: FsKind) Profile {
    var p: Profile = .{ .kind = kind };
    p.locality = switch (kind) {
        .ext4, .xfs, .btrfs, .f2fs, .zfs, .bcachefs => .local_disk,
        .tmpfs, .ramfs => .memory,
        .gpfs, .lustre, .beegfs, .ceph, .panfs, .wekafs => .network_parallel,
        .nfs, .cifs, .afs, .v9fs, .sshfs, .glusterfs, .virtiofs => .network_shared,
        .cvmfs => .content_addressed_ro,
        .gvfs => .virtual_desktop_fuse,
        .squashfs, .erofs => .read_only_image,
        .overlay, .fuse_overlayfs => .overlay,
        .autofs, .pseudo => .pseudo,
        .fuse_other, .unknown => .unknown,
    };
    p.supports_ficlone = switch (kind) {
        .btrfs, .xfs, .bcachefs, .nfs, .cifs, .overlay => true,
        else => false,
    };
    p.supports_o_tmpfile = switch (kind) {
        .ext4, .xfs, .btrfs, .tmpfs, .f2fs, .overlay => true,
        else => false,
    };
    p.supports_rename_exchange_hint = switch (kind) {
        .ext4, .xfs, .btrfs, .f2fs, .tmpfs, .overlay, .zfs, .bcachefs => true,
        else => false,
    };
    p.supports_posix_locks = switch (kind) {
        .gvfs, .cvmfs, .squashfs, .erofs, .pseudo, .autofs => false,
        else => true,
    };
    p.has_gpfs_virtual_nfs4_acl = (kind == .gpfs);
    p.has_cvmfs_xattrs = (kind == .cvmfs);
    p.has_lustre_lov_xattr = (kind == .lustre);
    p.prefer_deferred_sync = switch (kind) {
        .gpfs, .lustre, .beegfs, .ceph, .panfs, .wekafs, .nfs, .cifs, .glusterfs => true,
        else => false,
    };
    p.prefer_dont_sync_statx = switch (kind) {
        .lustre, .gpfs, .beegfs, .ceph, .panfs, .wekafs, .nfs, .cifs, .cvmfs, .squashfs, .erofs, .sshfs, .glusterfs => true,
        else => false,
    };
    p.uring_batch_depth = switch (kind) {
        .gpfs, .lustre, .beegfs, .ceph, .panfs, .wekafs => 128,
        .nfs, .cifs, .afs, .sshfs, .glusterfs, .virtiofs, .v9fs => 64,
        .ext4, .xfs, .btrfs, .f2fs, .zfs, .bcachefs, .overlay, .fuse_overlayfs, .cvmfs, .squashfs, .erofs => 32,
        .tmpfs, .ramfs, .gvfs, .autofs, .pseudo, .fuse_other, .unknown => 0,
    };
    p.io_chunk_size = switch (kind) {
        .lustre, .gpfs, .beegfs, .panfs, .wekafs => 1024 * 1024,
        .nfs, .ceph, .cifs, .zfs => 512 * 1024,
        .tmpfs, .ramfs => 128 * 1024,
        else => 256 * 1024,
    };
    if (kind == .cvmfs or kind == .squashfs or kind == .erofs) {
        p.readonly = true;
    }
    return p;
}

/// Construct a `Profile` from kernel `fsx.StatFs` and an optional parsed
/// `mountinfo.Entry` (used to disambiguate `FUSE_SUPER_MAGIC` or unknown magic).
pub fn fromStatFs(sf: fsx.StatFs, mount: ?mountinfo.Entry) Profile {
    const magic: u64 = @bitCast(sf.fs_type);
    var kind = classifyMagic(magic);
    if (mount) |m| {
        if (kind == .fuse_other or kind == .unknown) {
            const mk = classifyMount(m.fstype, m.source, m.target);
            if (mk != .unknown) kind = mk;
        }
    }
    var p = defaultsFor(kind);
    p.magic = magic;
    p.block_size = if (sf.block_size > 0) @intCast(sf.block_size) else 4096;
    p.fragment_size = if (sf.fragment_size > 0) @intCast(sf.fragment_size) else p.block_size;
    p.name_max = if (sf.name_max > 0) @intCast(sf.name_max) else 255;
    const flags: u64 = @bitCast(sf.flags);
    p.readonly = p.readonly or ((flags & ST.rdonly) != 0);
    p.noexec = (flags & ST.noexec) != 0;
    p.nosuid = (flags & ST.nosuid) != 0;
    p.nodev = (flags & ST.nodev) != 0;
    p.inodes_counted = sf.files != 0;

    // Align streaming buffer to reported filesystem block size within [64 KiB, 4 MiB].
    const clamped_blk: usize = @intCast(@min(@max(p.block_size, 64 * 1024), 4 * 1024 * 1024));
    if (clamped_blk > p.io_chunk_size) p.io_chunk_size = clamped_blk;
    // Mountinfo is the only way to tell GVFS, CVMFS, and sshfs from a local disk.
    // No resolved entry must not look like a writable node-local workspace.
    if (mount == null and (kind == .fuse_other or kind == .unknown)) {
        p.locality = .virtual_desktop_fuse;
        p.supports_posix_locks = false;
    }
    return p;
}

fn applyLustreStripeFd(fd: fsx.fd_t, prof: *Profile) void {
    if (!prof.has_lustre_lov_xattr) return;
    if (readLustreStripeFd(fd)) |stripe| {
        if (stripe.stripe_size >= 64 * 1024 and stripe.stripe_size <= 4 * 1024 * 1024) {
            prof.io_chunk_size = stripe.stripe_size;
        }
    }
}

fn applyLustreStripePath(path: []const u8, prof: *Profile) void {
    if (!prof.has_lustre_lov_xattr) return;
    const rfd = sys.openat(fsx.cwd, path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true, .NONBLOCK = true }, 0) catch return;
    defer sys.close(rfd);
    applyLustreStripeFd(rfd, prof);
}

/// Probe the filesystem holding `fd`, using a caller-supplied parsed
/// `/proc/self/mountinfo` table (zero `/proc` I/O).
pub fn probeFdWithMountInfo(fd: fsx.fd_t, list: []const mountinfo.Entry) fsx.Error!Profile {
    const sf = try fsx.fstatfs(fd);
    const magic: u64 = @bitCast(sf.fs_type);
    const kind = classifyMagic(magic);
    var entry: ?mountinfo.Entry = null;
    if ((kind == .fuse_other or kind == .unknown) and list.len > 0) {
        if (fsx.fstat(fd)) |st| {
            entry = mountinfo.findById(list, st.mnt_id);
        } else |_| {}
        if (entry == null) {
            var rbuf: [sys.path_max]u8 = undefined;
            if (fsx.realpathFd(fd, &rbuf)) |rp| {
                entry = mountinfo.holdingMount(list, rp);
            } else |_| {}
        }
    }
    var prof = fromStatFs(sf, entry);
    applyLustreStripeFd(fd, &prof);
    return prof;
}

/// Probe the filesystem holding `fd`. For non-FUSE filesystems this performs
/// a single `fstatfs(2)` syscall and touches no `/proc` files. Only when the
/// kernel reports `FUSE_SUPER_MAGIC` or an unknown magic does it consult
/// `/proc/self/mountinfo` to disambiguate CVMFS, GVFS, SSHFS, virtiofs, etc.
/// If that table cannot be read or has no entry for `fd`, the profile is an
/// unsafe virtual workspace, not a node-local disk.
pub fn probeFd(a: Allocator, fd: fsx.fd_t) fsx.Error!Profile {
    const sf = try fsx.fstatfs(fd);
    const magic: u64 = @bitCast(sf.fs_type);
    const kind = classifyMagic(magic);
    if (kind != .fuse_other and kind != .unknown) {
        var prof = fromStatFs(sf, null);
        applyLustreStripeFd(fd, &prof);
        return prof;
    }
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const list = readSelfMountInfo(arena.allocator()) orelse {
        var prof = fromStatFs(sf, null);
        applyLustreStripeFd(fd, &prof);
        return prof;
    };
    return probeFdWithMountInfo(fd, list);
}

/// Probe the filesystem holding `path` (follows symlinks to resolve the real
/// backing mount). Uses `O_PATH` so it succeeds even on non-readable/0000
/// directories and never blocks on FIFOs.
pub fn probePath(a: Allocator, path: []const u8) fsx.Error!Profile {
    const fd = try sys.openat(fsx.cwd, path, .{ .PATH = true, .CLOEXEC = true }, 0);
    defer sys.close(fd);
    // `fstatfs` works on `O_PATH` descriptors on Linux 3.12+; fall back to
    // `statfs(path)` if an older kernel rejects `fstatfs` on an `O_PATH` fd.
    const sf = fsx.fstatfs(fd) catch try fsx.statfs(path);
    const magic: u64 = @bitCast(sf.fs_type);
    const kind = classifyMagic(magic);
    if (kind != .fuse_other and kind != .unknown) {
        var prof = fromStatFs(sf, null);
        applyLustreStripePath(path, &prof);
        return prof;
    }

    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var entry: ?mountinfo.Entry = null;
    if (readSelfMountInfo(arena.allocator())) |list| {
        if (fsx.fstat(fd)) |st| {
            entry = mountinfo.findById(list, st.mnt_id);
        } else |_| {}
        if (entry == null) {
            var rbuf: [sys.path_max]u8 = undefined;
            if (fsx.realpathFd(fd, &rbuf)) |rp| {
                entry = mountinfo.holdingMount(list, rp);
            } else |_| if (path.len > 0 and path[0] == '/') {
                entry = mountinfo.holdingMount(list, path);
            }
        }
    }
    // `entry` stays null when mountinfo could not be read, or the path is
    // relative and realpath failed. fromStatFs then fails closed.
    var prof = fromStatFs(sf, entry);
    applyLustreStripePath(path, &prof);
    return prof;
}

/// Parsed mount table, or null if it could not be read. Null is a failure,
/// not an empty table.
fn readSelfMountInfo(a: Allocator) ?[]const mountinfo.Entry {
    const mfd = sys.openat(fsx.cwd, "/proc/self/mountinfo", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0) catch return null;
    defer sys.close(mfd);
    const data = fsx.readAll(a, mfd, 16 << 20) catch return null;
    return mountinfo.entries(a, data) catch return null;
}

// ---- CernVM-FS live virtual xattr telemetry -------------------------------

/// Live CernVM-FS client telemetry read directly via `fgetxattr(2)` on a
/// mounted repository directory — sub-millisecond, zero subprocesses, and
/// works without `cvmfs_config` on `PATH` or inside `cvmfsexec` namespaces.
pub const CvmfsTelemetry = struct {
    revision: ?u64 = null,
    version: ?[]const u8 = null,
    fqrn: ?[]const u8 = null,
    proxy: ?[]const u8 = null,
    host: ?[]const u8 = null,
    hash: ?[]const u8 = null,
    pid: ?u32 = null,
    expires_min: ?i64 = null,
    io_errors: ?u64 = null,
    loaded_catalogs: ?u64 = null,
    uptime_min: ?u64 = null,

    pub fn hasAny(self: CvmfsTelemetry) bool {
        return self.revision != null or self.version != null or self.fqrn != null or
            self.proxy != null or self.host != null or self.hash != null or
            self.pid != null or self.expires_min != null or self.io_errors != null or
            self.loaded_catalogs != null or self.uptime_min != null;
    }

    /// True when the CernVM-FS client has recorded any I/O errors (`user.nioerr > 0`).
    pub fn hasIoErrors(self: CvmfsTelemetry) bool {
        return (self.io_errors orelse 0) > 0;
    }

    pub fn deinit(self: CvmfsTelemetry, a: Allocator) void {
        if (self.version) |s| a.free(s);
        if (self.fqrn) |s| a.free(s);
        if (self.proxy) |s| a.free(s);
        if (self.host) |s| a.free(s);
        if (self.hash) |s| a.free(s);
    }
};

fn readXattrTrim(fd: fsx.fd_t, name: [:0]const u8, buf: []u8) ?[]const u8 {
    const raw = fsx.fgetxattr(fd, name, buf) catch return null;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n\x00");
    return if (trimmed.len > 0) trimmed else null;
}

/// Read CernVM-FS virtual `user.*` extended attributes from an open directory
/// descriptor. Returns `null` when the filesystem exposes none of them.
pub fn readCvmfsTelemetryFd(a: Allocator, fd: fsx.fd_t) Allocator.Error!?CvmfsTelemetry {
    var buf: [4096]u8 = undefined;
    var out: CvmfsTelemetry = .{};
    errdefer out.deinit(a);

    if (readXattrTrim(fd, "user.revision", &buf)) |s|
        out.revision = std.fmt.parseInt(u64, s, 10) catch null;
    if (readXattrTrim(fd, "user.version", &buf)) |s|
        out.version = try a.dupe(u8, s);
    if (readXattrTrim(fd, "user.fqrn", &buf)) |s|
        out.fqrn = try a.dupe(u8, s);
    if (readXattrTrim(fd, "user.proxy", &buf)) |s|
        out.proxy = try a.dupe(u8, s);
    if (readXattrTrim(fd, "user.host", &buf)) |s|
        out.host = try a.dupe(u8, s);
    if (readXattrTrim(fd, "user.hash", &buf)) |s|
        out.hash = try a.dupe(u8, s);
    if (readXattrTrim(fd, "user.pid", &buf)) |s|
        out.pid = std.fmt.parseInt(u32, s, 10) catch null;
    if (readXattrTrim(fd, "user.expires", &buf)) |s|
        out.expires_min = std.fmt.parseInt(i64, s, 10) catch null;
    if (readXattrTrim(fd, "user.nioerr", &buf)) |s|
        out.io_errors = std.fmt.parseInt(u64, s, 10) catch null;
    if (readXattrTrim(fd, "user.nclg", &buf)) |s|
        out.loaded_catalogs = std.fmt.parseInt(u64, s, 10) catch null;
    if (readXattrTrim(fd, "user.uptime", &buf)) |s|
        out.uptime_min = std.fmt.parseInt(u64, s, 10) catch null;

    if (!out.hasAny()) return null;
    return out;
}

/// Read CernVM-FS virtual xattr telemetry from `repo_path` (e.g.
/// `/cvmfs/software.eessi.io`). Returns `null` if the path cannot be opened
/// as a directory or exposes no CVMFS xattrs.
pub fn readCvmfsTelemetryPath(a: Allocator, repo_path: []const u8) Allocator.Error!?CvmfsTelemetry {
    const fd = fsx.openDir(fsx.cwd, repo_path, true) catch return null;
    defer sys.close(fd);
    return readCvmfsTelemetryFd(a, fd);
}

// ---- Lustre LOV stripe metadata via `lustre.lov` xattr --------------------

/// Lustre OST stripe layout decoded from a `lustre.lov` `lov_user_md_v1`/`v3`
/// extended attribute without linking `liblustreapi`.
pub const LustreStripe = struct {
    pattern: u32,
    stripe_size: u32,
    stripe_count: u16,
    stripe_offset: u16,

    /// True when objects are striped across more than one Lustre OST.
    pub fn isStriped(self: LustreStripe) bool {
        return self.stripe_count > 1;
    }
};

const lov_user_magic_v1: u32 = 0x0BD10BD0;
const lov_user_magic_v3: u32 = 0x0BD30BD0;

/// Parse raw little-endian `lov_user_md_v1` / `lov_user_md_v3` bytes.
pub fn parseLustreLov(bytes: []const u8) ?LustreStripe {
    if (bytes.len < 32) return null;
    const magic = std.mem.readInt(u32, bytes[0..4], .little);
    if (magic != lov_user_magic_v1 and magic != lov_user_magic_v3) return null;
    const pattern = std.mem.readInt(u32, bytes[4..8], .little);
    // bytes[8..24]: object_id (u64) + object_seq (u64)
    const stripe_size = std.mem.readInt(u32, bytes[24..28], .little);
    const stripe_count = std.mem.readInt(u16, bytes[28..30], .little);
    const stripe_offset = std.mem.readInt(u16, bytes[30..32], .little);
    return .{
        .pattern = pattern,
        .stripe_size = stripe_size,
        .stripe_count = stripe_count,
        .stripe_offset = stripe_offset,
    };
}

/// Read Lustre stripe metadata from `fd` via `fgetxattr("lustre.lov")`.
pub fn readLustreStripeFd(fd: fsx.fd_t) ?LustreStripe {
    var buf: [512]u8 = undefined;
    const raw = fsx.fgetxattr(fd, "lustre.lov", &buf) catch return null;
    return parseLustreLov(raw);
}

// ---- tests ----------------------------------------------------------------

const testing = std.testing;

fn fakeStatFs(magic: u64, blksize: i64, flags: i64, files: u64) fsx.StatFs {
    return .{
        .fs_type = @bitCast(magic),
        .block_size = blksize,
        .blocks = 1000,
        .blocks_free = 500,
        .blocks_available = 500,
        .files = files,
        .files_free = if (files > 0) files / 2 else 0,
        .fsid = .{ 1, 2 },
        .name_max = 255,
        .fragment_size = blksize,
        .flags = flags,
        .spare = .{ 0, 0, 0, 0 },
    };
}

test "classifyMagic and fromStatFs profile HPC parallel, local, and FUSE filesystems accurately" {
    // GPFS
    const gpfs = fromStatFs(fakeStatFs(Magic.gpfs, 1024 * 1024, 0, 1000), null);
    try testing.expectEqual(FsKind.gpfs, gpfs.kind);
    try testing.expectEqual(Locality.network_parallel, gpfs.locality);
    try testing.expect(gpfs.isShared());
    try testing.expect(gpfs.has_gpfs_virtual_nfs4_acl);
    try testing.expect(gpfs.prefer_deferred_sync);
    try testing.expect(gpfs.prefer_dont_sync_statx);
    try testing.expect(!gpfs.supports_rename_exchange_hint);
    try testing.expectEqual(@as(u16, 128), gpfs.uring_batch_depth);
    try testing.expectEqualStrings("shared", gpfs.workspaceClass());

    // Lustre
    const lustre = fromStatFs(fakeStatFs(Magic.lustre, 4 * 1024 * 1024, 0, 1000), null);
    try testing.expectEqual(FsKind.lustre, lustre.kind);
    try testing.expect(lustre.has_lustre_lov_xattr);
    try testing.expect(lustre.prefer_dont_sync_statx);
    try testing.expectEqual(@as(usize, 4 * 1024 * 1024), lustre.io_chunk_size);

    // Btrfs (dynamic inodes: files == 0, supports FICLONE + O_TMPFILE)
    const btrfs = fromStatFs(fakeStatFs(Magic.btrfs, 4096, 0, 0), null);
    try testing.expectEqual(FsKind.btrfs, btrfs.kind);
    try testing.expect(!btrfs.inodes_counted);
    try testing.expect(btrfs.supports_ficlone);
    try testing.expect(btrfs.supports_o_tmpfile);
    try testing.expect(!btrfs.isShared());
    try testing.expectEqualStrings("node-local", btrfs.workspaceClass());

    // tmpfs (no io_uring overhead, ST_NOEXEC honored)
    const tmpfs = fromStatFs(fakeStatFs(Magic.tmpfs, 4096, @intCast(ST.noexec | ST.nosuid), 100), null);
    try testing.expectEqual(FsKind.tmpfs, tmpfs.kind);
    try testing.expectEqual(@as(u16, 0), tmpfs.uring_batch_depth);
    try testing.expect(tmpfs.noexec);
    try testing.expect(tmpfs.nosuid);
    try testing.expect(tmpfs.isUnsafeWorkspace());

    // CVMFS via FUSE magic + mountinfo
    const cvmfs_m: mountinfo.Entry = .{
        .mount_id = 36,
        .root = "/",
        .target = "/cvmfs/software.eessi.io",
        .options = "ro,nosuid,nodev",
        .fstype = "fuse",
        .source = "cvmfs2",
    };
    const cvmfs = fromStatFs(fakeStatFs(Magic.fuse, 4096, @intCast(ST.rdonly), 100), cvmfs_m);
    try testing.expectEqual(FsKind.cvmfs, cvmfs.kind);
    try testing.expectEqual(Locality.content_addressed_ro, cvmfs.locality);
    try testing.expect(cvmfs.has_cvmfs_xattrs);
    try testing.expect(cvmfs.isUnsafeWorkspace());
    try testing.expect(!cvmfs.supports_posix_locks);
    try testing.expectEqualStrings("shared", cvmfs.workspaceClass());

    // GVFS via FUSE magic + mountinfo — MUST NOT be treated as node-local!
    const gvfs_m: mountinfo.Entry = .{
        .mount_id = 99,
        .root = "/",
        .target = "/run/user/1000/gvfs",
        .options = "rw,nosuid,nodev",
        .fstype = "fuse.gvfsd-fuse",
        .source = "gvfsd-fuse",
    };
    const gvfs = fromStatFs(fakeStatFs(Magic.fuse, 4096, 0, 0), gvfs_m);
    try testing.expectEqual(FsKind.gvfs, gvfs.kind);
    try testing.expectEqual(Locality.virtual_desktop_fuse, gvfs.locality);
    try testing.expect(gvfs.isUnsafeWorkspace());
    try testing.expect(!gvfs.supports_posix_locks);
    try testing.expect(!gvfs.supports_o_tmpfile);
    try testing.expect(!gvfs.supports_rename_exchange_hint);
    try testing.expectEqual(@as(u16, 0), gvfs.uring_batch_depth);
    try testing.expectEqualStrings("virtual", gvfs.workspaceClass());

    // Unresolved FUSE or unknown magic is not a writable node-local disk.
    const unresolved = fromStatFs(fakeStatFs(Magic.fuse, 4096, 0, 0), null);
    try testing.expectEqual(Locality.virtual_desktop_fuse, unresolved.locality);
    try testing.expect(unresolved.isUnsafeWorkspace());
    try testing.expect(!unresolved.canWriteExecutable());
    try testing.expect(!unresolved.supports_posix_locks);
    try testing.expectEqualStrings("virtual", unresolved.workspaceClass());
    const unknown = fromStatFs(fakeStatFs(0xdead, 4096, 0, 0), null);
    try testing.expect(unknown.isUnsafeWorkspace());
    try testing.expectEqualStrings("virtual", unknown.workspaceClass());
}

test "probeFd and probePath succeed on live scratch directory" {
    const gpa = testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsprofile-live");
    defer scratch.deinit();

    const p1 = try probeFd(gpa, scratch.fd);
    const p2 = try probePath(gpa, scratch.path);
    try testing.expectEqual(p1.magic, p2.magic);
    try testing.expectEqual(p1.kind, p2.kind);
    try testing.expect(p1.block_size >= 512);
    try testing.expect(p1.io_chunk_size >= 64 * 1024);
}

test "readCvmfsTelemetryFd reads real kernel user.* xattrs when set" {
    const gpa = testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "fsprofile-cvmfs-xattr");
    defer scratch.deinit();

    // Plain scratch dir has no CVMFS xattrs.
    try testing.expect((try readCvmfsTelemetryFd(gpa, scratch.fd)) == null);

    // Populate user.* xattrs matching cvmfs2's virtual attributes (skip if FS lacks user xattrs).
    const rc = linux.syscall5(
        .fsetxattr,
        @as(usize, @bitCast(@as(isize, scratch.fd))),
        @intFromPtr(@as([*:0]const u8, "user.revision")),
        @intFromPtr(@as([*]const u8, "34648")),
        "34648".len,
        0,
    );
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .OPNOTSUPP, .NOSYS, .PERM, .ACCES => return error.SkipZigTest,
        else => return error.TestUnexpectedResult,
    }
    const pairs = [_]struct { k: [:0]const u8, v: []const u8 }{
        .{ .k = "user.version", .v = "2.15.0" },
        .{ .k = "user.fqrn", .v = "software.eessi.io" },
        .{ .k = "user.proxy", .v = "http://squid.example:3128" },
        .{ .k = "user.host", .v = "http://stratum1.eessi.io/cvmfs/software.eessi.io" },
        .{ .k = "user.nioerr", .v = "0" },
        .{ .k = "user.expires", .v = "3" },
        .{ .k = "user.nclg", .v = "179" },
        .{ .k = "user.pid", .v = "4242" },
    };
    for (pairs) |kv| {
        const prc = linux.syscall5(
            .fsetxattr,
            @as(usize, @bitCast(@as(isize, scratch.fd))),
            @intFromPtr(kv.k.ptr),
            @intFromPtr(kv.v.ptr),
            kv.v.len,
            0,
        );
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(prc));
    }

    const tel = (try readCvmfsTelemetryFd(gpa, scratch.fd)).?;
    defer tel.deinit(gpa);
    try testing.expectEqual(@as(?u64, 34648), tel.revision);
    try testing.expectEqualStrings("2.15.0", tel.version.?);
    try testing.expectEqualStrings("software.eessi.io", tel.fqrn.?);
    try testing.expectEqualStrings("http://squid.example:3128", tel.proxy.?);
    try testing.expectEqual(@as(?u64, 0), tel.io_errors);
    try testing.expectEqual(@as(?i64, 3), tel.expires_min);
    try testing.expectEqual(@as(?u64, 179), tel.loaded_catalogs);
    try testing.expectEqual(@as(?u32, 4242), tel.pid);
}

test "parseLustreLov decodes v1 and v3 stripe headers and rejects invalid magic" {
    var v1 = std.mem.zeroes([32]u8);
    std.mem.writeInt(u32, v1[0..4], lov_user_magic_v1, .little);
    std.mem.writeInt(u32, v1[4..8], 1, .little); // LOV_PATTERN_RAID0
    std.mem.writeInt(u32, v1[24..28], 1024 * 1024, .little);
    std.mem.writeInt(u16, v1[28..30], 4, .little);
    std.mem.writeInt(u16, v1[30..32], 0xFFFF, .little);

    const parsed = parseLustreLov(&v1).?;
    try testing.expectEqual(@as(u32, 1), parsed.pattern);
    try testing.expectEqual(@as(u32, 1024 * 1024), parsed.stripe_size);
    try testing.expectEqual(@as(u16, 4), parsed.stripe_count);
    try testing.expectEqual(@as(u16, 0xFFFF), parsed.stripe_offset);
    try testing.expect(parsed.isStriped());

    v1[0] = 0xDE;
    try testing.expect(parseLustreLov(&v1) == null);
    try testing.expect(parseLustreLov(v1[0..16]) == null);
}

test "Profile and FsKind ergonomic predicates match filesystem semantics" {
    const gpfs = defaultsFor(.gpfs);
    try testing.expect(gpfs.kind.isParallelHpc());
    try testing.expect(!gpfs.kind.isVirtualFuse());
    try testing.expect(!gpfs.isNodeLocalDisk());
    try testing.expect((gpfs.statxFlags(false) & linux.AT.STATX_DONT_SYNC) != 0);
    try testing.expect((gpfs.statxFlags(false) & linux.AT.SYMLINK_NOFOLLOW) != 0);
    try testing.expect((gpfs.statxFlags(true) & linux.AT.SYMLINK_NOFOLLOW) == 0);

    const xfs = defaultsFor(.xfs);
    try testing.expect(xfs.isNodeLocalDisk());
    try testing.expect(xfs.canWriteExecutable());
    try testing.expect((xfs.statxFlags(false) & linux.AT.STATX_DONT_SYNC) == 0);
    try testing.expect((xfs.statxFlags(true) & linux.AT.NO_AUTOMOUNT) != 0);
    try testing.expect((gpfs.statxFlags(true) & linux.AT.NO_AUTOMOUNT) != 0);

    const gvfs = defaultsFor(.gvfs);
    try testing.expect(gvfs.kind.isVirtualFuse());
    try testing.expect(!gvfs.canWriteExecutable());

    const tel_ok: CvmfsTelemetry = .{ .io_errors = 0 };
    try testing.expect(!tel_ok.hasIoErrors());
    const tel_err: CvmfsTelemetry = .{ .io_errors = 3 };
    try testing.expect(tel_err.hasIoErrors());
}
