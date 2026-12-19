//! ELF32 and ELF64 inspection shared across stackhands tools: dynamic
//! linking headers (`PT_INTERP`, `DT_NEEDED`, `DT_RPATH`, `DT_RUNPATH`),
//! `.dynstr` offset references from `.dynamic` and `.dynsym` (used by
//! `relocate` to avoid corrupting tail-merged strings), static-binary
//! symbol/marker scans, and EESSI path helpers.
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const sys = @import("sys.zig");
const fsx = @import("fsx.zig");
const Allocator = std.mem.Allocator;

const pt_load = 1;
const pt_dynamic = 2;
const pt_interp = 3;

const dt_null = 0;
const dt_needed = 1;
const dt_strtab = 5;
const dt_strsz = 10;
const dt_soname = 14;
const dt_rpath = 15;
const dt_runpath = 29;
const dt_auxiliary = 0x7ffffffd;
const dt_filter = 0x7fffffff;

const sht_symtab = 2;
const sht_strtab = 3;
const sht_dynsym = 11;

/// Header fields beyond these sizes mean a damaged or hostile file.
const max_phnum = 4096;
const max_dynamic = 64 * 1024;
const max_strtab = 16 * 1024 * 1024;
const max_static_file = 64 * 1024 * 1024;
/// Most `.dynstr` offsets `parseFd` and `parseBytes` collect from the dynamic
/// symbol table. A file with more is `error.Damaged`.
pub const max_dynsym_refs = 1 << 21;
/// Most `.symtab` names `staticNotes` reads. A file with more is
/// `error.Damaged`.
pub const max_symbol_names = 1 << 21;
/// Most bytes of `.symtab` names `staticNotes` copies, all names together.
/// Symbols may share one long string, so the string table's size does not
/// bound it. A file with more is `error.Damaged`.
pub const max_symbol_name_bytes = 64 * 1024 * 1024;

/// What an ELF file says about its dynamic linking, plus its `.dynstr`
/// file span and every byte offset into `.dynstr` referenced by `.dynamic`
/// or `SHT_DYNSYM`.
pub const Elf = struct {
    bits: u8 = 64,
    endian: std.builtin.Endian = .little,
    kind: u16 = 0,
    machine: u16,
    interp: ?[]const u8 = null,
    needed: []const []const u8 = &.{},
    rpath: ?[]const u8 = null,
    runpath: ?[]const u8 = null,
    /// File offset of `.dynstr` when present.
    dynstr_file_offset: ?u64 = null,
    /// Byte length of `.dynstr` when present.
    dynstr_size: u64 = 0,
    /// Byte offsets within `.dynstr` referenced by `.dynamic` and `.dynsym`.
    dynstr_refs: []const u64 = &.{},

    /// True when `[file_begin, file_end)` lies inside `.dynstr` and another
    /// `.dynamic` or `.dynsym` entry points strictly inside `(file_begin, file_end)`
    /// (tail-merged string suffix sharing).
    pub fn dynstrRangeAliased(self: Elf, file_begin: usize, file_end: usize) bool {
        const base = self.dynstr_file_offset orelse return false;
        const limit = std.math.add(u64, base, self.dynstr_size) catch return true;
        const b: u64 = @intCast(file_begin);
        const e: u64 = @intCast(file_end);
        if (b < base or e > limit or b >= e) return false;
        const rel_begin = b - base;
        const rel_end = e - base;
        for (self.dynstr_refs) |off| {
            if (off > rel_begin and off < rel_end) return true;
        }
        return false;
    }

    /// True when `[file_begin, file_end)` lies within `.dynstr`.
    pub fn inDynstr(self: Elf, file_begin: usize, file_end: usize) bool {
        const base = self.dynstr_file_offset orelse return false;
        const limit = std.math.add(u64, base, self.dynstr_size) catch return false;
        const b: u64 = @intCast(file_begin);
        const e: u64 = @intCast(file_end);
        return b >= base and e <= limit and b < e;
    }
};

/// Why `parseFd` or `parseBytes` read nothing: `NotElf` for a file without
/// ELF magic or too short for an ELF header, `Unsupported` for an unknown
/// class or byte order, `Truncated` when the file ends before a referenced
/// header or table, and `Damaged` for out-of-bounds or overflowing offsets
/// and for a symbol table past `max_dynsym_refs`, `max_symbol_names` or
/// `max_symbol_name_bytes`.
pub const ParseError = error{ NotElf, Unsupported, Truncated, Damaged } || sys.Error || Allocator.Error;

const Phdr = struct { type: u32, offset: u64, vaddr: u64, filesz: u64 };

fn add(a: u64, b: u64) ParseError!u64 {
    return std.math.add(u64, a, b) catch error.Damaged;
}

fn mul(a: u64, b: u64) ParseError!u64 {
    return std.math.mul(u64, a, b) catch error.Damaged;
}

const Class = struct {
    bits: u8,
    endian: std.builtin.Endian,

    fn identify(eh: []const u8) ParseError!Class {
        if (eh.len < 16 or !std.mem.eql(u8, eh[0..4], "\x7fELF")) return error.NotElf;
        const bits: u8 = switch (eh[4]) {
            1 => 32,
            2 => 64,
            else => return error.Unsupported,
        };
        const endian: std.builtin.Endian = switch (eh[5]) {
            1 => .little,
            2 => .big,
            else => return error.Unsupported,
        };
        return .{ .bits = bits, .endian = endian };
    }

    fn word(self: Class) u64 {
        return if (self.bits == 64) 8 else 4;
    }
};

fn span(buf: []const u8, off: u64, len: u64) ParseError![]const u8 {
    const end = try add(off, len);
    if (end > buf.len) return error.Damaged;
    const at: usize = std.math.cast(usize, off) orelse return error.Damaged;
    const to: usize = std.math.cast(usize, end) orelse return error.Damaged;
    return buf[at..to];
}

fn readInt(comptime T: type, endian: std.builtin.Endian, buf: []const u8, off: u64) ParseError!T {
    const bytes = try span(buf, off, @sizeOf(T));
    return std.mem.readInt(T, bytes[0..@sizeOf(T)], endian);
}

fn readAddr(class: Class, buf: []const u8, off: u64) ParseError!u64 {
    if (class.bits == 64) return readInt(u64, class.endian, buf, off);
    return @as(u64, try readInt(u32, class.endian, buf, off));
}

const Reader = union(enum) {
    fd: sys.fd_t,
    bytes: []const u8,

    fn readExact(self: Reader, buf: []u8, off: u64) ParseError!void {
        switch (self) {
            .bytes => |src| {
                const end = try add(off, buf.len);
                if (end > src.len) return error.Truncated;
                const at: usize = std.math.cast(usize, off) orelse return error.Damaged;
                @memcpy(buf, src[at .. at + buf.len]);
            },
            .fd => |fd| {
                if (off > std.math.maxInt(i64)) return error.Damaged;
                var done: usize = 0;
                while (done < buf.len) {
                    const at = std.math.add(u64, off, done) catch return error.Damaged;
                    if (at > std.math.maxInt(i64)) return error.Damaged;
                    const rc = linux.pread(fd, buf[done..].ptr, buf.len - done, @intCast(at));
                    switch (linux.errno(rc)) {
                        .SUCCESS => {},
                        .INTR => continue,
                        else => return error.Damaged,
                    }
                    if (rc == 0) return error.Truncated;
                    done += rc;
                }
            },
        }
    }

    fn totalLen(self: Reader) ParseError!u64 {
        return switch (self) {
            .bytes => |src| src.len,
            .fd => |fd| (fsx.fstat(fd) catch return error.Damaged).size,
        };
    }
};

fn sectionTable(e_shnum: u16, section0_size: ?u64, shentsize: u64, shoff: u64, file_len: u64) ParseError!?u64 {
    const shnum: u64 = if (e_shnum != 0) e_shnum else (section0_size orelse return error.Damaged);
    if (shnum == 0) return null;
    const table_bytes = try mul(shnum, shentsize);
    if (table_bytes > max_static_file) return error.Damaged;
    const table_end = try add(shoff, table_bytes);
    if (table_end > file_len) {
        if (shoff != 0) return error.Truncated;
        return null;
    }
    return shnum;
}

/// Collect `st_name` offsets from the first `SHT_DYNSYM` section when its
/// linked string table is at `dynstr_off`. Non-fatal when section headers
/// are absent (stripped / sectionless binaries). A file has one dynamic
/// symbol table; later `SHT_DYNSYM` headers are not read, so the work is
/// one table however many headers name it. More than `max_dynsym_refs`
/// offsets is `error.Damaged`.
fn collectDynsymRefs(
    a: Allocator,
    reader: Reader,
    class: Class,
    eh: []const u8,
    dynstr_off: u64,
    dynstr_size: u64,
    refs: *std.ArrayList(u64),
) ParseError!void {
    const file_len = try reader.totalLen();
    const shoff = readAddr(class, eh, if (class.bits == 64) 40 else 32) catch return;
    const shentsize = readInt(u16, class.endian, eh, if (class.bits == 64) 58 else 46) catch return;
    const e_shnum = readInt(u16, class.endian, eh, if (class.bits == 64) 60 else 48) catch return;
    const sh_min: u64 = if (class.bits == 64) 64 else 40;
    if (shoff == 0 or shentsize < sh_min) return;

    const section0: ?u64 = if (e_shnum != 0) null else blk: {
        const size_at: u64 = if (class.bits == 64) 32 else 20;
        const at = add(shoff, size_at) catch return;
        const need: u64 = if (class.bits == 64) 8 else 4;
        const end = add(at, need) catch return;
        if (end > file_len) return;
        var tmp: [8]u8 = undefined;
        reader.readExact(tmp[0..@intCast(need)], at) catch return;
        break :blk if (class.bits == 64)
            std.mem.readInt(u64, tmp[0..8], class.endian)
        else
            @as(u64, std.mem.readInt(u32, tmp[0..4], class.endian));
    };
    const shnum = (try sectionTable(e_shnum, section0, shentsize, shoff, file_len)) orelse return;
    const hdr_len: usize = if (class.bits == 64) 64 else 40;
    const sym_min: u64 = if (class.bits == 64) 24 else 16;

    var i: u64 = 0;
    while (i < shnum) : (i += 1) {
        const off = add(shoff, mul(i, shentsize) catch return error.Damaged) catch return error.Damaged;
        var sh: [64]u8 = undefined;
        reader.readExact(sh[0..hdr_len], off) catch return error.Truncated;
        const kind = readInt(u32, class.endian, sh[0..hdr_len], 4) catch return error.Damaged;
        if (kind != sht_dynsym) continue;

        // The first SHT_DYNSYM header is the only one read. A header that
        // names a dynamic symbol table and then does not describe it is
        // damaged: a successful parse with a short `dynstr_refs` list would
        // hide a tail-merged string from relocation.
        const sym_off = readAddr(class, sh[0..hdr_len], if (class.bits == 64) 24 else 16) catch return error.Damaged;
        const sym_size = readAddr(class, sh[0..hdr_len], if (class.bits == 64) 32 else 20) catch return error.Damaged;
        const str_index = readInt(u32, class.endian, sh[0..hdr_len], if (class.bits == 64) 40 else 24) catch return error.Damaged;
        const ent_raw = readAddr(class, sh[0..hdr_len], if (class.bits == 64) 56 else 36) catch return error.Damaged;
        const entsize = if (ent_raw != 0) ent_raw else sym_min;
        if (entsize < sym_min or sym_size > max_static_file) return error.Damaged;
        if (@as(u64, str_index) >= shnum) return error.Damaged;
        {
            const soff = add(shoff, mul(str_index, shentsize) catch return error.Damaged) catch return error.Damaged;
            var strh: [64]u8 = undefined;
            reader.readExact(strh[0..hdr_len], soff) catch return error.Truncated;
            const linked_off = readAddr(class, strh[0..hdr_len], if (class.bits == 64) 24 else 16) catch return error.Damaged;
            if (linked_off != dynstr_off) return error.Damaged;
        }
        const sym_end = add(sym_off, sym_size) catch return error.Damaged;
        if (sym_end > file_len) return error.Truncated;
        const sym_n: usize = std.math.cast(usize, sym_size) orelse return error.Damaged;
        const sym = try a.alloc(u8, sym_n);
        defer a.free(sym);
        reader.readExact(sym, sym_off) catch return error.Truncated;

        return appendSymbolRefs(a, class, sym, entsize, sym_min, dynstr_size, max_dynsym_refs, refs);
    }
}

/// Append the `st_name` of each symbol in `sym` that points inside a string
/// table of `dynstr_size` bytes. More than `limit` of them is
/// `error.Damaged`.
fn appendSymbolRefs(
    a: Allocator,
    class: Class,
    sym: []const u8,
    entsize: u64,
    sym_min: u64,
    dynstr_size: u64,
    limit: usize,
    refs: *std.ArrayList(u64),
) ParseError!void {
    var taken: usize = 0;
    var pos: u64 = 0;
    while (pos < sym.len) {
        const ent_end = try add(pos, sym_min);
        if (ent_end > sym.len) return error.Damaged;
        const ent_at: usize = std.math.cast(usize, pos) orelse return error.Damaged;
        const name_off = try readInt(u32, class.endian, sym, ent_at);
        if (name_off != 0 and @as(u64, name_off) < dynstr_size) {
            if (taken >= limit) return error.Damaged;
            taken += 1;
            try refs.append(a, name_off);
        }
        pos = try add(pos, entsize);
        if (pos > sym.len) return error.Damaged;
    }
}

fn parseReader(a: Allocator, reader: Reader) ParseError!Elf {
    var eh: [64]u8 = undefined;
    reader.readExact(eh[0..16], 0) catch |e| return if (e == error.Truncated) error.NotElf else e;
    if (!std.mem.eql(u8, eh[0..4], "\x7fELF")) return error.NotElf;
    const class = try Class.identify(eh[0..16]);
    const ehsize: usize = if (class.bits == 64) 64 else 52;
    if (ehsize > 16) {
        try reader.readExact(eh[16..ehsize], 16);
    }
    var elf: Elf = .{
        .bits = class.bits,
        .endian = class.endian,
        .kind = try readInt(u16, class.endian, eh[0..ehsize], 16),
        .machine = try readInt(u16, class.endian, eh[0..ehsize], 18),
    };
    const phoff = try readAddr(class, eh[0..ehsize], if (class.bits == 64) 32 else 28);
    const phentsize = try readInt(u16, class.endian, eh[0..ehsize], if (class.bits == 64) 54 else 42);
    const phnum = try readInt(u16, class.endian, eh[0..ehsize], if (class.bits == 64) 56 else 44);
    const ph_min: u16 = if (class.bits == 64) 56 else 32;
    if (phnum == 0) return elf;
    if (phentsize < ph_min or phnum > max_phnum) return error.Damaged;

    var phdrs: std.ArrayList(Phdr) = .empty;
    defer phdrs.deinit(a);
    var ph: [56]u8 = undefined;
    const ph_read: usize = ph_min;
    for (0..phnum) |i| {
        const off = try add(phoff, try mul(@as(u64, @intCast(i)), phentsize));
        try reader.readExact(ph[0..ph_read], off);
        const ph_off: u64 = if (class.bits == 64) 8 else 4;
        const ph_vaddr: u64 = if (class.bits == 64) 16 else 8;
        const ph_filesz: u64 = if (class.bits == 64) 32 else 16;
        try phdrs.append(a, .{
            .type = try readInt(u32, class.endian, ph[0..ph_read], 0),
            .offset = try readAddr(class, ph[0..ph_read], ph_off),
            .vaddr = try readAddr(class, ph[0..ph_read], ph_vaddr),
            .filesz = try readAddr(class, ph[0..ph_read], ph_filesz),
        });
    }
    var dyn: ?Phdr = null;
    for (phdrs.items) |p| switch (p.type) {
        pt_interp => {
            if (p.filesz == 0 or p.filesz > 4096) return error.Damaged;
            const n: usize = std.math.cast(usize, p.filesz) orelse return error.Damaged;
            const buf = try a.alloc(u8, n);
            errdefer a.free(buf);
            try reader.readExact(buf, p.offset);
            const interp = std.mem.sliceTo(buf, 0);
            if (interp.len == buf.len) return error.Damaged;
            elf.interp = interp;
        },
        pt_dynamic => dyn = p,
        else => {},
    };
    const d = dyn orelse return elf;
    if (d.filesz > max_dynamic) return error.Damaged;
    const raw_len: usize = std.math.cast(usize, d.filesz) orelse return error.Damaged;
    const raw = try a.alloc(u8, raw_len);
    defer a.free(raw);
    try reader.readExact(raw, d.offset);

    var strtab_vaddr: ?u64 = null;
    var strsz: u64 = 0;
    var needed_offs: std.ArrayList(u64) = .empty;
    defer needed_offs.deinit(a);
    var dynstr_refs: std.ArrayList(u64) = .empty;
    errdefer dynstr_refs.deinit(a);
    var rpath_off: ?u64 = null;
    var runpath_off: ?u64 = null;
    const step = class.word() * 2;
    var i: u64 = 0;
    while (true) {
        const next = add(i, step) catch return error.Damaged;
        if (next > @as(u64, raw.len)) break;
        const tag = try readAddr(class, raw, i);
        const val = try readAddr(class, raw, try add(i, class.word()));
        i = next;
        switch (tag) {
            dt_null => break,
            dt_needed => {
                try needed_offs.append(a, val);
                try dynstr_refs.append(a, val);
            },
            dt_strtab => strtab_vaddr = val,
            dt_strsz => strsz = val,
            dt_rpath => {
                rpath_off = val;
                try dynstr_refs.append(a, val);
            },
            dt_runpath => {
                runpath_off = val;
                try dynstr_refs.append(a, val);
            },
            dt_soname, dt_auxiliary, dt_filter => try dynstr_refs.append(a, val),
            else => {},
        }
    }
    const sv = strtab_vaddr orelse return elf;
    if (strsz == 0 or strsz > max_strtab) return error.Damaged;
    const str_end = try add(sv, strsz);
    const file_off = for (phdrs.items) |p| {
        const load_end = std.math.add(u64, p.vaddr, p.filesz) catch continue;
        if (p.type == pt_load and sv >= p.vaddr and str_end <= load_end) {
            break try add(p.offset, sv - p.vaddr);
        }
    } else return error.Damaged;
    const str_len: usize = std.math.cast(usize, strsz) orelse return error.Damaged;
    const strtab = try a.alloc(u8, str_len);
    defer a.free(strtab);
    try reader.readExact(strtab, file_off);

    const readStr = struct {
        fn at(al: Allocator, t: []const u8, off: u64) ParseError![]const u8 {
            if (off >= @as(u64, t.len)) return error.Damaged;
            const start: usize = @intCast(off);
            const s = std.mem.sliceTo(t[start..], 0);
            if (s.len == t.len - start) return error.Damaged;
            return al.dupe(u8, s);
        }
    }.at;

    var needed: std.ArrayList([]const u8) = .empty;
    errdefer needed.deinit(a);
    for (needed_offs.items) |o| try needed.append(a, try readStr(a, strtab, o));
    elf.needed = try needed.toOwnedSlice(a);
    if (rpath_off) |o| elf.rpath = try readStr(a, strtab, o);
    if (runpath_off) |o| elf.runpath = try readStr(a, strtab, o);
    elf.dynstr_file_offset = file_off;
    elf.dynstr_size = strsz;

    try collectDynsymRefs(a, reader, class, eh[0..ehsize], file_off, strsz, &dynstr_refs);
    elf.dynstr_refs = try dynstr_refs.toOwnedSlice(a);
    return elf;
}

/// Parse an ELF executable or shared object
/// from an open file descriptor.
/// Every returned string and slice is allocated from `a`.
/// Free the fields together, by dropping an arena.
/// `interp` cannot be freed on its own, since it is always shorter than
/// its buffer.
/// It ends at the first NUL, and a NUL can sit anywhere inside p_filesz.
/// A PT_INTERP of /lib/ld.so\0EXTRA is 16 bytes and returns a 10 byte
/// slice from a 16 byte buffer.
/// Freeing that slice is illegal behavior, and DebugAllocator panics.
/// Passing an arena covers every path, failed or successful.
/// A failed parse leaves what it allocated in `a`.
/// A successful parse whose `.dynamic` names a string, such as a
/// DT_NEEDED, and has no DT_STRTAB leaves its list of string offsets in
/// `a`, where the returned `Elf` does not reach it.
pub fn parseFd(a: Allocator, fd: sys.fd_t) ParseError!Elf {
    return parseReader(a, .{ .fd = fd });
}

/// Parse an ELF executable or shared object from an in-memory buffer.
/// Every returned string and slice is allocated from `a`.
/// Free the fields together, by dropping an arena.
/// `interp` cannot be freed on its own, since it is always shorter than
/// its buffer.
/// It ends at the first NUL, and a NUL can sit anywhere inside p_filesz.
/// A PT_INTERP of /lib/ld.so\0EXTRA is 16 bytes and returns a 10 byte
/// slice from a 16 byte buffer.
/// Freeing that slice is illegal behavior, and DebugAllocator panics.
/// Passing an arena covers every path, failed or successful.
/// A failed parse leaves what it allocated in `a`.
/// A successful parse whose `.dynamic` names a string, such as a
/// DT_NEEDED, and has no DT_STRTAB leaves its list of string offsets in
/// `a`, where the returned `Elf` does not reach it.
pub fn parseBytes(a: Allocator, data: []const u8) ParseError!Elf {
    return parseReader(a, .{ .bytes = data });
}

/// The ELF machine of this build, which is the node's.
pub fn hostMachine() u16 {
    return switch (builtin.cpu.arch) {
        .x86 => 3,
        .powerpc64le => 21,
        .arm => 40,
        .x86_64 => 62,
        .aarch64 => 183,
        .riscv64 => 243,
        else => 0,
    };
}

/// The name printed for ELF machine `m`.
pub fn machineName(m: u16) []const u8 {
    return switch (m) {
        62 => "x86_64",
        183 => "aarch64",
        243 => "riscv64",
        21 => "ppc64le",
        3 => "i386",
        40 => "arm",
        else => "another architecture",
    };
}

/// Default dynamic loader relative path for a shared object without `PT_INTERP`.
pub fn defaultLoader(machine: u16) ?[]const u8 {
    return switch (machine) {
        3 => "lib/ld-linux.so.2",
        21 => "lib64/ld64.so.2",
        40 => "lib/ld-linux-armhf.so.3",
        62 => "lib64/ld-linux-x86-64.so.2",
        183 => "lib/ld-linux-aarch64.so.1",
        243 => "lib/ld-linux-riscv64-lp64d.so.1",
        else => null,
    };
}

/// The loader's root directory from `PT_INTERP` (`dirname(dirname(interp))`),
/// or `"/"` when the interpreter path has fewer than two parent directories.
pub fn loaderRoot(interp: []const u8) []const u8 {
    const libdir = std.fs.path.dirname(interp) orelse return "/";
    return std.fs.path.dirname(libdir) orelse "/";
}

fn isOriginWordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// `dir` with `$ORIGIN` and `${ORIGIN}` replaced by `origin`.
pub fn expandOrigin(a: Allocator, dir: []const u8, origin: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var i: usize = 0;
    while (i < dir.len) {
        if (std.mem.startsWith(u8, dir[i..], "${ORIGIN}")) {
            try out.appendSlice(a, origin);
            i += "${ORIGIN}".len;
        } else if (std.mem.startsWith(u8, dir[i..], "$ORIGIN") and
            (i + "$ORIGIN".len == dir.len or !isOriginWordChar(dir[i + "$ORIGIN".len])))
        {
            try out.appendSlice(a, origin);
            i += "$ORIGIN".len;
        } else {
            try out.append(a, dir[i]);
            i += 1;
        }
    }
    return out.toOwnedSlice(a);
}

/// The CPU target of an EESSI software tree a path lies in: the parts
/// after `/software/linux/` up to `software`, `modules`, or `accel`.
pub fn targetOf(path: []const u8) ?[]const u8 {
    const key = "/software/linux/";
    const at = std.mem.indexOf(u8, path, key) orelse return null;
    const rest = path[at + key.len ..];
    var end: usize = 0;
    var it = std.mem.splitScalar(u8, rest, '/');
    var parts: usize = 0;
    while (it.next()) |part| {
        if (std.mem.eql(u8, part, "software") or std.mem.eql(u8, part, "modules") or std.mem.eql(u8, part, "accel")) break;
        if (part.len == 0) return null;
        end += part.len + @intFromBool(parts > 0);
        parts += 1;
        if (parts > 3) return null;
    } else return null;
    if (parts < 2) return null;
    return rest[0..end];
}

/// A host directory the EESSI compatibility layer replaces.
pub fn isHostPath(path: []const u8) bool {
    if (path.len == 0 or path[0] != '/') return false;
    var buf: [4096]u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".")) continue;
        if (std.mem.eql(u8, part, "..")) {
            if (n == 0) return false;
            while (n > 0 and buf[n - 1] != '/') n -= 1;
            if (n > 0) n -= 1;
            continue;
        }
        if (n + 1 + part.len > buf.len) return false;
        buf[n] = '/';
        @memcpy(buf[n + 1 ..][0..part.len], part);
        n += 1 + part.len;
    }
    if (n < 2) return false;
    const body = buf[1..n];
    const slash = std.mem.indexOfScalar(u8, body, '/') orelse body.len;
    const first = body[0..slash];
    return std.mem.eql(u8, first, "lib") or std.mem.eql(u8, first, "lib64") or std.mem.eql(u8, first, "usr");
}

/// One ld.so.conf file: directories go to `dirs` and `include` globs to `includes`.
pub fn parseLdSoConf(a: Allocator, text: []const u8, dirs: *std.ArrayList([]const u8), includes: *std.ArrayList([]const u8)) Allocator.Error!void {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len], " \t\r");
        if (line.len == 0) continue;
        if (std.mem.startsWith(u8, line, "include") and line.len > 7 and (line[7] == ' ' or line[7] == '\t')) {
            var pats = std.mem.tokenizeAny(u8, line[7..], " \t");
            while (pats.next()) |pat| try includes.append(a, pat);
        } else if (line[0] == '/') {
            try dirs.append(a, line);
        }
    }
}

/// Symbols a static glibc still resolves through the compatibility prefix.
pub const watched_symbols = [_][]const u8{
    "getaddrinfo", "gethostbyname", "getpwnam",  "getpwuid", "getgrnam",
    "iconv_open",  "setlocale",     "newlocale", "dlopen",
};

/// Path fragments libc bakes in for those lookups.
pub const baked_markers = [_][]const u8{ "nsswitch.conf", "gconv-modules", "locale-archive" };

/// What a static check can say about one ELF file besides its program headers.
pub const StaticNotes = struct {
    symtab: bool = false,
    symbols: []const []const u8 = &.{},
    markers: []const []const u8 = &.{},
    cvmfs_count: usize = 0,
    cvmfs_first: []const []const u8 = &.{},
};

fn pathChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '/' or c == '.' or c == '_' or c == '-' or c == '+';
}

fn preadSome(fd: sys.fd_t, buf: []u8, off: u64) ParseError!usize {
    var done: usize = 0;
    while (done < buf.len) {
        const at = std.math.add(u64, off, done) catch return error.Damaged;
        if (at > std.math.maxInt(i64)) return error.Damaged;
        const rc = linux.pread(fd, buf[done..].ptr, buf.len - done, @intCast(at));
        switch (linux.errno(rc)) {
            .SUCCESS => {},
            .INTR => continue,
            else => return error.Damaged,
        }
        if (rc == 0) return done;
        done += rc;
    }
    return done;
}

const string_overlap = 128;
const string_chunk = 1 << 16;

fn absorbStrings(
    a: Allocator,
    count: *usize,
    markers: *std.ArrayList([]const u8),
    samples: *std.ArrayList([]const u8),
    buf: []const u8,
    limit: usize,
) ParseError!void {
    const end = @min(limit, buf.len);
    var at: usize = 0;
    while (std.mem.indexOfPos(u8, buf, at, "/cvmfs")) |i| {
        if (i >= end) break;
        count.* += 1;
        var stop = i;
        while (stop < buf.len and stop - i < 80 and pathChar(buf[stop])) stop += 1;
        const sample = buf[i..stop];
        var seen = false;
        for (samples.items) |old| if (std.mem.eql(u8, old, sample)) {
            seen = true;
            break;
        };
        if (!seen and samples.items.len < 3) try samples.append(a, try a.dupe(u8, sample));
        at = i + "/cvmfs".len;
    }
    for (baked_markers) |mark| {
        var got = false;
        for (markers.items) |old| if (std.mem.eql(u8, old, mark)) {
            got = true;
            break;
        };
        if (got) continue;
        if (std.mem.indexOf(u8, buf, mark)) |i| {
            if (i < end) try markers.append(a, mark);
        }
    }
}

fn watchedSymbols(a: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    var symbols: std.ArrayList([]const u8) = .empty;
    errdefer symbols.deinit(a);
    for (list) |name| {
        const bare = if (std.mem.indexOfScalar(u8, name, '@')) |cut| name[0..cut] else name;
        for (watched_symbols) |want| if (std.mem.eql(u8, bare, want)) {
            var got = false;
            for (symbols.items) |old| if (std.mem.eql(u8, old, want)) {
                got = true;
                break;
            };
            if (!got) try symbols.append(a, want);
        };
    }
    return try symbols.toOwnedSlice(a);
}

fn readSection(fd: sys.fd_t, buf: []u8, off: u64) ParseError!void {
    const reader: Reader = .{ .fd = fd };
    reader.readExact(buf, off) catch |e| return if (e == error.Truncated) error.Damaged else e;
}

/// The names of the symbols in `sym`, each a copy. At most
/// `max_symbol_names` names and `max_symbol_name_bytes` bytes of them are
/// copied; a table past either is `error.Damaged`.
fn symbolNames(a: Allocator, class: Class, sym: []const u8, strtab: []const u8, entsize: u64, sym_min: u64) ParseError![]const []const u8 {
    return symbolNamesWithin(a, class, sym, strtab, entsize, sym_min, max_symbol_names, max_symbol_name_bytes);
}

fn symbolNamesWithin(a: Allocator, class: Class, sym: []const u8, strtab: []const u8, entsize: u64, sym_min: u64, max_names: usize, max_bytes: u64) ParseError![]const []const u8 {
    var names: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (names.items) |n| a.free(n);
        names.deinit(a);
    }
    var copied: u64 = 0;
    var pos: u64 = 0;
    while (true) {
        const ent_end = add(pos, sym_min) catch return error.Damaged;
        if (ent_end > sym.len) break;
        const ent_at: usize = std.math.cast(usize, pos) orelse return error.Damaged;
        const name_off = try readInt(u32, class.endian, sym, ent_at);
        if (@as(u64, name_off) >= @as(u64, strtab.len)) return error.Damaged;
        const name = std.mem.sliceTo(strtab[name_off..], 0);
        if (name.len != 0) {
            if (name.len == strtab.len - name_off) return error.Damaged;
            if (names.items.len >= max_names) return error.Damaged;
            copied += name.len;
            if (copied > max_bytes) return error.Damaged;
            try names.append(a, try a.dupe(u8, name));
        }
        pos = add(pos, entsize) catch return error.Damaged;
    }
    return try names.toOwnedSlice(a);
}

fn symtabNamesFd(a: Allocator, fd: sys.fd_t) ParseError!?[]const []const u8 {
    const file_len = (fsx.fstat(fd) catch return error.Damaged).size;
    const reader: Reader = .{ .fd = fd };
    var eh: [64]u8 = undefined;
    reader.readExact(eh[0..16], 0) catch |e| return if (e == error.Truncated) null else e;
    if (!std.mem.eql(u8, eh[0..4], "\x7fELF")) return null;
    const class = Class.identify(eh[0..16]) catch return null;
    const ehsize: usize = if (class.bits == 64) 64 else 52;
    if (ehsize > 16) reader.readExact(eh[16..ehsize], 16) catch |e| return if (e == error.Truncated) null else e;
    const hdr = eh[0..ehsize];
    const shoff = try readAddr(class, hdr, if (class.bits == 64) 40 else 32);
    const shentsize = try readInt(u16, class.endian, hdr, if (class.bits == 64) 58 else 46);
    const e_shnum = try readInt(u16, class.endian, hdr, if (class.bits == 64) 60 else 48);
    const sh_min: u64 = if (class.bits == 64) 64 else 40;
    if (shoff == 0 or shentsize < sh_min) return null;
    const section0: ?u64 = if (e_shnum != 0) null else blk: {
        const size_at: u64 = if (class.bits == 64) 32 else 20;
        const at = add(shoff, size_at) catch return error.Damaged;
        const need: u64 = if (class.bits == 64) 8 else 4;
        const end = add(at, need) catch return error.Damaged;
        if (end > file_len) return error.Damaged;
        var tmp: [8]u8 = undefined;
        try readSection(fd, tmp[0..@intCast(need)], at);
        break :blk if (class.bits == 64)
            std.mem.readInt(u64, tmp[0..8], class.endian)
        else
            @as(u64, std.mem.readInt(u32, tmp[0..4], class.endian));
    };
    const shnum = (try sectionTable(e_shnum, section0, shentsize, shoff, file_len)) orelse return null;
    const hdr_len: usize = if (class.bits == 64) 64 else 40;
    var sym_off: u64 = 0;
    var sym_size: u64 = 0;
    const sym_min: u64 = if (class.bits == 64) 24 else 16;
    var sym_entsize: u64 = sym_min;
    var str_index: u32 = 0;
    var found = false;
    var i: u64 = 0;
    while (i < shnum) : (i += 1) {
        const off = try add(shoff, try mul(i, shentsize));
        var sh: [64]u8 = undefined;
        try readSection(fd, sh[0..hdr_len], off);
        const kind = try readInt(u32, class.endian, sh[0..hdr_len], 4);
        if (kind != sht_symtab) continue;
        sym_off = try readAddr(class, sh[0..hdr_len], if (class.bits == 64) 24 else 16);
        sym_size = try readAddr(class, sh[0..hdr_len], if (class.bits == 64) 32 else 20);
        str_index = try readInt(u32, class.endian, sh[0..hdr_len], if (class.bits == 64) 40 else 24);
        const ent = try readAddr(class, sh[0..hdr_len], if (class.bits == 64) 56 else 36);
        if (ent != 0) sym_entsize = ent;
        found = true;
        break;
    }
    if (!found) return null;
    if (@as(u64, str_index) >= shnum) return error.Damaged;
    const soff = try add(shoff, try mul(str_index, shentsize));
    var strh: [64]u8 = undefined;
    try readSection(fd, strh[0..hdr_len], soff);
    const str_off = try readAddr(class, strh[0..hdr_len], if (class.bits == 64) 24 else 16);
    const str_size = try readAddr(class, strh[0..hdr_len], if (class.bits == 64) 32 else 20);
    const str_end = add(str_off, str_size) catch return error.Damaged;
    const sym_end = add(sym_off, sym_size) catch return error.Damaged;
    if (str_end > file_len or sym_end > file_len) return error.Damaged;
    if (sym_entsize < sym_min) return error.Damaged;
    if (str_size > max_static_file or sym_size > max_static_file) return error.Damaged;
    const str_n: usize = std.math.cast(usize, str_size) orelse return error.Damaged;
    const sym_n: usize = std.math.cast(usize, sym_size) orelse return error.Damaged;
    const strtab = try a.alloc(u8, str_n);
    defer a.free(strtab);
    const sym = try a.alloc(u8, sym_n);
    defer a.free(sym);
    try readSection(fd, strtab, str_off);
    try readSection(fd, sym, sym_off);
    return try symbolNames(a, class, sym, strtab, sym_entsize, sym_min);
}

/// Read `/cvmfs` strings, baked markers, and watched `.symtab` symbols from `fd`.
pub fn staticNotes(a: Allocator, fd: sys.fd_t) ParseError!StaticNotes {
    const st = fsx.fstat(fd) catch return error.Damaged;
    if (!st.isReg() or st.size > max_static_file) return error.Damaged;
    var count: usize = 0;
    var markers: std.ArrayList([]const u8) = .empty;
    errdefer markers.deinit(a);
    var samples: std.ArrayList([]const u8) = .empty;
    errdefer {
        for (samples.items) |s| a.free(s);
        samples.deinit(a);
    }
    var carry: [string_overlap]u8 = undefined;
    var carry_len: usize = 0;
    var off: u64 = 0;
    var window: [string_chunk + string_overlap]u8 = undefined;
    while (off < st.size) {
        if (carry_len > 0) @memcpy(window[0..carry_len], carry[0..carry_len]);
        const remain = st.size - off;
        const want: usize = @intCast(@min(remain, string_chunk));
        const got = try preadSome(fd, window[carry_len..][0..want], off);
        if (got < want) return error.Truncated;
        const n = carry_len + got;
        const last = off + got >= st.size;
        const record_end: usize = if (last) n else n - string_overlap;
        if (n > 0) try absorbStrings(a, &count, &markers, &samples, window[0..n], record_end);
        if (last) break;
        const tail = n - string_overlap;
        @memcpy(carry[0..string_overlap], window[tail..][0..string_overlap]);
        carry_len = string_overlap;
        off = std.math.add(u64, off, got) catch return error.Damaged;
    }
    var notes: StaticNotes = .{
        .cvmfs_count = count,
        .markers = try markers.toOwnedSlice(a),
        .cvmfs_first = try samples.toOwnedSlice(a),
    };
    errdefer {
        a.free(notes.symbols);
        a.free(notes.markers);
        for (notes.cvmfs_first) |s| a.free(s);
        a.free(notes.cvmfs_first);
    }
    const list = (try symtabNamesFd(a, fd)) orelse return notes;
    defer {
        for (list) |n| a.free(n);
        a.free(list);
    }
    notes.symbols = try watchedSymbols(a, list);
    notes.symtab = true;
    return notes;
}

test "parseFd reads this test binary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const fd = try sys.openat(fsx.cwd, "/proc/self/exe", .{}, 0);
    defer sys.close(fd);
    const e = try parseFd(arena.allocator(), fd);
    try std.testing.expectEqual(hostMachine(), e.machine);
}

test "parseBytes detects tail-merged dynstr suffix aliasing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Synthetic ELF64 with PT_LOAD + PT_DYNAMIC + tail-merged .dynstr:
    // .dynstr at file offset 256:
    //   [0] = '\0'
    //   [1..32] = "/home/alice/eessi/lib/libfoo.so\0" (DT_RPATH at 1, DT_NEEDED at 23 -> "libfoo.so")
    const dynstr = "\x00/home/alice/eessi/lib/libfoo.so\x00";
    var buf = std.mem.zeroes([512]u8);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 2; // 64-bit
    buf[5] = 1; // little-endian
    std.mem.writeInt(u16, buf[16..18], 3, .little); // ET_DYN
    std.mem.writeInt(u16, buf[18..20], 62, .little); // x86_64
    std.mem.writeInt(u64, buf[32..40], 64, .little); // phoff
    std.mem.writeInt(u16, buf[54..56], 56, .little); // phentsize
    std.mem.writeInt(u16, buf[56..58], 2, .little); // phnum

    // PHDR 0: PT_LOAD covering [0, 512) at vaddr 0
    std.mem.writeInt(u32, buf[64..68], pt_load, .little);
    std.mem.writeInt(u64, buf[64 + 8 ..][0..8], 0, .little);
    std.mem.writeInt(u64, buf[64 + 16 ..][0..8], 0, .little);
    std.mem.writeInt(u64, buf[64 + 32 ..][0..8], 512, .little);

    // PHDR 1: PT_DYNAMIC at 176, filesz 80 (5 entries * 16)
    std.mem.writeInt(u32, buf[120..124], pt_dynamic, .little);
    std.mem.writeInt(u64, buf[120 + 8 ..][0..8], 176, .little);
    std.mem.writeInt(u64, buf[120 + 32 ..][0..8], 80, .little);

    // Dynamic entries
    std.mem.writeInt(u64, buf[176..184], dt_strtab, .little);
    std.mem.writeInt(u64, buf[184..192], 256, .little);
    std.mem.writeInt(u64, buf[192..200], dt_strsz, .little);
    std.mem.writeInt(u64, buf[200..208], dynstr.len, .little);
    std.mem.writeInt(u64, buf[208..216], dt_rpath, .little);
    std.mem.writeInt(u64, buf[216..224], 1, .little);
    std.mem.writeInt(u64, buf[224..232], dt_needed, .little);
    std.mem.writeInt(u64, buf[232..240], 23, .little); // points to "libfoo.so" inside RPATH!
    std.mem.writeInt(u64, buf[240..248], dt_null, .little);
    @memcpy(buf[256 .. 256 + dynstr.len], dynstr);

    const e = try parseBytes(a, &buf);
    try std.testing.expectEqualStrings("/home/alice/eessi/lib/libfoo.so", e.rpath.?);
    try std.testing.expectEqual(@as(usize, 1), e.needed.len);
    try std.testing.expectEqualStrings("libfoo.so", e.needed[0]);
    try std.testing.expect(e.dynstrRangeAliased(257, 257 + 31));
    // Non-overlapping span outside the aliased tail is not aliased
    try std.testing.expect(!e.dynstrRangeAliased(257 + 22, 257 + 31));
}

test "parseBytes reads the first SHT_DYNSYM section and no later one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // The file of the tail-merge test, with a section table at 448: a
    // string table header for .dynstr and two SHT_DYNSYM headers.
    const dynstr = "\x00/home/alice/eessi/lib/libfoo.so\x00";
    var buf = std.mem.zeroes([1024]u8);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 2;
    buf[5] = 1;
    std.mem.writeInt(u16, buf[16..18], 3, .little);
    std.mem.writeInt(u16, buf[18..20], 62, .little);
    std.mem.writeInt(u64, buf[32..40], 64, .little); // phoff
    std.mem.writeInt(u64, buf[40..48], 448, .little); // shoff
    std.mem.writeInt(u16, buf[54..56], 56, .little); // phentsize
    std.mem.writeInt(u16, buf[56..58], 2, .little); // phnum
    std.mem.writeInt(u16, buf[58..60], 64, .little); // shentsize
    std.mem.writeInt(u16, buf[60..62], 3, .little); // shnum

    std.mem.writeInt(u32, buf[64..68], pt_load, .little);
    std.mem.writeInt(u64, buf[64 + 32 ..][0..8], 512, .little);
    std.mem.writeInt(u32, buf[120..124], pt_dynamic, .little);
    std.mem.writeInt(u64, buf[120 + 8 ..][0..8], 176, .little);
    std.mem.writeInt(u64, buf[120 + 32 ..][0..8], 48, .little);

    std.mem.writeInt(u64, buf[176..184], dt_strtab, .little);
    std.mem.writeInt(u64, buf[184..192], 256, .little);
    std.mem.writeInt(u64, buf[192..200], dt_strsz, .little);
    std.mem.writeInt(u64, buf[200..208], dynstr.len, .little);
    std.mem.writeInt(u64, buf[208..216], dt_null, .little);
    @memcpy(buf[256 .. 256 + dynstr.len], dynstr);

    // First table at 320: two symbols, names at 1 and 23. Second table at
    // 368: one symbol, name at 5.
    std.mem.writeInt(u32, buf[320..324], 1, .little);
    std.mem.writeInt(u32, buf[344..348], 23, .little);
    std.mem.writeInt(u32, buf[368..372], 5, .little);

    const Header = struct { kind: u32, offset: u64, size: u64, entsize: u64 };
    const headers = [_]Header{
        .{ .kind = sht_strtab, .offset = 256, .size = dynstr.len, .entsize = 0 },
        .{ .kind = sht_dynsym, .offset = 320, .size = 48, .entsize = 24 },
        .{ .kind = sht_dynsym, .offset = 368, .size = 24, .entsize = 24 },
    };
    for (headers, 0..) |h, i| {
        const at = 448 + 64 * i;
        std.mem.writeInt(u32, buf[at + 4 ..][0..4], h.kind, .little);
        std.mem.writeInt(u64, buf[at + 24 ..][0..8], h.offset, .little);
        std.mem.writeInt(u64, buf[at + 32 ..][0..8], h.size, .little);
        // sh_link stays 0: the string table header.
        std.mem.writeInt(u64, buf[at + 56 ..][0..8], h.entsize, .little);
    }

    const e = try parseBytes(a, &buf);
    try std.testing.expectEqualSlices(u64, &.{ 1, 23 }, e.dynstr_refs);
}

test "appendSymbolRefs and symbolNamesWithin stop at their caps" {
    const gpa = std.testing.allocator;
    const class: Class = .{ .bits = 64, .endian = .little };
    // Four ELF64 symbols whose names all start at offset 1 of the table.
    var sym = std.mem.zeroes([4 * 24]u8);
    for (0..4) |i| std.mem.writeInt(u32, sym[i * 24 ..][0..4], 1, .little);
    const strtab = "\x00shared\x00";

    var refs: std.ArrayList(u64) = .empty;
    defer refs.deinit(gpa);
    try appendSymbolRefs(gpa, class, &sym, 24, 24, strtab.len, 4, &refs);
    try std.testing.expectEqual(@as(usize, 4), refs.items.len);
    refs.clearRetainingCapacity();
    try std.testing.expectError(error.Damaged, appendSymbolRefs(gpa, class, &sym, 24, 24, strtab.len, 3, &refs));

    const names = try symbolNamesWithin(gpa, class, &sym, strtab, 24, 24, 4, 4 * 6);
    defer {
        for (names) |n| gpa.free(n);
        gpa.free(names);
    }
    try std.testing.expectEqual(@as(usize, 4), names.len);
    try std.testing.expectEqualStrings("shared", names[3]);
    // One name too many, then one byte too many.
    try std.testing.expectError(error.Damaged, symbolNamesWithin(gpa, class, &sym, strtab, 24, 24, 3, 4 * 6));
    try std.testing.expectError(error.Damaged, symbolNamesWithin(gpa, class, &sym, strtab, 24, 24, 4, 4 * 6 - 1));
}

test "isHostPath normalizes dot segments" {
    try std.testing.expect(isHostPath("/usr/lib/libc.so.6"));
    try std.testing.expect(isHostPath("/lib64/ld-linux.so"));
    try std.testing.expect(isHostPath("/tmp/../usr/lib/libc.so.6"));
    try std.testing.expect(!isHostPath("/usr/../../etc/passwd"));
    try std.testing.expect(!isHostPath("/opt/lib/libc.so.6"));
    try std.testing.expect(!isHostPath("usr/lib/libc.so.6"));
}

test "staticNotes rejects a non-regular descriptor" {
    const fd = try sys.openat(fsx.cwd, "/dev/null", .{}, 0);
    defer sys.close(fd);
    try std.testing.expectError(error.Damaged, staticNotes(std.testing.allocator, fd));
}

test "fuzz elf parseBytes" {
    try std.testing.fuzz({}, struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [1024]u8 = undefined;
            const n = smith.slice(&buf);
            var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena_state.deinit();
            _ = parseBytes(arena_state.allocator(), buf[0..n]) catch {};
        }
    }.run, .{});
}
