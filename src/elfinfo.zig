//! A reader for ELF files held in memory: ELF32 and ELF64, little and big
//! endian, decided from `e_ident`. The input is a byte slice. `mapFile`
//! gives a caller one from an open descriptor.
//!
//! Every read goes through `Image.read`, which checks the bounds and applies
//! the byte order of the file; no file bytes are cast to a struct. Every
//! offset plus size is computed with overflow-checked arithmetic. Every
//! count is capped by a named constant (`max_program_headers`,
//! `max_dynamic_entries`, `max_symbols`, `max_version_entries`,
//! `max_version_lookup_steps`, `max_relocations`, `max_notes`,
//! `max_properties`, `max_section_headers`, `max_string_len`), so a hostile file ends in an error and never in an
//! unbounded allocation or loop. Nothing here allocates except `interface`,
//! `diff` and `mapFile`, which say so. Strings and slices a reader returns
//! point into the input and live as long as it.
//!
//! The dynamic section is found through `PT_DYNAMIC`, and every address in
//! it (`DT_STRTAB`, `DT_SYMTAB`, `DT_HASH`, `DT_GNU_HASH`, `DT_VERSYM`,
//! `DT_VERDEF`, `DT_VERNEED`, `DT_RELA`, `DT_REL`) is translated to a file
//! offset through the `PT_LOAD` segments, so a file whose section headers
//! are stripped reads the same as one that has them.
//!
//! Section headers serve as the fallback, decided per item. The items are
//! the symbol table, the version definitions, the version needs, the version
//! indexes, and the relocations. For each, the dynamic tag gives it when the
//! dynamic section has the tag: `DT_SYMTAB`, `DT_VERDEF`, `DT_VERNEED`,
//! `DT_VERSYM`, `DT_RELA` or `DT_REL`. A present tag is never overridden by a
//! section, and a present tag that is malformed is an error, not a reason to
//! fall back. When the tag is absent, or the file has no `PT_DYNAMIC`, the
//! matching section gives the item: `.dynsym`, `SHT_GNU_verdef`,
//! `SHT_GNU_verneed`, `SHT_GNU_versym`, and the `SHT_RELA` and `SHT_REL`
//! sections linked to `.dynsym`. Tools that write a minimal dynamic section
//! (needed libraries, string table, soname, run path) keep the rest in
//! sections only. The `.dynsym` size also comes from its section header when
//! neither hash table exists. The soname stays null without `PT_DYNAMIC`.
//! `SHT_NOTE` sections serve a file with no program headers.
//!
//! ## What a tool that binds to a library needs
//!
//! Which library directory satisfies each `DT_NEEDED` of a file, with the
//! search order the loader uses (`rpath_dirs` and `runpath_dirs` come from
//! `Dynamic.rpath` and `Dynamic.runpath` through `runPathEntries` and
//! `expandOrigin`):
//!
//! ```zig
//! const img = try elfinfo.Image.parse(bytes);
//! var needed = try img.neededLibraries();
//! while (try needed.next()) |soname| {
//!     const hit = elfinfo.resolveNeeded(soname, .{
//!         .rpath = rpath_dirs,
//!         .runpath = runpath_dirs,
//!         .defaults = &.{ "/lib64", "/usr/lib64" },
//!     }, ctx, holds);
//!     // hit.?.dir is the first directory that holds soname
//! }
//! ```
//!
//! `holds(ctx, dir, soname)` is the caller's file system probe; the module
//! does no file system access in `resolveNeeded`.
//!
//! ## Whether a switch of a library is safe
//!
//! ```zig
//! const old_img = try elfinfo.Image.parse(old_bytes);
//! const new_img = try elfinfo.Image.parse(new_bytes);
//! const old_if = try old_img.interface(gpa);
//! defer old_if.deinit(gpa);
//! const new_if = try new_img.interface(gpa);
//! defer new_if.deinit(gpa);
//! const d = try elfinfo.diff(gpa, old_if, new_if);
//! defer d.deinit(gpa);
//! if (!d.clean()) { ... } // missing symbols, resized objects, missing versions
//! ```
//!
//! A size change of a data symbol matters when a consumer carries a copy
//! relocation for it: `Image.copyRelocations` lists those symbols of an
//! executable.
const std = @import("std");
const linux = std.os.linux;
const sys = @import("sys.zig");
const fsx = @import("fsx.zig");

const Allocator = std.mem.Allocator;
const Endian = std.builtin.Endian;

/// What a reader returns for a file it cannot read. `NotElf`: no ELF magic
/// or too short for `e_ident`. `UnsupportedClass`, `UnsupportedEncoding` and
/// `UnsupportedVersion`: `EI_CLASS`, `EI_DATA` or `EI_VERSION` is not one
/// this module reads. `Truncated`: a range lies outside the file. `Malformed`:
/// a value is inconsistent (a size smaller than its record, a missing
/// terminator, an index out of range). `Unmapped`: a virtual address range is
/// not inside the file-backed part of one `PT_LOAD` segment. `LimitExceeded`:
/// a count passes one of the caps.
pub const Error = error{
    NotElf,
    UnsupportedClass,
    UnsupportedEncoding,
    UnsupportedVersion,
    Truncated,
    Malformed,
    Unmapped,
    LimitExceeded,
};

/// Most program headers a file may declare.
pub const max_program_headers = 4096;
/// Most section headers a file may declare.
pub const max_section_headers = 16384;
/// Most entries in the dynamic section before `DT_NULL`.
pub const max_dynamic_entries = 16384;
/// Longest string read from a string table or `PT_INTERP`, NUL excluded.
pub const max_string_len = 65536;
/// Most dynamic symbols a table may hold.
pub const max_symbols = 1 << 20;
/// Most version definitions, version needs and needed versions one walk
/// visits. A symbol's version lookup is bounded by it.
pub const max_version_entries = 4096;
/// Most version entries that the version lookups of one walk visit in
/// total: the symbols a `SymbolIter` returns, or the copy relocations a
/// `CopyRelocIter` returns. One lookup visits up to `max_version_entries`
/// entries and a table holds up to `max_symbols` symbols; without this cap
/// a crafted file makes a walk visit their product.
pub const max_version_lookup_steps = 1 << 22;
/// Most relocation entries of `DT_RELA` and `DT_REL` together.
pub const max_relocations = 1 << 22;
/// Most notes one note segment or section yields.
pub const max_notes = 4096;
/// Most properties one `NT_GNU_PROPERTY_TYPE_0` note yields.
pub const max_properties = 256;

/// `p_type` values.
pub const pt = struct {
    pub const load: u32 = 1;
    pub const dynamic: u32 = 2;
    pub const interp: u32 = 3;
    pub const note: u32 = 4;
    pub const phdr: u32 = 6;
    pub const tls: u32 = 7;
    pub const gnu_eh_frame: u32 = 0x6474e550;
    pub const gnu_stack: u32 = 0x6474e551;
    pub const gnu_relro: u32 = 0x6474e552;
    pub const gnu_property: u32 = 0x6474e553;
};

/// `d_tag` values.
pub const dt = struct {
    pub const end: u64 = 0;
    pub const needed: u64 = 1;
    pub const hash: u64 = 4;
    pub const strtab: u64 = 5;
    pub const symtab: u64 = 6;
    pub const rela: u64 = 7;
    pub const relasz: u64 = 8;
    pub const relaent: u64 = 9;
    pub const strsz: u64 = 10;
    pub const syment: u64 = 11;
    pub const soname: u64 = 14;
    pub const rpath: u64 = 15;
    pub const rel: u64 = 17;
    pub const relsz: u64 = 18;
    pub const relent: u64 = 19;
    pub const bind_now: u64 = 24;
    pub const runpath: u64 = 29;
    pub const flags: u64 = 30;
    pub const gnu_hash: u64 = 0x6ffffef5;
    pub const versym: u64 = 0x6ffffff0;
    pub const flags_1: u64 = 0x6ffffffb;
    pub const verdef: u64 = 0x6ffffffc;
    pub const verdefnum: u64 = 0x6ffffffd;
    pub const verneed: u64 = 0x6ffffffe;
    pub const verneednum: u64 = 0x6fffffff;
};

/// Bits of `DT_FLAGS`.
pub const df = struct {
    pub const origin: u64 = 0x1;
    pub const bind_now: u64 = 0x8;
};

/// Bits of `DT_FLAGS_1`.
pub const df_1 = struct {
    pub const now: u64 = 0x1;
    pub const origin: u64 = 0x80;
    pub const pie: u64 = 0x08000000;
};

/// `e_machine` values this module names.
pub const em = struct {
    pub const x86: u16 = 3;
    pub const ppc: u16 = 20;
    pub const ppc64: u16 = 21;
    pub const s390: u16 = 22;
    pub const arm: u16 = 40;
    pub const x86_64: u16 = 62;
    pub const aarch64: u16 = 183;
    pub const riscv: u16 = 243;
};

/// `sh_type` values.
pub const sht = struct {
    pub const strtab: u32 = 3;
    pub const rela: u32 = 4;
    pub const note: u32 = 7;
    pub const rel: u32 = 9;
    pub const dynsym: u32 = 11;
    pub const gnu_verdef: u32 = 0x6ffffffd;
    pub const gnu_verneed: u32 = 0x6ffffffe;
    pub const gnu_versym: u32 = 0x6fffffff;
};
const sht_dynsym = sht.dynsym;
const sht_strtab = sht.strtab;
const sht_note = sht.note;
const sht_rela = sht.rela;
const sht_rel = sht.rel;
const sht_gnu_verdef = sht.gnu_verdef;
const sht_gnu_verneed = sht.gnu_verneed;
const sht_gnu_versym = sht.gnu_versym;
const nt_gnu_build_id: u32 = 3;
const nt_gnu_property_type_0: u32 = 5;
const ver_flg_base: u16 = 1;
const ver_flg_weak: u16 = 2;
const shn_undef: u16 = 0;

/// Bits of the x86 `GNU_PROPERTY_X86_FEATURE_1_AND` property.
pub const x86_feature_1 = struct {
    pub const ibt: u32 = 1;
    pub const shstk: u32 = 2;
};

/// Bits of the x86 `GNU_PROPERTY_X86_ISA_1_*` properties as binutils 2.38
/// and later write them: the x86-64 micro-architecture levels. A file made
/// by an older toolchain uses other bits; the raw mask is in `Properties`.
pub const x86_isa_1 = struct {
    pub const baseline: u32 = 1;
    pub const v2: u32 = 2;
    pub const v3: u32 = 4;
    pub const v4: u32 = 8;
};

/// Bits of the AArch64 `GNU_PROPERTY_AARCH64_FEATURE_1_AND` property.
pub const aarch64_feature_1 = struct {
    pub const bti: u32 = 1;
    pub const pac: u32 = 2;
};

/// The word size of the file: `elf32` or `elf64`.
pub const Class = enum { elf32, elf64 };

/// `e_type`, with the raw value in `Image.e_type`.
pub const FileType = enum { none, rel, exec, dyn, core, other };

/// One program header.
pub const ProgramHeader = struct {
    kind: u32,
    flags: u32,
    offset: u64,
    vaddr: u64,
    paddr: u64,
    filesz: u64,
    memsz: u64,
    alignment: u64,
};

/// One section header.
pub const SectionHeader = struct {
    name: u32,
    kind: u32,
    flags: u64,
    addr: u64,
    offset: u64,
    size: u64,
    link: u32,
    info: u32,
    addralign: u64,
    entsize: u64,
};

/// The bytes at `off` of length `len`, or `error.Truncated`.
fn sliceOf(buf: []const u8, off: u64, len: u64) Error![]const u8 {
    const end = std.math.add(u64, off, len) catch return error.Truncated;
    if (end > buf.len) return error.Truncated;
    const o: usize = @intCast(off);
    const n: usize = @intCast(len);
    return buf[o..][0..n];
}

/// The NUL-terminated string at `off` in `table`: `error.Truncated` for an
/// offset outside the table, `error.Malformed` for a string with no
/// terminator within the table or longer than `max_string_len`.
fn stringIn(table: []const u8, off: u64) Error![]const u8 {
    if (off >= table.len) return error.Truncated;
    const rest = table[@intCast(off)..];
    const window = rest[0..@min(rest.len, max_string_len + 1)];
    const end = std.mem.findScalar(u8, window, 0) orelse return error.Malformed;
    return rest[0..end];
}

/// A parsed ELF header over the bytes of a file.
pub const Image = struct {
    bytes: []const u8,
    class: Class,
    endian: Endian,
    /// The raw `e_type`; `fileType` classifies it.
    e_type: u16,
    machine: u16,
    flags: u32,
    entry: u64,
    phoff: u64,
    phentsize: u16,
    phnum: u16,
    shoff: u64,
    shentsize: u16,
    shnum: u16,
    shstrndx: u16,

    /// Read the ELF header of `bytes`. The program header table must lie
    /// inside the file; the section header table is checked when used.
    pub fn parse(bytes: []const u8) Error!Image {
        if (bytes.len < 16 or !std.mem.eql(u8, bytes[0..4], "\x7fELF")) return error.NotElf;
        const class: Class = switch (bytes[4]) {
            1 => .elf32,
            2 => .elf64,
            else => return error.UnsupportedClass,
        };
        const endian: Endian = switch (bytes[5]) {
            1 => .little,
            2 => .big,
            else => return error.UnsupportedEncoding,
        };
        if (bytes[6] != 1) return error.UnsupportedVersion;
        const wide = class == .elf64;
        if (bytes.len < (if (wide) @as(usize, 64) else 52)) return error.Truncated;
        var img: Image = .{
            .bytes = bytes,
            .class = class,
            .endian = endian,
            .e_type = 0,
            .machine = 0,
            .flags = 0,
            .entry = 0,
            .phoff = 0,
            .phentsize = 0,
            .phnum = 0,
            .shoff = 0,
            .shentsize = 0,
            .shnum = 0,
            .shstrndx = 0,
        };
        img.e_type = try img.read(bytes, 16, u16);
        img.machine = try img.read(bytes, 18, u16);
        img.entry = try img.word(bytes, 24);
        img.phoff = try img.word(bytes, if (wide) 32 else 28);
        img.shoff = try img.word(bytes, if (wide) 40 else 32);
        img.flags = try img.read(bytes, if (wide) 48 else 36, u32);
        img.phentsize = try img.read(bytes, if (wide) 54 else 42, u16);
        img.phnum = try img.read(bytes, if (wide) 56 else 44, u16);
        img.shentsize = try img.read(bytes, if (wide) 58 else 46, u16);
        img.shnum = try img.read(bytes, if (wide) 60 else 48, u16);
        img.shstrndx = try img.read(bytes, if (wide) 62 else 50, u16);
        if (img.phnum > max_program_headers) return error.LimitExceeded;
        if (img.phnum != 0) {
            if (img.phentsize < img.programHeaderSize()) return error.Malformed;
            const table = std.math.mul(u64, img.phnum, img.phentsize) catch return error.Malformed;
            const end = std.math.add(u64, img.phoff, table) catch return error.Malformed;
            if (end > bytes.len) return error.Truncated;
        }
        return img;
    }

    /// The one place a multi-byte value is read: `T` at `off` of `buf`, in
    /// the byte order of the file, or `error.Truncated`.
    pub fn read(self: Image, buf: []const u8, off: u64, comptime T: type) Error!T {
        const n = @sizeOf(T);
        const end = std.math.add(u64, off, n) catch return error.Truncated;
        if (end > buf.len) return error.Truncated;
        const o: usize = @intCast(off);
        return std.mem.readInt(T, buf[o..][0..n], self.endian);
    }

    /// A word of the file's class at `off`: 4 bytes in ELF32, 8 in ELF64.
    pub fn word(self: Image, buf: []const u8, off: u64) Error!u64 {
        return switch (self.class) {
            .elf32 => try self.read(buf, off, u32),
            .elf64 => try self.read(buf, off, u64),
        };
    }

    /// Bytes in one word: 4 or 8.
    pub fn wordSize(self: Image) usize {
        return switch (self.class) {
            .elf32 => 4,
            .elf64 => 8,
        };
    }

    fn programHeaderSize(self: Image) usize {
        return switch (self.class) {
            .elf32 => 32,
            .elf64 => 56,
        };
    }

    fn sectionHeaderSize(self: Image) usize {
        return switch (self.class) {
            .elf32 => 40,
            .elf64 => 64,
        };
    }

    fn symbolSize(self: Image) usize {
        return switch (self.class) {
            .elf32 => 16,
            .elf64 => 24,
        };
    }

    /// `e_type` as one of ET_REL, ET_EXEC and ET_DYN, or `.other`.
    pub fn fileType(self: Image) FileType {
        return switch (self.e_type) {
            0 => .none,
            1 => .rel,
            2 => .exec,
            3 => .dyn,
            4 => .core,
            else => .other,
        };
    }

    // ---- program headers ---------------------------------------------

    /// Program header `i`.
    pub fn programHeader(self: Image, i: usize) Error!ProgramHeader {
        if (i >= self.phnum) return error.Malformed;
        const at = self.phoff + @as(u64, i) * self.phentsize;
        const b = self.bytes;
        return switch (self.class) {
            .elf64 => .{
                .kind = try self.read(b, at, u32),
                .flags = try self.read(b, at + 4, u32),
                .offset = try self.read(b, at + 8, u64),
                .vaddr = try self.read(b, at + 16, u64),
                .paddr = try self.read(b, at + 24, u64),
                .filesz = try self.read(b, at + 32, u64),
                .memsz = try self.read(b, at + 40, u64),
                .alignment = try self.read(b, at + 48, u64),
            },
            .elf32 => .{
                .kind = try self.read(b, at, u32),
                .offset = try self.read(b, at + 4, u32),
                .vaddr = try self.read(b, at + 8, u32),
                .paddr = try self.read(b, at + 12, u32),
                .filesz = try self.read(b, at + 16, u32),
                .memsz = try self.read(b, at + 20, u32),
                .flags = try self.read(b, at + 24, u32),
                .alignment = try self.read(b, at + 28, u32),
            },
        };
    }

    /// The program headers in file order.
    pub fn programHeaders(self: Image) ProgramHeaderIter {
        return .{ .image = self };
    }

    /// The first program header of type `kind`.
    pub fn findProgramHeader(self: Image, kind: u32) Error!?ProgramHeader {
        var it = self.programHeaders();
        while (try it.next()) |ph| if (ph.kind == kind) return ph;
        return null;
    }

    /// The program interpreter of `PT_INTERP`, or null without one or with
    /// one of size 0 (the header a split debug file keeps).
    pub fn interpreter(self: Image) Error!?[]const u8 {
        const ph = (try self.findProgramHeader(pt.interp)) orelse return null;
        if (ph.filesz == 0) return null;
        if (ph.filesz > max_string_len + 1) return error.Malformed;
        const raw = try sliceOf(self.bytes, ph.offset, ph.filesz);
        const end = std.mem.findScalar(u8, raw, 0) orelse return error.Malformed;
        return raw[0..end];
    }

    /// True when a `PT_GNU_STACK` header exists.
    pub fn hasGnuStack(self: Image) Error!bool {
        return (try self.findProgramHeader(pt.gnu_stack)) != null;
    }

    /// Whether the stack is executable: the execute bit of `PT_GNU_STACK`,
    /// or null without that header.
    pub fn executableStack(self: Image) Error!?bool {
        const ph = (try self.findProgramHeader(pt.gnu_stack)) orelse return null;
        return ph.flags & 1 != 0;
    }

    /// True when a `PT_GNU_RELRO` header exists.
    pub fn hasGnuRelro(self: Image) Error!bool {
        return (try self.findProgramHeader(pt.gnu_relro)) != null;
    }

    // ---- addresses ----------------------------------------------------

    /// The file offset of the `len` bytes at virtual address `vaddr`, which
    /// must lie inside the file-backed part of one `PT_LOAD` segment.
    /// Two file-backed segments that cover that range are malformed: a later
    /// `PT_LOAD` is mapped with `MAP_FIXED` and replaces the earlier bytes.
    pub fn vaddrToOffset(self: Image, vaddr: u64, len: u64) Error!u64 {
        var it = self.programHeaders();
        var found: ?u64 = null;
        while (try it.next()) |ph| {
            if (ph.kind != pt.load or vaddr < ph.vaddr) continue;
            const rel = vaddr - ph.vaddr;
            const rel_end = std.math.add(u64, rel, len) catch continue;
            if (rel_end > ph.filesz) continue;
            const off = std.math.add(u64, ph.offset, rel) catch return error.Malformed;
            const end = std.math.add(u64, off, len) catch return error.Malformed;
            if (found != null) return error.Malformed;
            if (end > self.bytes.len) return error.Truncated;
            found = off;
        }
        const off = found orelse return error.Unmapped;
        try self.rejectLoadIntersection(vaddr, len);
        return off;
    }

    /// `error.Malformed` when another file-backed `PT_LOAD` intersects
    /// `[vaddr, vaddr + len)`. A later load is mapped with `MAP_FIXED` and
    /// supplies the bytes in that intersection. A segment that contains the
    /// whole range is skipped; the caller requires that container to be unique.
    fn rejectLoadIntersection(self: Image, vaddr: u64, len: u64) Error!void {
        if (len == 0) return;
        const qry_end = std.math.add(u64, vaddr, len) catch return error.Malformed;
        var it = self.programHeaders();
        while (try it.next()) |ph| {
            if (ph.kind != pt.load or ph.filesz == 0) continue;
            if (ph.vaddr >= qry_end) continue;
            if (vaddr >= ph.vaddr) {
                const rel = vaddr - ph.vaddr;
                if (rel >= ph.filesz) continue;
                const rel_end = std.math.add(u64, rel, len) catch return error.Malformed;
                if (rel_end <= ph.filesz) continue;
                return error.Malformed;
            }
            return error.Malformed;
        }
    }

    /// The `len` bytes at virtual address `vaddr`.
    pub fn sliceVaddr(self: Image, vaddr: u64, len: u64) Error![]const u8 {
        return sliceOf(self.bytes, try self.vaddrToOffset(vaddr, len), len);
    }

    /// The bytes from virtual address `vaddr` to the end of the file-backed
    /// part of its `PT_LOAD` segment, for tables whose size the dynamic
    /// section does not give (the hash tables, `DT_VERSYM`, `DT_VERDEF`).
    pub fn rangeFrom(self: Image, vaddr: u64) Error![]const u8 {
        var it = self.programHeaders();
        var found_off: ?u64 = null;
        var found_len: u64 = 0;
        var found_avail: u64 = 0;
        while (try it.next()) |ph| {
            if (ph.kind != pt.load or vaddr < ph.vaddr) continue;
            const rel = vaddr - ph.vaddr;
            if (rel >= ph.filesz) continue;
            const off = std.math.add(u64, ph.offset, rel) catch return error.Malformed;
            if (off > self.bytes.len) return error.Truncated;
            const avail = @min(ph.filesz - rel, self.bytes.len - off);
            if (found_off != null) return error.Malformed;
            found_off = off;
            found_len = ph.filesz - rel;
            found_avail = avail;
        }
        const off = found_off orelse return error.Unmapped;
        try self.rejectLoadIntersection(vaddr, found_len);
        return sliceOf(self.bytes, off, found_avail);
    }

    // ---- section headers ----------------------------------------------

    /// Section header `i`.
    pub fn sectionHeader(self: Image, i: usize) Error!SectionHeader {
        if (self.shoff == 0 or i >= self.shnum) return error.Malformed;
        if (self.shentsize < self.sectionHeaderSize()) return error.Malformed;
        const step = std.math.mul(u64, i, self.shentsize) catch return error.Malformed;
        const at = std.math.add(u64, self.shoff, step) catch return error.Truncated;
        if (at > self.bytes.len) return error.Truncated;
        const b = self.bytes;
        return switch (self.class) {
            .elf64 => .{
                .name = try self.read(b, at, u32),
                .kind = try self.read(b, at + 4, u32),
                .flags = try self.read(b, at + 8, u64),
                .addr = try self.read(b, at + 16, u64),
                .offset = try self.read(b, at + 24, u64),
                .size = try self.read(b, at + 32, u64),
                .link = try self.read(b, at + 40, u32),
                .info = try self.read(b, at + 44, u32),
                .addralign = try self.read(b, at + 48, u64),
                .entsize = try self.read(b, at + 56, u64),
            },
            .elf32 => .{
                .name = try self.read(b, at, u32),
                .kind = try self.read(b, at + 4, u32),
                .flags = try self.read(b, at + 8, u32),
                .addr = try self.read(b, at + 12, u32),
                .offset = try self.read(b, at + 16, u32),
                .size = try self.read(b, at + 20, u32),
                .link = try self.read(b, at + 24, u32),
                .info = try self.read(b, at + 28, u32),
                .addralign = try self.read(b, at + 32, u32),
                .entsize = try self.read(b, at + 36, u32),
            },
        };
    }

    /// The section headers in file order; none when the file has no section
    /// header table.
    pub fn sections(self: Image) Error!SectionHeaderIter {
        if (self.shnum > max_section_headers) return error.LimitExceeded;
        return .{ .image = self, .count = if (self.shoff == 0) 0 else self.shnum };
    }

    // ---- dynamic section ----------------------------------------------

    /// The dynamic section found through `PT_DYNAMIC`, or null without one.
    pub fn dynamic(self: Image) Error!?Dynamic {
        const ph = (try self.findProgramHeader(pt.dynamic)) orelse return null;
        // ld.so walks the dynamic tags at the `PT_LOAD` mapping of `p_vaddr`.
        // A `p_offset` that is not that file offset is a different table.
        const off = try self.vaddrToOffset(ph.vaddr, ph.filesz);
        if (off != ph.offset) return error.Malformed;
        const table = try sliceOf(self.bytes, off, ph.filesz);
        const ws = self.wordSize();
        const total = table.len / (ws * 2);
        var d: Dynamic = .{ .image = self, .table = table, .count = 0, .strtab = error.Malformed };
        var strtab_va: ?u64 = null;
        var strsz: ?u64 = null;
        var i: usize = 0;
        while (i < total) : (i += 1) {
            if (i > max_dynamic_entries) return error.LimitExceeded;
            const tag = try self.word(table, i * ws * 2);
            const val = try self.word(table, i * ws * 2 + ws);
            switch (tag) {
                dt.end => break,
                dt.strtab => strtab_va = val,
                dt.strsz => strsz = val,
                dt.soname => d.soname_off = val,
                dt.rpath => d.rpath_off = val,
                dt.runpath => d.runpath_off = val,
                dt.symtab => d.symtab = val,
                dt.syment => d.syment = val,
                dt.hash => d.hash = val,
                dt.gnu_hash => d.gnu_hash = val,
                dt.versym => d.versym = val,
                dt.verdef => d.verdef = val,
                dt.verdefnum => d.verdefnum = val,
                dt.verneed => d.verneed = val,
                dt.verneednum => d.verneednum = val,
                dt.rela => d.rela = val,
                dt.relasz => d.relasz = val,
                dt.relaent => d.relaent = val,
                dt.rel => d.rel = val,
                dt.relsz => d.relsz = val,
                dt.relent => d.relent = val,
                dt.flags => d.flags = val,
                dt.flags_1 => d.flags_1 = val,
                dt.bind_now => d.bind_now_tag = true,
                else => {},
            }
        }
        if (i > max_dynamic_entries) return error.LimitExceeded;
        d.count = i;
        if (strtab_va) |va| {
            d.strtab_addr = va;
            if (strsz) |sz| d.strtab = self.sliceVaddr(va, sz);
        }
        return d;
    }

    /// The needed libraries, `DT_NEEDED` in file order; empty without a
    /// dynamic section.
    pub fn neededLibraries(self: Image) Error!NeededIter {
        const d = (try self.dynamic()) orelse return .{ .dyn = null, .index = 0 };
        return d.needed();
    }

    // ---- symbols ------------------------------------------------------

    /// The dynamic symbol table. The table is at `DT_SYMTAB`; its length is
    /// `nchain` of `DT_HASH` when that exists, else the highest index the
    /// `DT_GNU_HASH` chains reach plus one, else the size of the `.dynsym`
    /// section header. A file with no dynamic symbol table yields an empty
    /// table. `error.Malformed` means `DT_SYMTAB` exists and nothing gives
    /// its length.
    pub fn dynamicSymbols(self: Image) Error!SymbolTable {
        const dyn = try self.dynamic();
        if (dyn) |d| {
            if (d.symtab) |va| {
                const ent = self.symbolSize();
                if (d.syment != 0 and d.syment != ent) return error.Malformed;
                var count: u32 = 0;
                var source: CountSource = .none;
                if (try d.sysvHashCount()) |n| {
                    count = n;
                    source = .sysv_hash;
                } else if (try d.gnuHashCount()) |n| {
                    count = n;
                    source = .gnu_hash;
                } else if (try self.dynsymSection()) |sec| {
                    return self.tableFromSection(sec, d);
                } else if (d.gnu_hash != null) {
                    // An empty GNU hash and no section headers: the linker
                    // places .dynstr right after .dynsym.
                    const strtab_va = d.strtab_addr orelse return error.Malformed;
                    if (strtab_va <= va) return error.Malformed;
                    const n = (strtab_va - va) / ent;
                    if (n > max_symbols) return error.LimitExceeded;
                    count = @intCast(n);
                    source = .symtab_gap;
                } else return error.Malformed;
                const bytes = try self.sliceVaddr(va, @as(u64, count) * ent);
                return self.finishTable(d, bytes, count, d.strtab, source);
            }
        }
        const sec = (try self.dynsymSection()) orelse return .{
            .image = self,
            .entries = &.{},
            .count = 0,
            .strtab = &.{},
            .source = .none,
            .defs = .{ .image = self },
            .needs = .{ .image = self },
        };
        return self.tableFromSection(sec, dyn);
    }

    fn sectionOfKind(self: Image, kind: u32) Error!?SectionHeader {
        var it = try self.sections();
        while (try it.next()) |s| if (s.kind == kind) return s;
        return null;
    }

    fn dynsymSection(self: Image) Error!?SectionHeader {
        return self.sectionOfKind(sht_dynsym);
    }

    /// The index of the first `SHT_DYNSYM` section.
    fn dynsymIndex(self: Image) Error!?u32 {
        var it = try self.sections();
        var i: u32 = 0;
        while (try it.next()) |s| : (i += 1) if (s.kind == sht_dynsym) return i;
        return null;
    }

    fn sectionStrings(self: Image, sec: SectionHeader) Error![]const u8 {
        const link = try self.sectionHeader(sec.link);
        if (link.kind != sht_strtab) return error.Malformed;
        return sliceOf(self.bytes, link.offset, link.size);
    }

    fn sectionDefsChecked(self: Image) Error!VersionDefIter {
        const sec = (try self.sectionOfKind(sht_gnu_verdef)) orelse return .{ .image = self };
        if (sec.info > max_version_entries) return error.LimitExceeded;
        return .{
            .image = self,
            .range = try sliceOf(self.bytes, sec.offset, sec.size),
            .strtab = try self.sectionStrings(sec),
            .remaining = @intCast(sec.info),
        };
    }

    fn sectionNeedsChecked(self: Image) Error!VersionNeedIter {
        const sec = (try self.sectionOfKind(sht_gnu_verneed)) orelse return .{ .image = self };
        if (sec.info > max_version_entries) return error.LimitExceeded;
        return .{
            .image = self,
            .range = try sliceOf(self.bytes, sec.offset, sec.size),
            .strtab = try self.sectionStrings(sec),
            .remaining = @intCast(sec.info),
        };
    }

    /// The version definitions. `DT_VERDEF` gives them when the dynamic
    /// section has the tag, and a present tag is never overridden: a
    /// malformed one is an error. When the tag is absent, or the file has no
    /// `PT_DYNAMIC`, the `SHT_GNU_verdef` section gives them: `sh_info` is
    /// the count and `sh_link` the string table. Tools that write a minimal
    /// dynamic section keep the version tables in sections only. Empty when
    /// neither source exists.
    pub fn versionDefs(self: Image) VersionDefIter {
        const dyn = self.dynamic() catch |e| return .{ .image = self, .failure = e };
        if (dyn) |d| if (d.verdef != null) return d.versionDefs();
        return self.sectionDefsChecked() catch |e| .{ .image = self, .failure = e };
    }

    /// The version needs, per item by the rule of `versionDefs`: `DT_VERNEED`
    /// when present, else the `SHT_GNU_verneed` section.
    pub fn versionNeeds(self: Image) VersionNeedIter {
        const dyn = self.dynamic() catch |e| return .{ .image = self, .failure = e };
        if (dyn) |d| if (d.verneed != null) return d.versionNeeds();
        return self.sectionNeedsChecked() catch |e| .{ .image = self, .failure = e };
    }

    fn tableFromSection(self: Image, sec: SectionHeader, dyn: ?Dynamic) Error!SymbolTable {
        const ent = self.symbolSize();
        if (sec.entsize != 0 and sec.entsize != ent) return error.Malformed;
        const n = sec.size / ent;
        if (n > max_symbols) return error.LimitExceeded;
        const bytes = try sliceOf(self.bytes, sec.offset, n * ent);
        const link = try self.sectionHeader(sec.link);
        if (link.kind != sht_strtab) return error.Malformed;
        const strtab = try sliceOf(self.bytes, link.offset, link.size);
        return self.finishTable(dyn, bytes, @intCast(n), strtab, .section);
    }

    fn finishTable(self: Image, dyn: ?Dynamic, bytes: []const u8, count: u32, strtab: Error![]const u8, source: CountSource) Error!SymbolTable {
        if (count > max_symbols) return error.LimitExceeded;
        var t: SymbolTable = .{
            .image = self,
            .entries = bytes,
            .count = count,
            .strtab = try strtab,
            .source = source,
            .defs = .{ .image = self },
            .needs = .{ .image = self },
        };
        const dyn_versym: ?u64 = if (dyn) |d| d.versym else null;
        if (dyn_versym) |va| {
            const r = try self.rangeFrom(va);
            t.versym = try sliceOf(r, 0, @as(u64, count) * 2);
        } else if (try self.sectionOfKind(sht_gnu_versym)) |vs| {
            const r = try sliceOf(self.bytes, vs.offset, vs.size);
            t.versym = try sliceOf(r, 0, @as(u64, count) * 2);
        }
        t.defs = self.versionDefs();
        t.needs = self.versionNeeds();
        return t;
    }

    // ---- notes --------------------------------------------------------

    /// Every note of the `PT_NOTE` segments, or of the `SHT_NOTE` sections
    /// when the file has no program headers.
    pub fn notes(self: Image) NoteIter {
        return .{ .image = self, .use_sections = self.phnum == 0 };
    }

    /// The `NT_GNU_BUILD_ID` bytes, or null without that note.
    pub fn buildId(self: Image) Error!?[]const u8 {
        var it = self.notes();
        while (try it.next()) |n| {
            if (n.kind == nt_gnu_build_id and std.mem.eql(u8, n.name, "GNU")) return n.desc;
        }
        return null;
    }

    /// The GNU properties: from `PT_GNU_PROPERTY` when present, else from the
    /// `NT_GNU_PROPERTY_TYPE_0` notes of `notes`. Properties that do not
    /// apply to the file's machine are ignored.
    pub fn gnuProperties(self: Image) Error!Properties {
        var props: Properties = .{};
        if (try self.findProgramHeader(pt.gnu_property)) |ph| {
            const buf = try sliceOf(self.bytes, ph.offset, ph.filesz);
            var r: NoteReader = .{ .image = self, .buf = buf, .alignment = if (self.class == .elf64) 8 else 4 };
            while (try r.next()) |n| try props.add(self, n);
            return props;
        }
        var it = self.notes();
        while (try it.next()) |n| try props.add(self, n);
        return props;
    }

    // ---- relocations --------------------------------------------------

    /// The copy relocations of an executable, each with the symbol it
    /// copies. The rule is per item. `DT_RELA` (with `DT_RELASZ`) gives the
    /// `RELA` entries when the dynamic section has the tag, and `DT_REL`
    /// gives the `REL` entries likewise; a present tag is never overridden,
    /// and a malformed one is an error. When a tag is absent, or the file has
    /// no `PT_DYNAMIC`, the `SHT_RELA` (respectively `SHT_REL`) sections
    /// whose `sh_link` is the `.dynsym` section give those entries instead.
    /// A machine whose copy relocation type is not in `copyRelocationType`,
    /// or a file with neither source, yields none.
    pub fn copyRelocations(self: Image) Error!CopyRelocIter {
        const none: CopyRelocIter = .{ .image = self, .syms = undefined, .copy_type = 0, .stage = 3 };
        const copy_type = copyRelocationType(self.machine) orelse return none;
        const wide = self.class == .elf64;
        const rela_min: u64 = if (wide) 24 else 12;
        const rel_min: u64 = if (wide) 16 else 8;
        const dyn = try self.dynamic();
        var it: CopyRelocIter = .{ .image = self, .syms = try self.dynamicSymbols(), .copy_type = copy_type };
        var total: u64 = 0;
        if (dyn) |d| {
            if (d.rela != null) {
                it.rela = try d.relocTable(d.rela, d.relasz);
                it.rela_ent = if (d.relaent == 0) rela_min else d.relaent;
                if (it.rela_ent < rela_min) return error.Malformed;
                total += it.rela.len / it.rela_ent;
            }
            if (d.rel != null) {
                it.rel = try d.relocTable(d.rel, d.relsz);
                it.rel_ent = if (d.relent == 0) rel_min else d.relent;
                if (it.rel_ent < rel_min) return error.Malformed;
                total += it.rel.len / it.rel_ent;
            }
        }
        if (total > max_relocations) return error.LimitExceeded;
        it.total = total;
        it.sec_rela = if (dyn) |d| d.rela == null else true;
        it.sec_rel = if (dyn) |d| d.rel == null else true;
        if ((it.sec_rela or it.sec_rel)) {
            if (try self.dynsymIndex()) |idx| {
                it.sections = true;
                it.dynsym_index = idx;
            }
        }
        return it;
    }

    // ---- interface ----------------------------------------------------

    /// The exported interface of a shared library: what `diff` compares.
    /// Allocates the symbol and version lists; the names point into the
    /// file bytes. A symbol is exported when it is defined, not local, of
    /// default or protected visibility, and of type object, function, TLS or
    /// indirect function. The soname is null without `PT_DYNAMIC`; the
    /// versions come from the source `versionDefs` picks.
    pub fn interface(self: Image, gpa: Allocator) (Error || Allocator.Error)!Interface {
        const table = try self.dynamicSymbols();
        var syms: std.ArrayList(ExportedSymbol) = .empty;
        errdefer syms.deinit(gpa);
        var it = table.iterator();
        while (try it.next()) |s| {
            if (!s.defined or s.binding == .local) continue;
            if (s.visibility != .default and s.visibility != .protected) continue;
            const kind: ExportKind = switch (s.kind) {
                .object => .object,
                .func => .func,
                .tls => .tls,
                .ifunc => .ifunc,
                else => continue,
            };
            var ver_name: ?[]const u8 = null;
            var ver_hidden = false;
            if (s.version) |v| {
                // VER_NDX_LOCAL (0) hides a symbol from dynamic binding.
                if (v.index == 0) continue;
                // VER_NDX_GLOBAL (1) is an unversioned global symbol.
                if (v.index >= 2) {
                    ver_name = v.name;
                    ver_hidden = v.hidden;
                }
            }
            try syms.append(gpa, .{
                .name = s.name,
                .kind = kind,
                .size = s.size,
                .version = ver_name,
                .hidden = ver_hidden,
            });
        }
        var versions: std.ArrayList([]const u8) = .empty;
        errdefer versions.deinit(gpa);
        var soname: ?[]const u8 = null;
        if (try self.dynamic()) |d| soname = try d.soname();
        var vit = self.versionDefs();
        while (try vit.next()) |v| {
            if (v.base) continue;
            try versions.append(gpa, v.name);
        }
        const sym_slice = try syms.toOwnedSlice(gpa);
        errdefer gpa.free(sym_slice);
        return .{ .soname = soname, .symbols = sym_slice, .versions = try versions.toOwnedSlice(gpa) };
    }
};

/// Walks the program headers.
pub const ProgramHeaderIter = struct {
    image: Image,
    index: usize = 0,

    pub fn next(self: *ProgramHeaderIter) Error!?ProgramHeader {
        if (self.index >= self.image.phnum) return null;
        defer self.index += 1;
        return try self.image.programHeader(self.index);
    }
};

/// Walks the section headers.
pub const SectionHeaderIter = struct {
    image: Image,
    count: usize,
    index: usize = 0,

    pub fn next(self: *SectionHeaderIter) Error!?SectionHeader {
        if (self.index >= self.count) return null;
        defer self.index += 1;
        return try self.image.sectionHeader(self.index);
    }
};

/// One `(tag, value)` pair of the dynamic section.
pub const DynEntry = struct { tag: u64, val: u64 };

/// Walks the dynamic entries up to `DT_NULL`.
pub const DynEntryIter = struct {
    dyn: Dynamic,
    index: usize = 0,

    pub fn next(self: *DynEntryIter) Error!?DynEntry {
        if (self.index >= self.dyn.count) return null;
        const ws = self.dyn.image.wordSize();
        const at = self.index * ws * 2;
        self.index += 1;
        return .{
            .tag = try self.dyn.image.word(self.dyn.table, at),
            .val = try self.dyn.image.word(self.dyn.table, at + ws),
        };
    }
};

/// Walks `DT_NEEDED`.
pub const NeededIter = struct {
    dyn: ?Dynamic,
    index: usize,

    pub fn next(self: *NeededIter) Error!?[]const u8 {
        const d = self.dyn orelse return null;
        const ws = d.image.wordSize();
        while (self.index < d.count) {
            const at = self.index * ws * 2;
            self.index += 1;
            if (try d.image.word(d.table, at) == dt.needed) {
                return try d.string(try d.image.word(d.table, at + ws));
            }
        }
        return null;
    }
};

/// The dynamic section of a file: the values the readers need, collected
/// in one pass. A tag that occurs twice keeps its last value, as the loader
/// does.
pub const Dynamic = struct {
    image: Image,
    table: []const u8,
    /// Entries before `DT_NULL`.
    count: usize,
    /// The string table at `DT_STRTAB` of length `DT_STRSZ`, or the error
    /// that reading it gave. A file without either tag has `Malformed`.
    strtab: Error![]const u8,
    /// `DT_STRTAB`, the virtual address of the string table.
    strtab_addr: ?u64 = null,
    soname_off: ?u64 = null,
    rpath_off: ?u64 = null,
    runpath_off: ?u64 = null,
    symtab: ?u64 = null,
    syment: u64 = 0,
    hash: ?u64 = null,
    gnu_hash: ?u64 = null,
    versym: ?u64 = null,
    verdef: ?u64 = null,
    verdefnum: u64 = 0,
    verneed: ?u64 = null,
    verneednum: u64 = 0,
    rela: ?u64 = null,
    relasz: u64 = 0,
    relaent: u64 = 0,
    rel: ?u64 = null,
    relsz: u64 = 0,
    relent: u64 = 0,
    flags: u64 = 0,
    flags_1: u64 = 0,
    bind_now_tag: bool = false,

    /// All entries up to `DT_NULL`.
    pub fn entries(self: Dynamic) DynEntryIter {
        return .{ .dyn = self };
    }

    /// The string at `off` of the dynamic string table.
    pub fn string(self: Dynamic, off: u64) Error![]const u8 {
        return stringIn(try self.strtab, off);
    }

    /// The `DT_NEEDED` names in file order.
    pub fn needed(self: Dynamic) NeededIter {
        return .{ .dyn = self, .index = 0 };
    }

    /// `DT_SONAME`, or null.
    pub fn soname(self: Dynamic) Error!?[]const u8 {
        return if (self.soname_off) |o| try self.string(o) else null;
    }

    /// `DT_RPATH`, or null.
    pub fn rpath(self: Dynamic) Error!?[]const u8 {
        return if (self.rpath_off) |o| try self.string(o) else null;
    }

    /// `DT_RUNPATH`, or null.
    pub fn runpath(self: Dynamic) Error!?[]const u8 {
        return if (self.runpath_off) |o| try self.string(o) else null;
    }

    /// True when `DT_RUNPATH` is present: the file was linked with new
    /// dtags. The loader ignores `DT_RPATH` of such a file.
    pub fn usesNewDtags(self: Dynamic) bool {
        return self.runpath_off != null;
    }

    /// True when the file asks for immediate binding: `DT_BIND_NOW`,
    /// `DF_BIND_NOW` or `DF_1_NOW`.
    pub fn bindNow(self: Dynamic) bool {
        return self.bind_now_tag or self.flags & df.bind_now != 0 or self.flags_1 & df_1.now != 0;
    }

    /// True when `DF_1_PIE` is set.
    pub fn isPie(self: Dynamic) bool {
        return self.flags_1 & df_1.pie != 0;
    }

    /// True when the file declares that it uses `$ORIGIN`: `DF_ORIGIN` or
    /// `DF_1_ORIGIN`.
    pub fn declaresOrigin(self: Dynamic) bool {
        return self.flags & df.origin != 0 or self.flags_1 & df_1.origin != 0;
    }

    /// `nchain` of `DT_HASH`, the number of dynamic symbols, or null without
    /// that table.
    pub fn sysvHashCount(self: Dynamic) Error!?u32 {
        const va = self.hash orelse return null;
        const r = try self.image.rangeFrom(va);
        const n = try self.image.read(r, 4, u32);
        if (n > max_symbols) return error.LimitExceeded;
        return n;
    }

    /// The number of dynamic symbols from `DT_GNU_HASH`: one more than the
    /// highest symbol index reachable from a bucket, found by walking the
    /// chain of the last bucket to its end marker. Null without that table,
    /// and null when no bucket holds a symbol. An object that exports nothing
    /// still has its undefined symbols; the caller sizes those from the
    /// `.dynsym` section or the `DT_SYMTAB` to `DT_STRTAB` gap.
    pub fn gnuHashCount(self: Dynamic) Error!?u32 {
        const va = self.gnu_hash orelse return null;
        const img = self.image;
        const r = try img.rangeFrom(va);
        const nbuckets = try img.read(r, 0, u32);
        const symoffset = try img.read(r, 4, u32);
        const bloom_size = try img.read(r, 8, u32);
        if (nbuckets > max_symbols or bloom_size > max_symbols or symoffset > max_symbols) return error.LimitExceeded;
        const buckets_off = 16 + @as(u64, bloom_size) * img.wordSize();
        const chains_off = buckets_off + @as(u64, nbuckets) * 4;
        var highest: u32 = 0;
        var b: u64 = 0;
        while (b < nbuckets) : (b += 1) {
            const v = try img.read(r, buckets_off + b * 4, u32);
            if (v > highest) highest = v;
        }
        if (highest == 0) return null;
        if (highest < symoffset) return error.Malformed;
        var idx: u64 = highest;
        while (true) {
            if (idx >= max_symbols) return error.LimitExceeded;
            const h = try img.read(r, chains_off + (idx - symoffset) * 4, u32);
            idx += 1;
            if (h & 1 != 0) break;
        }
        const count: u32 = @intCast(idx);
        return count;
    }

    /// The `DT_VERDEF` entries; empty without them.
    pub fn versionDefs(self: Dynamic) VersionDefIter {
        const va = self.verdef orelse return .{ .image = self.image };
        if (self.verdefnum > max_version_entries) return .{ .image = self.image, .failure = error.LimitExceeded };
        const r = self.image.rangeFrom(va) catch |e| return .{ .image = self.image, .failure = e };
        const strtab = self.strtab catch |e| return .{ .image = self.image, .failure = e };
        return .{ .image = self.image, .range = r, .strtab = strtab, .remaining = @intCast(self.verdefnum) };
    }

    /// The `DT_VERNEED` entries; empty without them.
    pub fn versionNeeds(self: Dynamic) VersionNeedIter {
        const va = self.verneed orelse return .{ .image = self.image };
        if (self.verneednum > max_version_entries) return .{ .image = self.image, .failure = error.LimitExceeded };
        const r = self.image.rangeFrom(va) catch |e| return .{ .image = self.image, .failure = e };
        const strtab = self.strtab catch |e| return .{ .image = self.image, .failure = e };
        return .{ .image = self.image, .range = r, .strtab = strtab, .remaining = @intCast(self.verneednum) };
    }

    fn relocTable(self: Dynamic, va: ?u64, size: u64) Error![]const u8 {
        const addr = va orelse return &.{};
        if (size == 0) return &.{};
        return self.image.sliceVaddr(addr, size);
    }
};

/// A string from a run path, split on ':'.
pub const RunPathEntry = struct {
    /// The text between the separators, tokens unexpanded. Empty for an
    /// empty entry, which the loader reads as the current directory.
    text: []const u8,
    /// The text contains `$ORIGIN` or `${ORIGIN}`.
    origin: bool,
    /// The text contains `$LIB` or `${LIB}`.
    lib: bool,
    /// The text contains `$PLATFORM` or `${PLATFORM}`.
    platform: bool,
};

/// Walks the ':'-separated entries of a `DT_RPATH` or `DT_RUNPATH` string.
pub const RunPathIter = struct {
    rest: ?[]const u8,

    pub fn next(self: *RunPathIter) ?RunPathEntry {
        const r = self.rest orelse return null;
        const text = if (std.mem.findScalar(u8, r, ':')) |i| blk: {
            self.rest = r[i + 1 ..];
            break :blk r[0..i];
        } else blk: {
            self.rest = null;
            break :blk r;
        };
        var e: RunPathEntry = .{ .text = text, .origin = false, .lib = false, .platform = false };
        var i: usize = 0;
        while (i < text.len) : (i += 1) {
            if (token(text, i)) |t| {
                switch (t.kind) {
                    .origin => e.origin = true,
                    .lib => e.lib = true,
                    .platform => e.platform = true,
                }
                i += t.len - 1;
            }
        }
        return e;
    }
};

/// The entries of a run path string. An empty string yields one empty
/// entry.
pub fn runPathEntries(path: []const u8) RunPathIter {
    return .{ .rest = path };
}

const TokenKind = enum { origin, lib, platform };
const Token = struct { kind: TokenKind, len: usize };

fn identChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

/// The dynamic string token that starts at `text[i]`: `$NAME` where the
/// next byte is not an identifier byte, or `${NAME}`.
fn token(text: []const u8, i: usize) ?Token {
    if (text[i] != '$') return null;
    const rest = text[i + 1 ..];
    const braced = rest.len > 0 and rest[0] == '{';
    const start: usize = if (braced) 1 else 0;
    const names = [_]struct { []const u8, TokenKind }{
        .{ "ORIGIN", .origin },
        .{ "LIB", .lib },
        .{ "PLATFORM", .platform },
    };
    for (names) |n| {
        const name = n[0];
        if (!std.mem.startsWith(u8, rest[start..], name)) continue;
        const after = start + name.len;
        if (braced) {
            if (after < rest.len and rest[after] == '}') return .{ .kind = n[1], .len = after + 2 };
        } else if (after == rest.len or !identChar(rest[after])) {
            return .{ .kind = n[1], .len = after + 1 };
        }
    }
    return null;
}

/// `text` with `$ORIGIN` and `${ORIGIN}` replaced by `origin_dir`, the
/// directory of the file the run path belongs to, written into `out`.
/// `$LIB` and `$PLATFORM` stay as they are: their values belong to the
/// loader.
pub fn expandOrigin(text: []const u8, origin_dir: []const u8, out: []u8) error{NoSpaceLeft}![]const u8 {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        if (token(text, i)) |t| {
            if (t.kind == .origin) {
                if (out.len - n < origin_dir.len) return error.NoSpaceLeft;
                @memcpy(out[n..][0..origin_dir.len], origin_dir);
                n += origin_dir.len;
                i += t.len;
                continue;
            }
        }
        if (n >= out.len) return error.NoSpaceLeft;
        out[n] = text[i];
        n += 1;
        i += 1;
    }
    return out[0..n];
}

/// What gave the length of a symbol table: `DT_HASH`, a non-empty
/// `DT_GNU_HASH`, the `.dynsym` section header, the distance from
/// `DT_SYMTAB` to `DT_STRTAB` (only for an empty `DT_GNU_HASH` and no section
/// headers), or nothing because the file has no symbol table.
pub const CountSource = enum { sysv_hash, gnu_hash, section, symtab_gap, none };

/// `st_info & 0xf`.
pub const SymbolKind = enum(u8) {
    notype = 0,
    object = 1,
    func = 2,
    section = 3,
    file = 4,
    common = 5,
    tls = 6,
    ifunc = 10,
    _,
};

/// `st_info >> 4`.
pub const Binding = enum(u8) {
    local = 0,
    global = 1,
    weak = 2,
    unique = 10,
    _,
};

/// `st_other & 3`.
pub const Visibility = enum(u2) { default, internal, hidden, protected };

/// The version of a symbol.
pub const SymbolVersion = struct {
    /// The `DT_VERSYM` index with the hidden bit cleared. 0 is local, 1 is
    /// the global (unversioned) index.
    index: u16,
    /// The hidden bit (0x8000) of the `DT_VERSYM` entry.
    hidden: bool,
    /// The version name from `DT_VERDEF` (defined symbols) or `DT_VERNEED`
    /// (undefined symbols); null for index 0 and 1 or an unknown index.
    name: ?[]const u8,
    /// The library a needed version comes from; null for a defined symbol.
    file: ?[]const u8,
};

/// One dynamic symbol.
pub const Symbol = struct {
    index: u32,
    name: []const u8,
    kind: SymbolKind,
    binding: Binding,
    visibility: Visibility,
    /// `st_shndx` is not `SHN_UNDEF`.
    defined: bool,
    shndx: u16,
    value: u64,
    size: u64,
    /// Null when the file has no `DT_VERSYM`.
    version: ?SymbolVersion,
};

/// A dynamic symbol table, with what resolves names and versions.
pub const SymbolTable = struct {
    image: Image,
    entries: []const u8,
    count: u32,
    strtab: []const u8,
    source: CountSource,
    versym: ?[]const u8 = null,
    defs: VersionDefIter,
    needs: VersionNeedIter,

    /// Symbol `index`; index 0 is the null symbol. One call visits at most
    /// `max_version_entries` version entries. A caller that reads many
    /// symbols walks the table with `iterator`, whose lookups share the
    /// `max_version_lookup_steps` budget.
    pub fn get(self: SymbolTable, index: u32) Error!Symbol {
        return self.getCounted(index, null);
    }

    /// `get`, adding the version entries visited to `total` and returning
    /// `error.LimitExceeded` once it passes `max_version_lookup_steps`.
    fn getCounted(self: SymbolTable, index: u32, total: ?*u64) Error!Symbol {
        if (index >= self.count) return error.Malformed;
        const img = self.image;
        const b = self.entries;
        const at = @as(u64, index) * img.symbolSize();
        const name_off = try img.read(b, at, u32);
        var info: u8 = undefined;
        var other: u8 = undefined;
        var shndx: u16 = undefined;
        var value: u64 = undefined;
        var size: u64 = undefined;
        switch (img.class) {
            .elf64 => {
                info = try img.read(b, at + 4, u8);
                other = try img.read(b, at + 5, u8);
                shndx = try img.read(b, at + 6, u16);
                value = try img.read(b, at + 8, u64);
                size = try img.read(b, at + 16, u64);
            },
            .elf32 => {
                value = try img.read(b, at + 4, u32);
                size = try img.read(b, at + 8, u32);
                info = try img.read(b, at + 12, u8);
                other = try img.read(b, at + 13, u8);
                shndx = try img.read(b, at + 14, u16);
            },
        }
        const defined = shndx != shn_undef;
        var version: ?SymbolVersion = null;
        if (self.versym) |vs| {
            const raw = try img.read(vs, @as(u64, index) * 2, u16);
            version = try self.resolveVersion(raw, defined, total);
        }
        return .{
            .index = index,
            .name = try stringIn(self.strtab, name_off),
            .kind = @fromBackingInt(@intCast(info & 0xf)),
            .binding = @fromBackingInt(@intCast(info >> 4)),
            .visibility = @fromBackingInt(@intCast(other & 3)),
            .defined = defined,
            .shndx = shndx,
            .value = value,
            .size = size,
            .version = version,
        };
    }

    /// All symbols after the null symbol.
    pub fn iterator(self: SymbolTable) SymbolIter {
        return .{ .table = self, .index = 1 };
    }

    fn resolveVersion(self: SymbolTable, raw: u16, defined: bool, total: ?*u64) Error!SymbolVersion {
        const idx = raw & 0x7fff;
        var v: SymbolVersion = .{ .index = idx, .hidden = raw & 0x8000 != 0, .name = null, .file = null };
        if (idx <= 1) return v;
        var steps: usize = 0;
        if (defined) {
            var it = self.defs;
            while (try it.next()) |d| {
                steps += 1;
                if (steps > max_version_entries) return error.LimitExceeded;
                try countLookupStep(total);
                if (d.index == idx) {
                    v.name = d.name;
                    break;
                }
            }
        } else {
            var it = self.needs;
            outer: while (try it.next()) |n| {
                var ait = n.versions();
                while (try ait.next()) |a| {
                    steps += 1;
                    if (steps > max_version_entries) return error.LimitExceeded;
                    try countLookupStep(total);
                    if (a.index == idx) {
                        v.name = a.name;
                        v.file = n.file;
                        break :outer;
                    }
                }
            }
        }
        return v;
    }
};

fn countLookupStep(total: ?*u64) Error!void {
    const t = total orelse return;
    t.* += 1;
    if (t.* > max_version_lookup_steps) return error.LimitExceeded;
}

/// Walks a symbol table from index 1.
pub const SymbolIter = struct {
    table: SymbolTable,
    index: u32,
    /// The version entries the lookups of this walk have visited. Past
    /// `max_version_lookup_steps`, `next` is `error.LimitExceeded`.
    version_steps: u64 = 0,

    pub fn next(self: *SymbolIter) Error!?Symbol {
        if (self.index >= self.table.count) return null;
        defer self.index += 1;
        return try self.table.getCounted(self.index, &self.version_steps);
    }
};

/// One `DT_VERDEF` entry.
pub const VersionDef = struct {
    /// `vd_ndx`, the index `DT_VERSYM` refers to.
    index: u16,
    /// `VER_FLG_BASE`: the entry names the file itself.
    base: bool,
    /// `VER_FLG_WEAK`.
    weak: bool,
    /// The first name of the entry.
    name: []const u8,
    hash: u32,
};

/// Walks `DT_VERDEF`, at most `DT_VERDEFNUM` entries. An iterator copied
/// before use starts again.
pub const VersionDefIter = struct {
    image: Image,
    range: []const u8 = &.{},
    strtab: []const u8 = &.{},
    remaining: u32 = 0,
    pos: u64 = 0,
    failure: ?Error = null,

    pub fn next(self: *VersionDefIter) Error!?VersionDef {
        if (self.failure) |e| return e;
        if (self.remaining == 0) return null;
        self.remaining -= 1;
        const img = self.image;
        const r = self.range;
        const at = self.pos;
        if (at > r.len) return error.Truncated;
        const flags = try img.read(r, at + 2, u16);
        const ndx = try img.read(r, at + 4, u16);
        const cnt = try img.read(r, at + 6, u16);
        const hash = try img.read(r, at + 8, u32);
        const aux = try img.read(r, at + 12, u32);
        const next_off = try img.read(r, at + 16, u32);
        if (cnt == 0) return error.Malformed;
        const aux_at = std.math.add(u64, at, aux) catch return error.Truncated;
        const name = try stringIn(self.strtab, try img.read(r, aux_at, u32));
        if (next_off == 0) {
            self.remaining = 0;
        } else {
            self.pos = std.math.add(u64, at, next_off) catch return error.Truncated;
        }
        return .{
            .index = ndx,
            .base = flags & ver_flg_base != 0,
            .weak = flags & ver_flg_weak != 0,
            .name = name,
            .hash = hash,
        };
    }
};

/// One `DT_VERNEED` entry: a library and the versions needed from it.
pub const VersionNeed = struct {
    image: Image,
    range: []const u8,
    strtab: []const u8,
    /// The library name (`vn_file`).
    file: []const u8,
    count: u16,
    aux_pos: u64,

    /// The versions needed from `file`.
    pub fn versions(self: VersionNeed) VersionNeededIter {
        return .{
            .image = self.image,
            .range = self.range,
            .strtab = self.strtab,
            .remaining = self.count,
            .pos = self.aux_pos,
        };
    }
};

/// One needed version of a library.
pub const VersionNeeded = struct {
    /// `vna_other`, the index `DT_VERSYM` refers to.
    index: u16,
    weak: bool,
    name: []const u8,
    hash: u32,
};

/// Walks the versions needed from one library.
pub const VersionNeededIter = struct {
    image: Image,
    range: []const u8,
    strtab: []const u8,
    remaining: u16,
    pos: u64,

    pub fn next(self: *VersionNeededIter) Error!?VersionNeeded {
        if (self.remaining == 0) return null;
        self.remaining -= 1;
        const img = self.image;
        const r = self.range;
        const at = self.pos;
        if (at > r.len) return error.Truncated;
        const hash = try img.read(r, at, u32);
        const flags = try img.read(r, at + 4, u16);
        const other = try img.read(r, at + 6, u16);
        const name_off = try img.read(r, at + 8, u32);
        const next_off = try img.read(r, at + 12, u32);
        const name = try stringIn(self.strtab, name_off);
        if (next_off == 0) {
            self.remaining = 0;
        } else {
            self.pos = std.math.add(u64, at, next_off) catch return error.Truncated;
        }
        return .{ .index = other, .weak = flags & ver_flg_weak != 0, .name = name, .hash = hash };
    }
};

/// Walks `DT_VERNEED`, at most `DT_VERNEEDNUM` entries.
pub const VersionNeedIter = struct {
    image: Image,
    range: []const u8 = &.{},
    strtab: []const u8 = &.{},
    remaining: u32 = 0,
    pos: u64 = 0,
    failure: ?Error = null,

    pub fn next(self: *VersionNeedIter) Error!?VersionNeed {
        if (self.failure) |e| return e;
        if (self.remaining == 0) return null;
        self.remaining -= 1;
        const img = self.image;
        const r = self.range;
        const at = self.pos;
        if (at > r.len) return error.Truncated;
        const cnt = try img.read(r, at + 2, u16);
        const file_off = try img.read(r, at + 4, u32);
        const aux = try img.read(r, at + 8, u32);
        const next_off = try img.read(r, at + 12, u32);
        const file = try stringIn(self.strtab, file_off);
        const aux_at = std.math.add(u64, at, aux) catch return error.Truncated;
        if (next_off == 0) {
            self.remaining = 0;
        } else {
            self.pos = std.math.add(u64, at, next_off) catch return error.Truncated;
        }
        return .{
            .image = img,
            .range = r,
            .strtab = self.strtab,
            .file = file,
            .count = cnt,
            .aux_pos = aux_at,
        };
    }
};

/// One note: its owner name (the trailing NUL removed), type and payload.
pub const Note = struct {
    name: []const u8,
    kind: u32,
    desc: []const u8,
};

/// Walks the notes of one byte range. `alignment` pads the name and the
/// payload of each note: 4, or 8 for the 64-bit `.note.gnu.property`.
pub const NoteReader = struct {
    image: Image,
    buf: []const u8,
    alignment: u64,
    pos: u64 = 0,
    seen: usize = 0,

    pub fn next(self: *NoteReader) Error!?Note {
        if (self.pos >= self.buf.len or self.buf.len - self.pos < 12) return null;
        if (self.seen >= max_notes) return error.LimitExceeded;
        self.seen += 1;
        const img = self.image;
        const namesz = try img.read(self.buf, self.pos, u32);
        const descsz = try img.read(self.buf, self.pos + 4, u32);
        const kind = try img.read(self.buf, self.pos + 8, u32);
        var name = try sliceOf(self.buf, self.pos + 12, namesz);
        const desc_at = self.pos + std.mem.alignForward(u64, 12 + @as(u64, namesz), self.alignment);
        const desc = try sliceOf(self.buf, desc_at, descsz);
        self.pos = std.mem.alignForward(u64, desc_at + descsz, self.alignment);
        if (name.len > 0 and name[name.len - 1] == 0) name = name[0 .. name.len - 1];
        return .{ .name = name, .kind = kind, .desc = desc };
    }
};

/// Walks the notes of every `PT_NOTE` segment, or of every `SHT_NOTE`
/// section when `use_sections` is set.
pub const NoteIter = struct {
    image: Image,
    use_sections: bool,
    index: usize = 0,
    reader: ?NoteReader = null,

    pub fn next(self: *NoteIter) Error!?Note {
        while (true) {
            if (self.reader) |*r| {
                if (try r.next()) |n| return n;
                self.reader = null;
            }
            self.reader = try self.openNext() orelse return null;
        }
    }

    fn openNext(self: *NoteIter) Error!?NoteReader {
        const img = self.image;
        if (self.use_sections) {
            if (img.shoff == 0) return null;
            if (img.shnum > max_section_headers) return error.LimitExceeded;
            while (self.index < img.shnum) {
                const s = try img.sectionHeader(self.index);
                self.index += 1;
                if (s.kind != sht_note) continue;
                return .{
                    .image = img,
                    .buf = try sliceOf(img.bytes, s.offset, s.size),
                    .alignment = if (s.addralign == 8) 8 else 4,
                };
            }
            return null;
        }
        while (self.index < img.phnum) {
            const ph = try img.programHeader(self.index);
            self.index += 1;
            if (ph.kind != pt.note) continue;
            return .{
                .image = img,
                .buf = try sliceOf(img.bytes, ph.offset, ph.filesz),
                .alignment = if (ph.alignment == 8) 8 else 4,
            };
        }
        return null;
    }
};

/// The GNU properties this module decodes. A field is null when the file
/// does not carry the property. The x86 fields apply to `em.x86` and
/// `em.x86_64`, the AArch64 field to `em.aarch64`.
pub const Properties = struct {
    /// `GNU_PROPERTY_X86_ISA_1_NEEDED`.
    x86_isa_1_needed: ?u32 = null,
    /// `GNU_PROPERTY_X86_ISA_1_USED`.
    x86_isa_1_used: ?u32 = null,
    /// `GNU_PROPERTY_X86_FEATURE_1_AND`: see `x86_feature_1`.
    x86_feature_1_and: ?u32 = null,
    /// `GNU_PROPERTY_X86_FEATURE_2_NEEDED`.
    x86_feature_2_needed: ?u32 = null,
    /// `GNU_PROPERTY_X86_FEATURE_2_USED`.
    x86_feature_2_used: ?u32 = null,
    /// `GNU_PROPERTY_AARCH64_FEATURE_1_AND`: see `aarch64_feature_1`.
    aarch64_feature_1_and: ?u32 = null,

    fn add(self: *Properties, img: Image, n: Note) Error!void {
        if (n.kind != nt_gnu_property_type_0 or !std.mem.eql(u8, n.name, "GNU")) return;
        const a: u64 = if (img.class == .elf64) 8 else 4;
        var pos: u64 = 0;
        var seen: usize = 0;
        while (pos + 8 <= n.desc.len) {
            if (seen >= max_properties) return error.LimitExceeded;
            seen += 1;
            const kind = try img.read(n.desc, pos, u32);
            const datasz = try img.read(n.desc, pos + 4, u32);
            const data = try sliceOf(n.desc, pos + 8, datasz);
            if (datasz >= 4) {
                const v = try img.read(data, 0, u32);
                switch (img.machine) {
                    em.x86, em.x86_64 => switch (kind) {
                        0xc0000002 => self.x86_feature_1_and = v,
                        0xc0008002 => self.x86_isa_1_needed = v,
                        0xc0010002 => self.x86_isa_1_used = v,
                        0xc0008001 => self.x86_feature_2_needed = v,
                        0xc0010001 => self.x86_feature_2_used = v,
                        else => {},
                    },
                    em.aarch64 => if (kind == 0xc0000000) {
                        self.aarch64_feature_1_and = v;
                    },
                    else => {},
                }
            }
            pos += 8 + std.mem.alignForward(u64, datasz, a);
        }
    }
};

/// The copy relocation type of `machine`, or null for a machine this
/// module does not cover. Covered: i386 and x86-64 (`R_386_COPY`,
/// `R_X86_64_COPY`, 5), AArch64 (`R_AARCH64_COPY`, 1024), ARM
/// (`R_ARM_COPY`, 20), PowerPC and PowerPC64 (`R_PPC_COPY`,
/// `R_PPC64_COPY`, 19), RISC-V (`R_RISCV_COPY`, 4) and s390 and s390x
/// (`R_390_COPY`, 9).
pub fn copyRelocationType(machine: u16) ?u32 {
    return switch (machine) {
        em.x86, em.x86_64 => 5,
        em.aarch64 => 1024,
        em.arm => 20,
        em.ppc, em.ppc64 => 19,
        em.riscv => 4,
        em.s390 => 9,
        else => null,
    };
}

/// A copy relocation: the executable holds its own copy of a data object of
/// a shared library. The size of that copy was fixed when the executable
/// was linked.
pub const CopyReloc = struct {
    symbol_index: u32,
    name: []const u8,
    /// `r_offset`: where the copy lives.
    offset: u64,
    /// `st_size` of the symbol in the executable's symbol table: the size
    /// of the copy.
    size: u64,
};

/// Walks the copy relocations of `DT_RELA` and then `DT_REL`, or of the
/// relocation sections linked to `.dynsym` for an item whose dynamic tag is
/// absent.
pub const CopyRelocIter = struct {
    image: Image,
    syms: SymbolTable,
    rela: []const u8 = &.{},
    rel: []const u8 = &.{},
    rela_ent: u64 = 1,
    rel_ent: u64 = 1,
    copy_type: u32,
    cur: []const u8 = &.{},
    cur_ent: u64 = 1,
    pos: u64 = 0,
    /// 0: `DT_RELA`, 1: `DT_REL`, 2: relocation sections, 3: done.
    stage: u8 = 0,
    sections: bool = false,
    sec_rela: bool = false,
    sec_rel: bool = false,
    dynsym_index: u32 = 0,
    sec_index: usize = 0,
    total: u64 = 0,
    /// The version entries the symbol lookups of this walk have visited.
    /// Past `max_version_lookup_steps`, `next` is `error.LimitExceeded`.
    version_steps: u64 = 0,

    fn advance(self: *CopyRelocIter) Error!bool {
        self.pos = 0;
        self.cur = &.{};
        self.cur_ent = 1;
        switch (self.stage) {
            0 => {
                self.stage = 1;
                self.cur = self.rela;
                self.cur_ent = self.rela_ent;
                return true;
            },
            1 => {
                self.stage = if (self.sections) 2 else 3;
                self.cur = self.rel;
                self.cur_ent = self.rel_ent;
                return true;
            },
            2 => {
                const img = self.image;
                while (self.sec_index < img.shnum) {
                    const s = try img.sectionHeader(self.sec_index);
                    self.sec_index += 1;
                    if (s.link != self.dynsym_index) continue;
                    if (!((s.kind == sht_rela and self.sec_rela) or (s.kind == sht_rel and self.sec_rel))) continue;
                    const wide = img.class == .elf64;
                    const min: u64 = if (s.kind == sht_rela) (if (wide) 24 else 12) else (if (wide) 16 else 8);
                    const ent = if (s.entsize == 0) min else s.entsize;
                    if (ent < min) return error.Malformed;
                    const table = try sliceOf(img.bytes, s.offset, s.size);
                    self.total += table.len / ent;
                    if (self.total > max_relocations) return error.LimitExceeded;
                    self.cur = table;
                    self.cur_ent = ent;
                    return true;
                }
                self.stage = 3;
                return false;
            },
            else => return false,
        }
    }

    pub fn next(self: *CopyRelocIter) Error!?CopyReloc {
        const img = self.image;
        const wide = img.class == .elf64;
        while (true) {
            if (self.cur_ent > self.cur.len or self.cur.len - self.pos < self.cur_ent) {
                if (!try self.advance()) return null;
                continue;
            }
            const table = self.cur;
            const at = self.pos;
            self.pos += self.cur_ent;
            const offset = try img.word(table, at);
            const info = try img.word(table, at + img.wordSize());
            const sym: u64 = if (wide) info >> 32 else info >> 8;
            const kind: u64 = if (wide) info & 0xffffffff else info & 0xff;
            if (kind != self.copy_type) continue;
            if (sym >= self.syms.count) return error.Malformed;
            const s = try self.syms.getCounted(@intCast(sym), &self.version_steps);
            return .{ .symbol_index = s.index, .name = s.name, .offset = offset, .size = s.size };
        }
    }
};

// ---- interface and diff -------------------------------------------------

/// The classes of symbol `diff` compares.
pub const ExportKind = enum { func, object, tls, ifunc };

/// One exported symbol of a library.
pub const ExportedSymbol = struct {
    name: []const u8,
    kind: ExportKind,
    size: u64,
    /// Symbol version name from `SHT_GNU_versym`/`SHT_GNU_verdef`, or null
    /// for unversioned (`VER_NDX_GLOBAL`) symbols.
    version: ?[]const u8 = null,
    /// True when the `VERSYM_HIDDEN` (0x8000) compat-binding bit is set
    /// (`foo@VER` rather than default `foo@@VER`).
    hidden: bool = false,
};

/// What a shared library exports: its defined global and weak symbols of
/// default or protected visibility, the version definitions other than the
/// base one (which names the file), and its soname. The names point into
/// the file bytes that `Image.interface` read.
pub const Interface = struct {
    soname: ?[]const u8,
    symbols: []const ExportedSymbol,
    versions: []const []const u8,

    pub fn deinit(self: Interface, gpa: Allocator) void {
        gpa.free(self.symbols);
        gpa.free(self.versions);
    }
};

/// A data symbol whose size differs between two interfaces.
pub const Resized = struct { name: []const u8, old: u64, new: u64 };

/// A versioned symbol (`name@version`) exported by `old` that `new` no longer
/// provides at that version node (dropped or moved to another version).
pub const VersionedSymbol = struct { name: []const u8, version: []const u8 };

/// A symbol whose ELF type class changed incompatibly between `old` and `new`
/// (`func <-> object/tls` or `object <-> tls`; `func <-> ifunc` is compatible).
pub const ChangedKind = struct {
    name: []const u8,
    version: ?[]const u8 = null,
    old: ExportKind,
    new: ExportKind,
};

/// What `diff` found. All lists are sorted by name (and version).
pub const Diff = struct {
    /// Unversioned symbols the old interface exports and the new one does not.
    missing_symbols: []const []const u8,
    /// Versioned symbols (`name@version`) the old interface exports and the
    /// new one lacks at that exact version node.
    missing_versioned_symbols: []const VersionedSymbol = &.{},
    /// Object and TLS symbols whose size changed.
    resized_objects: []const Resized,
    /// Symbols whose type class changed incompatibly (`func` vs `object`/`tls`).
    changed_kinds: []const ChangedKind = &.{},
    /// Version definitions the old interface has and the new one lacks.
    missing_versions: []const []const u8,

    pub fn clean(self: Diff) bool {
        return self.missing_symbols.len == 0 and
            self.missing_versioned_symbols.len == 0 and
            self.resized_objects.len == 0 and
            self.changed_kinds.len == 0 and
            self.missing_versions.len == 0;
    }

    pub fn deinit(self: Diff, gpa: Allocator) void {
        gpa.free(self.missing_symbols);
        gpa.free(self.missing_versioned_symbols);
        gpa.free(self.resized_objects);
        gpa.free(self.changed_kinds);
        gpa.free(self.missing_versions);
    }
};

fn lessText(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.lessThan(u8, x, y);
}

fn lessResized(_: void, x: Resized, y: Resized) bool {
    return std.mem.lessThan(u8, x.name, y.name);
}

fn lessVersioned(_: void, x: VersionedSymbol, y: VersionedSymbol) bool {
    const o = std.mem.order(u8, x.name, y.name);
    if (o != .eq) return o == .lt;
    return std.mem.lessThan(u8, x.version, y.version);
}

fn lessChangedKind(_: void, x: ChangedKind, y: ChangedKind) bool {
    const o = std.mem.order(u8, x.name, y.name);
    if (o != .eq) return o == .lt;
    return std.mem.lessThan(u8, x.version orelse "", y.version orelse "");
}

/// True when `old_k` and `new_k` are ABI-compatible ELF symbol kinds.
/// `func` and `ifunc` are interchangeable to callers; `object` and `tls` are not.
pub fn kindsCompatible(old_k: ExportKind, new_k: ExportKind) bool {
    if (old_k == new_k) return true;
    return (old_k == .func and new_k == .ifunc) or (old_k == .ifunc and new_k == .func);
}

const SymKey = struct {
    name: []const u8,
    version: ?[]const u8,
};

const SymKeyContext = struct {
    pub fn hash(_: SymKeyContext, k: SymKey) u64 {
        var h = std.hash.Wyhash.init(0);
        h.update(k.name);
        h.update("\x00");
        if (k.version) |v| h.update(v);
        return h.final();
    }
    pub fn eql(_: SymKeyContext, a: SymKey, b: SymKey) bool {
        if (!std.mem.eql(u8, a.name, b.name)) return false;
        if (a.version == null and b.version == null) return true;
        if (a.version == null or b.version == null) return false;
        return std.mem.eql(u8, a.version.?, b.version.?);
    }
};

fn hasName(list: []const []const u8, name: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, name)) return true;
    return false;
}

/// What a consumer built against `old` loses when `new` replaces it:
/// - unversioned symbols that `new` no longer exports (either unversioned or as
///   a non-hidden default `@@VER` binding, matching GNU `ld.so`);
/// - versioned symbols (`name@VER`) whose exact `(name, version)` binding is
///   missing from `new` (including symbols moved to a newer version node or
///   dropped compat bindings);
/// - object and TLS symbols whose size changed (a copy relocation fixes an
///   object's size when the consumer is linked);
/// - symbols whose type class changed incompatibly (`func <-> object/tls` or
///   `object <-> tls`; `func <-> ifunc` is compatible);
/// - version definitions `new` lacks.
///
/// Multi-versioned symbols (`foo@V1` and `foo@@V2`) are keyed by `(name, version)`
/// so compat bindings never clobber default bindings. Results are allocated with `gpa`.
pub fn diff(gpa: Allocator, old: Interface, new: Interface) Allocator.Error!Diff {
    var versioned_new: std.HashMapUnmanaged(SymKey, ExportedSymbol, SymKeyContext, 80) = .empty;
    defer versioned_new.deinit(gpa);
    var default_new: std.StringHashMapUnmanaged(ExportedSymbol) = .empty;
    defer default_new.deinit(gpa);

    for (new.symbols) |s| {
        if (s.version) |v| {
            try versioned_new.put(gpa, .{ .name = s.name, .version = v }, s);
            if (!s.hidden) {
                // Non-hidden `@@VER` can satisfy an unversioned reference in GNU ld.so;
                // prefer an explicit unversioned symbol if already present.
                const gop = try default_new.getOrPut(gpa, s.name);
                if (!gop.found_existing or gop.value_ptr.version != null) {
                    gop.value_ptr.* = s;
                }
            }
        } else {
            try default_new.put(gpa, s.name, s);
        }
    }

    var seen: std.HashMapUnmanaged(SymKey, void, SymKeyContext, 80) = .empty;
    defer seen.deinit(gpa);
    var missing: std.ArrayList([]const u8) = .empty;
    errdefer missing.deinit(gpa);
    var missing_ver: std.ArrayList(VersionedSymbol) = .empty;
    errdefer missing_ver.deinit(gpa);
    var resized: std.ArrayList(Resized) = .empty;
    errdefer resized.deinit(gpa);
    var changed_kinds: std.ArrayList(ChangedKind) = .empty;
    errdefer changed_kinds.deinit(gpa);

    for (old.symbols) |s| {
        const key: SymKey = .{ .name = s.name, .version = s.version };
        if ((try seen.fetchPut(gpa, key, {})) != null) continue;

        const now: ExportedSymbol = if (s.version) |v| blk: {
            break :blk versioned_new.get(.{ .name = s.name, .version = v }) orelse {
                try missing_ver.append(gpa, .{ .name = s.name, .version = v });
                continue;
            };
        } else blk: {
            break :blk default_new.get(s.name) orelse {
                try missing.append(gpa, s.name);
                continue;
            };
        };

        if (!kindsCompatible(s.kind, now.kind)) {
            try changed_kinds.append(gpa, .{
                .name = s.name,
                .version = s.version,
                .old = s.kind,
                .new = now.kind,
            });
        } else if ((s.kind == .object or s.kind == .tls) and now.size != s.size) {
            try resized.append(gpa, .{ .name = s.name, .old = s.size, .new = now.size });
        }
    }

    var lost: std.ArrayList([]const u8) = .empty;
    errdefer lost.deinit(gpa);
    for (old.versions) |v| {
        if (!hasName(new.versions, v) and !hasName(lost.items, v)) try lost.append(gpa, v);
    }

    std.mem.sort([]const u8, missing.items, {}, lessText);
    std.mem.sort(VersionedSymbol, missing_ver.items, {}, lessVersioned);
    std.mem.sort(Resized, resized.items, {}, lessResized);
    std.mem.sort(ChangedKind, changed_kinds.items, {}, lessChangedKind);
    std.mem.sort([]const u8, lost.items, {}, lessText);

    const m = try missing.toOwnedSlice(gpa);
    errdefer gpa.free(m);
    const mv = try missing_ver.toOwnedSlice(gpa);
    errdefer gpa.free(mv);
    const r = try resized.toOwnedSlice(gpa);
    errdefer gpa.free(r);
    const ck = try changed_kinds.toOwnedSlice(gpa);
    errdefer gpa.free(ck);
    return .{
        .missing_symbols = m,
        .missing_versioned_symbols = mv,
        .resized_objects = r,
        .changed_kinds = ck,
        .missing_versions = try lost.toOwnedSlice(gpa),
    };
}

// ---- resolver -------------------------------------------------------------

/// Where `resolveNeeded` found a directory.
pub const Source = enum { rpath, inherited_rpath, ld_library_path, runpath, default };

/// The directories the loader searches for the dependencies of one object,
/// each list in order and with `$ORIGIN` already expanded by the caller.
///
/// The order is that of ld.so(8): `DT_RPATH` of the object, then the
/// `DT_RPATH` of the objects that loaded it up to the executable
/// (`inherited_rpath`, nearest first; an ancestor's `DT_RPATH` applies to
/// the whole dependency tree below it, unless that ancestor also has
/// `DT_RUNPATH`, which the caller leaves out), then `LD_LIBRARY_PATH`, then `DT_RUNPATH` of the object (which applies to
/// its direct dependencies only, never to theirs), then the default
/// directories. An object with `DT_RUNPATH` searches no `DT_RPATH` at all,
/// neither its own nor an inherited one. The cache `ld.so.cache` has no
/// place here: the caller's `defaults` may list what it holds.
pub const SearchPaths = struct {
    /// `DT_RPATH` entries, or null when the object has none. Ignored when
    /// `runpath` is non-null.
    rpath: ?[]const []const u8 = null,
    /// `DT_RUNPATH` entries, or null when the object has none. A present
    /// but empty list still disables `rpath`.
    runpath: ?[]const []const u8 = null,
    /// `DT_RPATH` entries of the loading objects, nearest first. Ignored
    /// when `runpath` is non-null.
    inherited_rpath: []const []const u8 = &.{},
    ld_library_path: []const []const u8 = &.{},
    defaults: []const []const u8 = &.{},
};

/// The directory that holds a library, and which list it came from.
pub const Resolution = struct { dir: []const u8, source: Source };

/// The first directory of `paths`, in loader order, for which
/// `holds(ctx, dir, soname)` is true; null when none holds `soname`. A name
/// that contains a slash is a path, not searched, and gives null. The
/// function does no file system access: `holds` is the caller's probe.
pub fn resolveNeeded(
    soname: []const u8,
    paths: SearchPaths,
    ctx: anytype,
    comptime holds: fn (@TypeOf(ctx), []const u8, []const u8) bool,
) ?Resolution {
    if (std.mem.findScalar(u8, soname, '/') != null) return null;
    if (paths.runpath == null) {
        if (paths.rpath) |list| for (list) |d| if (holds(ctx, d, soname)) return .{ .dir = d, .source = .rpath };
        for (paths.inherited_rpath) |d| if (holds(ctx, d, soname)) return .{ .dir = d, .source = .inherited_rpath };
    }
    for (paths.ld_library_path) |d| if (holds(ctx, d, soname)) return .{ .dir = d, .source = .ld_library_path };
    if (paths.runpath) |list| for (list) |d| if (holds(ctx, d, soname)) return .{ .dir = d, .source = .runpath };
    for (paths.defaults) |d| if (holds(ctx, d, soname)) return .{ .dir = d, .source = .default };
    return null;
}

/// `resolveNeeded` for each name of `needed`, into `out[0..needed.len]`.
pub fn resolveAll(
    out: []?Resolution,
    needed: []const []const u8,
    paths: SearchPaths,
    ctx: anytype,
    comptime holds: fn (@TypeOf(ctx), []const u8, []const u8) bool,
) error{OutputTooSmall}!void {
    if (out.len < needed.len) return error.OutputTooSmall;
    for (needed, 0..) |name, i| out[i] = resolveNeeded(name, paths, ctx, holds);
}

// ---- mapping a file ---------------------------------------------------------

/// The errors of `mapFile`: `TooBig` for a file over the caller's limit or
/// over the address space.
pub const MapError = sys.Error || Allocator.Error || error{TooBig};

/// How `mapFileWith` gets the bytes.
pub const MapMethod = enum {
    /// mmap(2), read-only and private; read(2) into memory when the call
    /// fails (a file system that does not support mmap).
    mmap,
    /// pread(2) into memory.
    read,
};

/// The bytes of a file and what releases them.
pub const Mapped = struct {
    bytes: []const u8,
    how: union(enum) {
        empty,
        mapped,
        owned: struct { gpa: Allocator, len: usize },
    },

    /// Release the bytes: munmap or free. `bytes` is invalid after it.
    pub fn deinit(self: Mapped) void {
        switch (self.how) {
            .empty => {},
            .mapped => _ = linux.munmap(self.bytes.ptr, self.bytes.len),
            .owned => |o| o.gpa.free(@constCast(self.bytes.ptr[0..o.len])),
        }
    }

    /// True when the bytes are a mapping and not a copy.
    pub fn isMapped(self: Mapped) bool {
        return switch (self.how) {
            .mapped => true,
            else => false,
        };
    }
};

/// The whole regular file open on `fd`, read-only, as `mapFileWith` with
/// `.mmap`. A file of more than `limit` bytes is `error.TooBig`; a file that
/// is not regular is `error.NotRegularFile`. A file that another process
/// shortens while it is mapped can make a read fault; the reader does not
/// guard against that.
pub fn mapFile(gpa: Allocator, fd: sys.fd_t, limit: usize) MapError!Mapped {
    return mapFileWith(gpa, fd, limit, .mmap);
}

/// `mapFile` with the method named.
pub fn mapFileWith(gpa: Allocator, fd: sys.fd_t, limit: usize, method: MapMethod) MapError!Mapped {
    const st = try fsx.fstat(fd);
    if (!st.isReg()) return error.NotRegularFile;
    const len = std.math.cast(usize, st.size) orelse return error.TooBig;
    if (len > limit) return error.TooBig;
    if (len == 0) return .{ .bytes = &.{}, .how = .empty };
    if (method == .mmap) {
        const rc = linux.mmap(null, len, .{ .READ = true }, .{ .TYPE = .PRIVATE }, fd, 0);
        if (linux.errno(rc) == .SUCCESS) {
            const p: [*]const u8 = @ptrFromInt(rc);
            return .{ .bytes = p[0..len], .how = .mapped };
        }
    }
    const buf = try gpa.alloc(u8, len);
    errdefer gpa.free(buf);
    var done: usize = 0;
    while (done < len) {
        const off: linux.off_t = @intCast(done);
        const n = try sys.call(linux.pread, .{ fd, buf[done..].ptr, len - done, off });
        if (n == 0) break;
        done += n;
    }
    return .{ .bytes = buf[0..done], .how = .{ .owned = .{ .gpa = gpa, .len = len } } };
}

fn testPut(buf: []u8, off: usize, comptime T: type, v: T) void {
    std.mem.writeInt(T, buf[off..][0..@sizeOf(T)], v, .little);
}

const TestFill = struct { at: usize, bytes: []const u8 };

fn testElf64(phdrs: []const [56]u8, fill: []const TestFill) ![]u8 {
    const gpa = std.testing.allocator;
    var len: usize = 64 + phdrs.len * 56;
    for (fill) |part| len = @max(len, part.at + part.bytes.len);
    const buf = try gpa.alloc(u8, len);
    @memset(buf, 0);
    @memcpy(buf[0..4], "\x7fELF");
    buf[4] = 2;
    buf[5] = 1;
    buf[6] = 1;
    testPut(buf, 16, u16, 3);
    testPut(buf, 18, u16, 62);
    testPut(buf, 20, u32, 1);
    testPut(buf, 32, u64, 64);
    testPut(buf, 52, u16, 64);
    testPut(buf, 54, u16, 56);
    testPut(buf, 56, u16, @intCast(phdrs.len));
    for (phdrs, 0..) |ph, i| @memcpy(buf[64 + i * 56 ..][0..56], &ph);
    for (fill) |part| @memcpy(buf[part.at..][0..part.bytes.len], part.bytes);
    return buf;
}

fn testPhdr(kind: u32, off: u64, vaddr: u64, filesz: u64) [56]u8 {
    var ph: [56]u8 = @splat(0);
    testPut(&ph, 0, u32, kind);
    testPut(&ph, 4, u32, 5);
    testPut(&ph, 8, u64, off);
    testPut(&ph, 16, u64, vaddr);
    testPut(&ph, 24, u64, vaddr);
    testPut(&ph, 32, u64, filesz);
    testPut(&ph, 40, u64, filesz);
    testPut(&ph, 48, u64, 0x1000);
    return ph;
}

test "overlapping file-backed PT_LOAD ranges are malformed" {
    const gpa = std.testing.allocator;
    const pad = [_]TestFill{.{ .at = 0x2a0, .bytes = "" }};
    const both = try testElf64(&.{
        testPhdr(pt.load, 0x200, 0x400000, 32),
        testPhdr(pt.load, 0x280, 0x400000, 32),
    }, &pad);
    defer gpa.free(both);
    const overlap = try Image.parse(both);
    try std.testing.expectError(error.Malformed, overlap.vaddrToOffset(0x400000, 8));
    try std.testing.expectError(error.Malformed, overlap.rangeFrom(0x400000));

    const one = try testElf64(&.{
        testPhdr(pt.load, 0x200, 0x400000, 32),
    }, &pad);
    defer gpa.free(one);
    const img = try Image.parse(one);
    try std.testing.expectEqual(@as(u64, 0x200), try img.vaddrToOffset(0x400000, 8));

    const partial = try testElf64(&.{
        testPhdr(pt.load, 0x200, 0x400000, 32),
        testPhdr(pt.load, 0x280, 0x400010, 16),
    }, &pad);
    defer gpa.free(partial);
    const cut = try Image.parse(partial);
    try std.testing.expectError(error.Malformed, cut.vaddrToOffset(0x400000, 24));
}

test "PT_DYNAMIC is the PT_LOAD mapping of its virtual address" {
    const gpa = std.testing.allocator;
    var mapped: [32]u8 = @splat(0);
    testPut(&mapped, 0, u64, dt.needed);
    testPut(&mapped, 8, u64, 7);
    var benign: [32]u8 = @splat(0);
    testPut(&benign, 0, u64, dt.needed);
    testPut(&benign, 8, u64, 1);

    const mismatch = try testElf64(&.{
        testPhdr(pt.load, 0x200, 0x400000, 32),
        testPhdr(pt.dynamic, 0x180, 0x400000, 32),
    }, &.{
        .{ .at = 0x180, .bytes = &benign },
        .{ .at = 0x200, .bytes = &mapped },
    });
    defer gpa.free(mismatch);
    const bad = try Image.parse(mismatch);
    try std.testing.expectError(error.Malformed, bad.dynamic());

    const match = try testElf64(&.{
        testPhdr(pt.load, 0x200, 0x400000, 32),
        testPhdr(pt.dynamic, 0x200, 0x400000, 32),
    }, &.{
        .{ .at = 0x200, .bytes = &mapped },
    });
    defer gpa.free(match);
    const ok = try Image.parse(match);
    const dyn = (try ok.dynamic()).?;
    try std.testing.expectEqual(@as(u64, dt.needed), try ok.read(dyn.table, 0, u64));
    try std.testing.expectEqual(@as(u64, 7), try ok.read(dyn.table, 8, u64));
}

test "a GNU hash chain end is one past the last marked symbol" {
    const gpa = std.testing.allocator;
    var chain: [32]u8 = @splat(0);
    testPut(&chain, 0, u32, 1); // nbuckets
    testPut(&chain, 4, u32, 1); // symoffset
    testPut(&chain, 8, u32, 1); // bloom_size
    testPut(&chain, 24, u32, 1); // bucket -> symbol 1
    testPut(&chain, 28, u32, 1); // chain word, low bit set
    const chained = try testElf64(&.{
        testPhdr(pt.load, 0x100, 0x1000, 32),
    }, &.{
        .{ .at = 0x100, .bytes = &chain },
    });
    defer gpa.free(chained);
    const img = try Image.parse(chained);
    const d = Dynamic{
        .image = img,
        .table = &.{},
        .count = 0,
        .strtab = error.Malformed,
        .gnu_hash = 0x1000,
    };
    try std.testing.expectEqual(@as(?u32, 2), try d.gnuHashCount());
}
