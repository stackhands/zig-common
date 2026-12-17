//! Tests of elfinfo. No compiler runs at test time: `build` writes ELF files
//! of both classes and both byte orders from a `Spec`, with program headers,
//! a dynamic section, dynamic symbols with GNU or SysV hash tables, symbol
//! versions, notes and copy relocations. Every reader is tested on the four
//! class and byte order pairs, then every prefix, every single-byte flip and
//! a seeded set of random corruptions of each file go through all readers.
const std = @import("std");
const elf = @import("elfinfo.zig");
const sys = @import("sys.zig");
const fsx = @import("fsx.zig");
const test_support = @import("test_support.zig");

const testing = std.testing;
const Allocator = std.mem.Allocator;
const Endian = std.builtin.Endian;

// ---- the ELF writer --------------------------------------------------------

const Buf = struct {
    a: Allocator,
    endian: Endian,
    wide: bool,
    list: std.ArrayList(u8) = .empty,

    fn put(self: *Buf, comptime T: type, v: T) !void {
        var tmp: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &tmp, v, self.endian);
        try self.list.appendSlice(self.a, &tmp);
    }

    fn word(self: *Buf, v: u64) !void {
        if (self.wide) try self.put(u64, v) else try self.put(u32, @intCast(v));
    }

    fn bytes(self: *Buf, s: []const u8) !void {
        try self.list.appendSlice(self.a, s);
    }

    fn zeros(self: *Buf, n: usize) !void {
        try self.list.appendNTimes(self.a, 0, n);
    }

    fn padTo(self: *Buf, n: usize) !void {
        std.debug.assert(n >= self.list.items.len);
        try self.zeros(n - self.list.items.len);
    }

    fn alignTo(self: *Buf, al: usize) !void {
        try self.padTo(std.mem.alignForward(usize, self.list.items.len, al));
    }
};

const SymSpec = struct {
    name: []const u8,
    kind: u8 = 2,
    bind: u8 = 1,
    vis: u8 = 0,
    defined: bool = true,
    size: u64 = 0,
    version: ?[]const u8 = null,
    hidden: bool = false,
};

const NeedSpec = struct { file: []const u8, versions: []const []const u8 };
const Prop = struct { kind: u32, value: u32 };
const HashKind = enum { none, gnu, sysv, both };
const RelocKind = enum { rela, rel };

const Spec = struct {
    wide: bool = true,
    endian: Endian = .little,
    machine: u16 = 62,
    e_type: u16 = 3,
    interp: ?[]const u8 = null,
    needed: []const []const u8 = &.{},
    soname: ?[]const u8 = null,
    rpath: ?[]const u8 = null,
    runpath: ?[]const u8 = null,
    flags: ?u64 = null,
    flags_1: ?u64 = null,
    bind_now: bool = false,
    symbols: []const SymSpec = &.{},
    hash: HashKind = .gnu,
    nbuckets: u32 = 3,
    verdefs: []const []const u8 = &.{},
    verneeds: []const NeedSpec = &.{},
    build_id: ?[]const u8 = null,
    props: []const Prop = &.{},
    copy_relocs: []const []const u8 = &.{},
    reloc: RelocKind = .rela,
    reloc_type: ?u32 = null,
    stack: ?u32 = null,
    relro: bool = false,
    sections: bool = false,
    no_phdrs: bool = false,
    extra_dynamic: usize = 0,
    extra_notes: usize = 0,
    sysv_nchain: ?u32 = null,
    verdefnum: ?u64 = null,
    relasz: ?u64 = null,
    /// Leave the version and relocation tags out of the dynamic section.
    omit_dyn_tables: bool = false,
};

fn gnuHash(name: []const u8) u32 {
    var h: u32 = 5381;
    for (name) |c| h = h *% 33 +% c;
    return h;
}

fn lessBucket(nb: u32, x: SymSpec, y: SymSpec) bool {
    return gnuHash(x.name) % nb < gnuHash(y.name) % nb;
}

fn addStr(b: *Buf, s: []const u8) !u32 {
    const off: u32 = @intCast(b.list.items.len);
    try b.bytes(s);
    try b.list.append(b.a, 0);
    return off;
}

fn newBuf(a: Allocator, spec: Spec) Buf {
    return .{ .a = a, .endian = spec.endian, .wide = spec.wide };
}

fn versionIndex(spec: Spec, name: []const u8, defined: bool) u16 {
    if (defined) {
        for (spec.verdefs, 0..) |v, i| if (std.mem.eql(u8, v, name)) return @intCast(2 + i);
        return 1;
    }
    var idx: u16 = @intCast(2 + spec.verdefs.len);
    for (spec.verneeds) |n| {
        for (n.versions) |v| {
            if (std.mem.eql(u8, v, name)) return idx;
            idx += 1;
        }
    }
    return 1;
}

fn place(cur: *usize, len: usize, al: usize) usize {
    cur.* = std.mem.alignForward(usize, cur.*, al);
    const off = cur.*;
    cur.* += len;
    return off;
}

const va_a: u64 = 0x10000;
const va_b: u64 = 0x400000;

fn putPhdr(b: *Buf, kind: u32, flags: u32, off: u64, va: u64, filesz: u64, al: u64) !void {
    if (b.wide) {
        try b.put(u32, kind);
        try b.put(u32, flags);
        try b.put(u64, off);
        try b.put(u64, va);
        try b.put(u64, va);
        try b.put(u64, filesz);
        try b.put(u64, filesz);
        try b.put(u64, al);
    } else {
        try b.put(u32, kind);
        try b.put(u32, @intCast(off));
        try b.put(u32, @intCast(va));
        try b.put(u32, @intCast(va));
        try b.put(u32, @intCast(filesz));
        try b.put(u32, @intCast(filesz));
        try b.put(u32, flags);
        try b.put(u32, @intCast(al));
    }
}

fn putShdr(b: *Buf, name: u32, kind: u32, addr: u64, off: u64, size: u64, link: u32, info: u32, al: u64, entsize: u64) !void {
    try b.put(u32, name);
    try b.put(u32, kind);
    try b.word(if (kind == 11) 2 else 0);
    try b.word(addr);
    try b.word(off);
    try b.word(size);
    try b.put(u32, link);
    try b.put(u32, info);
    try b.word(al);
    try b.word(entsize);
}

/// The bytes of the ELF file `spec` describes, allocated with `gpa`.
fn build(gpa: Allocator, spec: Spec) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const wide = spec.wide;
    const ws: usize = if (wide) 8 else 4;
    const symsz: usize = if (wide) 24 else 16;
    const ehsize: usize = if (wide) 64 else 52;
    const phsz: usize = if (wide) 56 else 32;
    const shsz: usize = if (wide) 64 else 40;
    const base_name = spec.soname orelse "libfix.so.1";
    const dynamic_on = !spec.no_phdrs;

    var str = newBuf(a, spec);
    try str.list.append(a, 0);
    var needed_offs: std.ArrayList(u32) = .empty;
    for (spec.needed) |n| try needed_offs.append(a, try addStr(&str, n));
    const soname_off: ?u32 = if (spec.soname) |s| try addStr(&str, s) else null;
    const rpath_off: ?u32 = if (spec.rpath) |s| try addStr(&str, s) else null;
    const runpath_off: ?u32 = if (spec.runpath) |s| try addStr(&str, s) else null;

    // Symbols: undefined first, then defined ones in bucket order.
    var order: std.ArrayList(SymSpec) = .empty;
    for (spec.symbols) |s| if (!s.defined) try order.append(a, s);
    const n_undef = order.items.len;
    var defs: std.ArrayList(SymSpec) = .empty;
    for (spec.symbols) |s| if (s.defined) try defs.append(a, s);
    if (spec.hash == .gnu or spec.hash == .both) std.mem.sort(SymSpec, defs.items, spec.nbuckets, lessBucket);
    try order.appendSlice(a, defs.items);
    const symoffset: u32 = @intCast(1 + n_undef);
    const nsyms: usize = 1 + order.items.len;

    var symtab = newBuf(a, spec);
    try symtab.zeros(symsz);
    for (order.items) |s| {
        const name_off = try addStr(&str, s.name);
        const info: u8 = (s.bind << 4) | (s.kind & 0xf);
        const shndx: u16 = if (s.defined) 1 else 0;
        const value: u64 = if (s.defined) 0x1000 else 0;
        try symtab.put(u32, name_off);
        if (wide) {
            try symtab.put(u8, info);
            try symtab.put(u8, s.vis);
            try symtab.put(u16, shndx);
            try symtab.put(u64, value);
            try symtab.put(u64, s.size);
        } else {
            try symtab.put(u32, @intCast(value));
            try symtab.put(u32, @intCast(s.size));
            try symtab.put(u8, info);
            try symtab.put(u8, s.vis);
            try symtab.put(u16, shndx);
        }
    }

    const has_versions = spec.verdefs.len > 0 or spec.verneeds.len > 0;
    var versym = newBuf(a, spec);
    if (has_versions) {
        try versym.put(u16, 0);
        for (order.items) |s| {
            var v: u16 = 1;
            if (s.version) |name| v = versionIndex(spec, name, s.defined);
            if (s.hidden) v |= 0x8000;
            try versym.put(u16, v);
        }
    }

    var verdef = newBuf(a, spec);
    if (spec.verdefs.len > 0) {
        const total = spec.verdefs.len + 1;
        for (0..total) |i| {
            const name_off = try addStr(&str, if (i == 0) base_name else spec.verdefs[i - 1]);
            try verdef.put(u16, 1);
            try verdef.put(u16, if (i == 0) 1 else 0);
            try verdef.put(u16, @intCast(i + 1));
            try verdef.put(u16, 1);
            try verdef.put(u32, @intCast(0xabc + i));
            try verdef.put(u32, 20);
            try verdef.put(u32, if (i + 1 == total) 0 else 28);
            try verdef.put(u32, name_off);
            try verdef.put(u32, 0);
        }
    }

    var verneed = newBuf(a, spec);
    var idx: u16 = @intCast(2 + spec.verdefs.len);
    for (spec.verneeds, 0..) |n, k| {
        const file_off = try addStr(&str, n.file);
        try verneed.put(u16, 1);
        try verneed.put(u16, @intCast(n.versions.len));
        try verneed.put(u32, file_off);
        try verneed.put(u32, 16);
        try verneed.put(u32, if (k + 1 == spec.verneeds.len) 0 else @intCast(16 + 16 * n.versions.len));
        for (n.versions, 0..) |v, j| {
            const name_off = try addStr(&str, v);
            try verneed.put(u32, @intCast(0x1234 + j));
            try verneed.put(u16, 0);
            try verneed.put(u16, idx);
            idx += 1;
            try verneed.put(u32, name_off);
            try verneed.put(u32, if (j + 1 == n.versions.len) 0 else 16);
        }
    }

    var gnu = newBuf(a, spec);
    if (spec.hash == .gnu or spec.hash == .both) {
        const nb = spec.nbuckets;
        try gnu.put(u32, nb);
        try gnu.put(u32, symoffset);
        try gnu.put(u32, 1);
        try gnu.put(u32, 6);
        try gnu.word(if (wide) std.math.maxInt(u64) else std.math.maxInt(u32));
        for (0..nb) |bi| {
            var first: u32 = 0;
            for (defs.items, 0..) |s, j| {
                if (gnuHash(s.name) % nb == bi) {
                    first = symoffset + @as(u32, @intCast(j));
                    break;
                }
            }
            try gnu.put(u32, first);
        }
        for (defs.items, 0..) |s, j| {
            const last = j + 1 == defs.items.len or gnuHash(defs.items[j + 1].name) % nb != gnuHash(s.name) % nb;
            try gnu.put(u32, (gnuHash(s.name) & ~@as(u32, 1)) | @intFromBool(last));
        }
    }

    var sysv = newBuf(a, spec);
    if (spec.hash == .sysv or spec.hash == .both) {
        try sysv.put(u32, 1);
        try sysv.put(u32, spec.sysv_nchain orelse @as(u32, @intCast(nsyms)));
        try sysv.put(u32, 0);
        for (0..nsyms) |_| try sysv.put(u32, 0);
    }

    var bid = newBuf(a, spec);
    if (spec.build_id) |id| {
        try bid.put(u32, 4);
        try bid.put(u32, @intCast(id.len));
        try bid.put(u32, 3);
        try bid.bytes("GNU\x00");
        try bid.bytes(id);
        try bid.alignTo(4);
        for (0..spec.extra_notes) |_| {
            try bid.put(u32, 4);
            try bid.put(u32, 0);
            try bid.put(u32, 99);
            try bid.bytes("GNU\x00");
        }
    }
    var prop = newBuf(a, spec);
    if (spec.props.len > 0) {
        const entry: usize = if (wide) 16 else 12;
        try prop.put(u32, 4);
        try prop.put(u32, @intCast(spec.props.len * entry));
        try prop.put(u32, 5);
        try prop.bytes("GNU\x00");
        for (spec.props) |p| {
            try prop.put(u32, p.kind);
            try prop.put(u32, 4);
            try prop.put(u32, p.value);
            if (wide) try prop.zeros(4);
        }
    }

    const copy_type: u32 = spec.reloc_type orelse elf.copyRelocationType(spec.machine) orelse 5;
    var relocs = newBuf(a, spec);
    const rel_has_addend = spec.reloc == .rela;
    for (0..spec.copy_relocs.len + 2) |i| {
        var sym: u64 = 0;
        var kind: u32 = 8;
        if (i >= 1 and i <= spec.copy_relocs.len) {
            kind = copy_type;
            for (order.items, 0..) |s, j| {
                if (std.mem.eql(u8, s.name, spec.copy_relocs[i - 1])) sym = j + 1;
            }
        } else if (i > spec.copy_relocs.len) {
            kind = 6;
            sym = if (order.items.len > 0) 1 else 0;
        }
        const info: u64 = if (wide) (sym << 32) | kind else (sym << 8) | (kind & 0xff);
        try relocs.word(0x600000 + 8 * i);
        try relocs.word(info);
        if (rel_has_addend) try relocs.word(0);
    }
    const has_relocs = spec.copy_relocs.len > 0;

    // Layout: everything the loader maps from the first segment, then a
    // second segment at another address for the relocations and the
    // dynamic section.
    var phnum: usize = 0;
    if (!spec.no_phdrs) {
        phnum = 3;
        if (spec.interp != null) phnum += 1;
        if (spec.build_id != null) phnum += 1;
        if (spec.props.len > 0) phnum += 2;
        if (spec.stack != null) phnum += 1;
        if (spec.relro) phnum += 1;
    }
    var cur: usize = ehsize + phnum * phsz;
    const interp_off = if (spec.interp) |s| place(&cur, s.len + 1, 1) else 0;
    const bid_off = place(&cur, bid.list.items.len, 8);
    const prop_off = place(&cur, prop.list.items.len, 8);
    const sym_off = place(&cur, symtab.list.items.len, 8);
    const str_off = place(&cur, str.list.items.len, 8);
    const versym_off = place(&cur, versym.list.items.len, 8);
    const verdef_off = place(&cur, verdef.list.items.len, 8);
    const verneed_off = place(&cur, verneed.list.items.len, 8);
    const gnu_off = place(&cur, gnu.list.items.len, 8);
    const sysv_off = place(&cur, sysv.list.items.len, 8);
    const a_end = cur;
    const b_start = std.mem.alignForward(usize, cur, 16);
    cur = b_start;
    const rela_off = place(&cur, if (has_relocs and spec.reloc == .rela) relocs.list.items.len else 0, 8);
    const rel_off = place(&cur, if (has_relocs and spec.reloc == .rel) relocs.list.items.len else 0, 8);
    const dyn_off = std.mem.alignForward(usize, cur, 8);

    const Va = struct {
        b: usize,
        fn at(self: @This(), off: usize) u64 {
            return if (off < self.b) off + va_a else off + va_b;
        }
    };
    const va: Va = .{ .b = b_start };

    var dyn = newBuf(a, spec);
    if (dynamic_on) {
        for (needed_offs.items) |o| {
            try dyn.word(1);
            try dyn.word(o);
        }
        const Pair = struct { tag: u64, val: u64 };
        var pairs: std.ArrayList(Pair) = .empty;
        if (soname_off) |o| try pairs.append(a, .{ .tag = 14, .val = o });
        if (rpath_off) |o| try pairs.append(a, .{ .tag = 15, .val = o });
        if (runpath_off) |o| try pairs.append(a, .{ .tag = 29, .val = o });
        if (spec.hash == .sysv or spec.hash == .both) try pairs.append(a, .{ .tag = 4, .val = va.at(sysv_off) });
        if (spec.hash == .gnu or spec.hash == .both) try pairs.append(a, .{ .tag = elf.dt.gnu_hash, .val = va.at(gnu_off) });
        try pairs.append(a, .{ .tag = 5, .val = va.at(str_off) });
        try pairs.append(a, .{ .tag = 6, .val = va.at(sym_off) });
        try pairs.append(a, .{ .tag = 10, .val = str.list.items.len });
        try pairs.append(a, .{ .tag = 11, .val = symsz });
        const dyn_tables = !spec.omit_dyn_tables;
        if (has_versions and dyn_tables) try pairs.append(a, .{ .tag = elf.dt.versym, .val = va.at(versym_off) });
        if (spec.verdefs.len > 0 and dyn_tables) {
            try pairs.append(a, .{ .tag = elf.dt.verdef, .val = va.at(verdef_off) });
            try pairs.append(a, .{ .tag = elf.dt.verdefnum, .val = spec.verdefnum orelse spec.verdefs.len + 1 });
        }
        if (spec.verneeds.len > 0 and dyn_tables) {
            try pairs.append(a, .{ .tag = elf.dt.verneed, .val = va.at(verneed_off) });
            try pairs.append(a, .{ .tag = elf.dt.verneednum, .val = spec.verneeds.len });
        }
        if (has_relocs and dyn_tables) {
            const rsz = spec.relasz orelse relocs.list.items.len;
            if (spec.reloc == .rela) {
                try pairs.append(a, .{ .tag = elf.dt.rela, .val = va.at(rela_off) });
                try pairs.append(a, .{ .tag = elf.dt.relasz, .val = rsz });
                try pairs.append(a, .{ .tag = elf.dt.relaent, .val = if (wide) 24 else 12 });
            } else {
                try pairs.append(a, .{ .tag = elf.dt.rel, .val = va.at(rel_off) });
                try pairs.append(a, .{ .tag = elf.dt.relsz, .val = rsz });
                try pairs.append(a, .{ .tag = elf.dt.relent, .val = if (wide) 16 else 8 });
            }
        }
        if (spec.flags) |f| try pairs.append(a, .{ .tag = elf.dt.flags, .val = f });
        if (spec.flags_1) |f| try pairs.append(a, .{ .tag = elf.dt.flags_1, .val = f });
        if (spec.bind_now) try pairs.append(a, .{ .tag = elf.dt.bind_now, .val = 0 });
        for (pairs.items) |p| {
            try dyn.word(p.tag);
            try dyn.word(p.val);
        }
        for (0..spec.extra_dynamic) |_| {
            try dyn.word(0x70000000);
            try dyn.word(0);
        }
        try dyn.word(0);
        try dyn.word(0);
    }
    cur = dyn_off + dyn.list.items.len;
    const dyn_end = cur;

    var shstr = newBuf(a, spec);
    try shstr.list.append(a, 0);
    const n_dynsym = try addStr(&shstr, ".dynsym");
    const n_dynstr = try addStr(&shstr, ".dynstr");
    const n_shstr = try addStr(&shstr, ".shstrtab");
    const n_bid = try addStr(&shstr, ".note.gnu.build-id");
    const n_prop = try addStr(&shstr, ".note.gnu.property");
    const n_versym = try addStr(&shstr, ".gnu.version");
    const n_verdef = try addStr(&shstr, ".gnu.version_d");
    const n_verneed = try addStr(&shstr, ".gnu.version_r");
    const n_reloc = try addStr(&shstr, ".rel.dyn");
    var shstr_off: usize = 0;
    var sh_off: usize = 0;
    var shnum: usize = 0;
    if (spec.sections) {
        shstr_off = place(&cur, shstr.list.items.len, 1);
        shnum = 4 + @as(usize, @intFromBool(spec.build_id != null)) + @as(usize, @intFromBool(spec.props.len > 0)) +
            @as(usize, @intFromBool(has_versions)) + @as(usize, @intFromBool(spec.verdefs.len > 0)) +
            @as(usize, @intFromBool(spec.verneeds.len > 0)) + @as(usize, @intFromBool(has_relocs));
        sh_off = place(&cur, shnum * shsz, 8);
    }

    // The file.
    var out = newBuf(a, spec);
    try out.bytes("\x7fELF");
    try out.put(u8, if (wide) 2 else 1);
    try out.put(u8, if (spec.endian == .little) 1 else 2);
    try out.put(u8, 1);
    try out.zeros(9);
    try out.put(u16, spec.e_type);
    try out.put(u16, spec.machine);
    try out.put(u32, 1);
    try out.word(0x1000);
    try out.word(if (phnum > 0) ehsize else 0);
    try out.word(sh_off);
    try out.put(u32, 0);
    try out.put(u16, @intCast(ehsize));
    try out.put(u16, @intCast(phsz));
    try out.put(u16, @intCast(phnum));
    try out.put(u16, @intCast(shsz));
    try out.put(u16, @intCast(shnum));
    try out.put(u16, if (spec.sections) 3 else 0);

    if (phnum > 0) {
        if (spec.interp) |s| try putPhdr(&out, 3, 4, interp_off, va.at(interp_off), s.len + 1, 1);
        try putPhdr(&out, 1, 5, 0, va_a, a_end, 0x1000);
        try putPhdr(&out, 1, 6, b_start, va.at(b_start), dyn_end - b_start, 0x1000);
        try putPhdr(&out, 2, 6, dyn_off, va.at(dyn_off), dyn.list.items.len, 8);
        if (spec.build_id != null) try putPhdr(&out, 4, 4, bid_off, va.at(bid_off), bid.list.items.len, 4);
        if (spec.props.len > 0) {
            const al: u64 = if (wide) 8 else 4;
            try putPhdr(&out, 4, 4, prop_off, va.at(prop_off), prop.list.items.len, al);
            try putPhdr(&out, elf.pt.gnu_property, 4, prop_off, va.at(prop_off), prop.list.items.len, al);
        }
        if (spec.stack) |f| try putPhdr(&out, elf.pt.gnu_stack, f, 0, 0, 0, 16);
        if (spec.relro) try putPhdr(&out, elf.pt.gnu_relro, 4, b_start, va.at(b_start), 16, 1);
    }

    if (spec.interp) |s| {
        try out.padTo(interp_off);
        try out.bytes(s);
        try out.list.append(a, 0);
    }
    const blobs = [_]struct { off: usize, data: []const u8 }{
        .{ .off = bid_off, .data = bid.list.items },
        .{ .off = prop_off, .data = prop.list.items },
        .{ .off = sym_off, .data = symtab.list.items },
        .{ .off = str_off, .data = str.list.items },
        .{ .off = versym_off, .data = versym.list.items },
        .{ .off = verdef_off, .data = verdef.list.items },
        .{ .off = verneed_off, .data = verneed.list.items },
        .{ .off = gnu_off, .data = gnu.list.items },
        .{ .off = sysv_off, .data = sysv.list.items },
        .{ .off = rela_off, .data = if (has_relocs and spec.reloc == .rela) relocs.list.items else &.{} },
        .{ .off = rel_off, .data = if (has_relocs and spec.reloc == .rel) relocs.list.items else &.{} },
        .{ .off = dyn_off, .data = dyn.list.items },
    };
    for (blobs) |bl| {
        if (bl.data.len == 0) continue;
        try out.padTo(bl.off);
        try out.bytes(bl.data);
    }
    if (spec.sections) {
        try out.padTo(shstr_off);
        try out.bytes(shstr.list.items);
        try out.padTo(sh_off);
        try out.zeros(shsz);
        try putShdr(&out, n_dynsym, 11, if (dynamic_on) va.at(sym_off) else 0, sym_off, symtab.list.items.len, 2, 1, ws, symsz);
        try putShdr(&out, n_dynstr, 3, if (dynamic_on) va.at(str_off) else 0, str_off, str.list.items.len, 0, 0, 1, 0);
        try putShdr(&out, n_shstr, 3, 0, shstr_off, shstr.list.items.len, 0, 0, 1, 0);
        if (spec.build_id != null) try putShdr(&out, n_bid, 7, 0, bid_off, bid.list.items.len, 0, 0, 4, 0);
        if (spec.props.len > 0) try putShdr(&out, n_prop, 7, 0, prop_off, prop.list.items.len, 0, 0, ws, 0);
        if (has_versions) try putShdr(&out, n_versym, elf.sht.gnu_versym, 0, versym_off, versym.list.items.len, 1, 0, 2, 2);
        if (spec.verdefs.len > 0) try putShdr(&out, n_verdef, elf.sht.gnu_verdef, 0, verdef_off, verdef.list.items.len, 2, @intCast(spec.verdefs.len + 1), 4, 0);
        if (spec.verneeds.len > 0) try putShdr(&out, n_verneed, elf.sht.gnu_verneed, 0, verneed_off, verneed.list.items.len, 2, @intCast(spec.verneeds.len), 4, 0);
        if (has_relocs) {
            const is_rela = spec.reloc == .rela;
            const ent: u64 = if (is_rela) (if (wide) 24 else 12) else (if (wide) 16 else 8);
            try putShdr(&out, n_reloc, if (is_rela) 4 else 9, 0, if (is_rela) rela_off else rel_off, relocs.list.items.len, 1, 0, ws, ent);
        }
    }
    return gpa.dupe(u8, out.list.items);
}

// ---- fixtures ------------------------------------------------------------

const Combo = struct { wide: bool, endian: Endian, machine: u16 };
const combos = [_]Combo{
    .{ .wide = true, .endian = .little, .machine = elf.em.x86_64 },
    .{ .wide = false, .endian = .little, .machine = elf.em.x86 },
    .{ .wide = true, .endian = .big, .machine = elf.em.ppc64 },
    .{ .wide = false, .endian = .big, .machine = elf.em.ppc },
};

const full_symbols = [_]SymSpec{
    .{ .name = "printf", .defined = false, .version = "GLIBC_2.2.5" },
    .{ .name = "malloc", .defined = false, .version = "GLIBC_2.34" },
    .{ .name = "environ", .kind = 1, .size = 8 },
    .{ .name = "fix_add", .size = 32, .version = "FIX_1.0" },
    .{ .name = "fix_old", .size = 16, .version = "FIX_1.0", .hidden = true },
    .{ .name = "fix_table", .kind = 1, .size = 64, .version = "FIX_2.0" },
    .{ .name = "fix_tls", .kind = 6, .size = 4 },
    .{ .name = "fix_ifunc", .kind = 10 },
    .{ .name = "fix_weak", .bind = 2, .size = 12 },
    .{ .name = "fix_hidden", .vis = 2 },
    .{ .name = "fix_notype", .kind = 0 },
    .{ .name = "fix_protected", .vis = 3, .size = 2 },
};

const full_needs = [_]NeedSpec{.{ .file = "libc.so.6", .versions = &.{ "GLIBC_2.2.5", "GLIBC_2.34" } }};
const full_needed = [_][]const u8{ "libc.so.6", "libm.so.6" };
const full_verdefs = [_][]const u8{ "FIX_1.0", "FIX_2.0" };
const build_id_bytes = "\x01\x02\x03\x04\x05\x06\x07\x08\x09\x0a";

fn fullSpec(c: Combo) Spec {
    return .{
        .wide = c.wide,
        .endian = c.endian,
        .machine = c.machine,
        .interp = "/lib64/ld-fix.so.2",
        .needed = &full_needed,
        .soname = "libfix.so.1",
        .rpath = "$ORIGIN/../lib:/opt/a",
        .runpath = "${ORIGIN}:/opt/b:$LIB:$PLATFORM",
        .flags = 0x9,
        .flags_1 = 0x1 | 0x08000000,
        .symbols = &full_symbols,
        .verdefs = &full_verdefs,
        .verneeds = &full_needs,
        .build_id = build_id_bytes,
        .copy_relocs = &.{"environ"},
        .stack = 6,
        .relro = true,
    };
}

fn expectNull(x: anytype) !void {
    try testing.expect(x == null);
}

fn expectStr(want: []const u8, got: ?[]const u8) !void {
    try testing.expectEqualStrings(want, got orelse return error.TestUnexpectedResult);
}

fn findSymbol(table: elf.SymbolTable, name: []const u8) !elf.Symbol {
    var it = table.iterator();
    while (try it.next()) |s| if (std.mem.eql(u8, s.name, name)) return s;
    return error.TestUnexpectedResult;
}

// ---- header facts and program headers ------------------------------------

test "header facts on every class and byte order" {
    const gpa = testing.allocator;
    for (combos) |c| {
        const bytes = try build(gpa, fullSpec(c));
        defer gpa.free(bytes);
        const img = try elf.Image.parse(bytes);
        try testing.expectEqual(if (c.wide) elf.Class.elf64 else elf.Class.elf32, img.class);
        try testing.expectEqual(c.endian, img.endian);
        try testing.expectEqual(c.machine, img.machine);
        try testing.expectEqual(elf.FileType.dyn, img.fileType());
    }
    const gpa2 = testing.allocator;
    for ([_]struct { u16, elf.FileType }{ .{ 1, .rel }, .{ 2, .exec }, .{ 3, .dyn }, .{ 4, .core }, .{ 0, .none }, .{ 0xfe00, .other } }) |t| {
        var spec = fullSpec(combos[0]);
        spec.e_type = t[0];
        const bytes = try build(gpa2, spec);
        defer gpa2.free(bytes);
        try testing.expectEqual(t[1], (try elf.Image.parse(bytes)).fileType());
    }
}

test "files that are not ELF, and classes this reader does not read" {
    const gpa = testing.allocator;
    try testing.expectError(error.NotElf, elf.Image.parse(""));
    try testing.expectError(error.NotElf, elf.Image.parse("\x7fEL"));
    try testing.expectError(error.NotElf, elf.Image.parse("#!/bin/sh\necho hello world\n"));
    const bytes = try build(gpa, fullSpec(combos[0]));
    defer gpa.free(bytes);
    const copy = try gpa.dupe(u8, bytes);
    defer gpa.free(copy);
    copy[4] = 3;
    try testing.expectError(error.UnsupportedClass, elf.Image.parse(copy));
    copy[4] = 2;
    copy[5] = 3;
    try testing.expectError(error.UnsupportedEncoding, elf.Image.parse(copy));
    copy[5] = 1;
    copy[6] = 2;
    try testing.expectError(error.UnsupportedVersion, elf.Image.parse(copy));
    copy[6] = 1;
    try testing.expectError(error.Truncated, elf.Image.parse(copy[0..40]));
    try testing.expectError(error.Truncated, elf.Image.parse(copy[0..100]));
}

test "program headers, interpreter, stack and relro" {
    const gpa = testing.allocator;
    for (combos) |c| {
        const bytes = try build(gpa, fullSpec(c));
        defer gpa.free(bytes);
        const img = try elf.Image.parse(bytes);
        var loads: usize = 0;
        var seen_dynamic = false;
        var it = img.programHeaders();
        while (try it.next()) |ph| {
            if (ph.kind == elf.pt.load) loads += 1;
            if (ph.kind == elf.pt.dynamic) seen_dynamic = true;
        }
        try testing.expectEqual(@as(usize, 2), loads);
        try testing.expect(seen_dynamic);
        try expectStr("/lib64/ld-fix.so.2", try img.interpreter());
        try testing.expect(try img.hasGnuStack());
        try testing.expectEqual(@as(?bool, false), try img.executableStack());
        try testing.expect(try img.hasGnuRelro());
    }
    var spec = fullSpec(combos[0]);
    spec.interp = null;
    spec.stack = 7;
    spec.relro = false;
    const bytes = try build(gpa, spec);
    defer gpa.free(bytes);
    const img = try elf.Image.parse(bytes);
    try expectNull(try img.interpreter());
    try testing.expectEqual(@as(?bool, true), try img.executableStack());
    try testing.expect(!(try img.hasGnuRelro()));
}

test "addresses translate through the load segments" {
    const gpa = testing.allocator;
    const bytes = try build(gpa, fullSpec(combos[0]));
    defer gpa.free(bytes);
    const img = try elf.Image.parse(bytes);
    try testing.expectEqual(@as(u64, 0x40), try img.vaddrToOffset(va_a + 0x40, 8));
    try testing.expectError(error.Unmapped, img.vaddrToOffset(0x9, 1));
    try testing.expectError(error.Unmapped, img.vaddrToOffset(va_a + bytes.len + 4096, 1));
    try testing.expectError(error.Unmapped, img.vaddrToOffset(std.math.maxInt(u64), 8));
    try testing.expectError(error.Unmapped, img.vaddrToOffset(va_a, std.math.maxInt(u64)));
}

// ---- the dynamic section ---------------------------------------------------

test "dynamic section: needed, soname, rpath, runpath and flags" {
    const gpa = testing.allocator;
    for (combos) |c| {
        const bytes = try build(gpa, fullSpec(c));
        defer gpa.free(bytes);
        const img = try elf.Image.parse(bytes);
        const dyn = (try img.dynamic()).?;
        var it = dyn.needed();
        try expectStr("libc.so.6", try it.next());
        try expectStr("libm.so.6", try it.next());
        try expectNull(try it.next());
        var n2 = try img.neededLibraries();
        try expectStr("libc.so.6", try n2.next());
        try expectStr("libfix.so.1", try dyn.soname());
        try expectStr("$ORIGIN/../lib:/opt/a", try dyn.rpath());
        try expectStr("${ORIGIN}:/opt/b:$LIB:$PLATFORM", try dyn.runpath());
        try testing.expect(dyn.usesNewDtags());
        try testing.expect(dyn.bindNow());
        try testing.expect(dyn.isPie());
        try testing.expect(dyn.declaresOrigin());
        var entries = dyn.entries();
        var count: usize = 0;
        while (try entries.next()) |_| count += 1;
        try testing.expectEqual(dyn.count, count);
    }
}

test "dynamic section without runpath, flags or soname" {
    const gpa = testing.allocator;
    var spec = fullSpec(combos[1]);
    spec.runpath = null;
    spec.flags = null;
    spec.flags_1 = null;
    spec.soname = null;
    const bytes = try build(gpa, spec);
    defer gpa.free(bytes);
    const dyn = (try (try elf.Image.parse(bytes)).dynamic()).?;
    try testing.expect(!dyn.usesNewDtags());
    try testing.expect(!dyn.bindNow());
    try testing.expect(!dyn.isPie());
    try testing.expect(!dyn.declaresOrigin());
    try expectNull(try dyn.soname());
    try expectNull(try dyn.runpath());
    spec.bind_now = true;
    const bytes2 = try build(gpa, spec);
    defer gpa.free(bytes2);
    try testing.expect((try (try elf.Image.parse(bytes2)).dynamic()).?.bindNow());
}

test "a file with no PT_DYNAMIC has no dynamic section" {
    const gpa = testing.allocator;
    var spec = fullSpec(combos[0]);
    spec.no_phdrs = true;
    spec.sections = true;
    const bytes = try build(gpa, spec);
    defer gpa.free(bytes);
    const img = try elf.Image.parse(bytes);
    try expectNull(try img.dynamic());
    var n = try img.neededLibraries();
    try expectNull(try n.next());
}

test "run path entries and tokens" {
    var it = elf.runPathEntries("$ORIGIN/../lib:/opt/a::${ORIGIN}/x:$LIB/y:/p/$PLATFORM:$ORIGINX:${LIB:$LIBS");
    const want = [_]struct { []const u8, bool, bool, bool }{
        .{ "$ORIGIN/../lib", true, false, false },
        .{ "/opt/a", false, false, false },
        .{ "", false, false, false },
        .{ "${ORIGIN}/x", true, false, false },
        .{ "$LIB/y", false, true, false },
        .{ "/p/$PLATFORM", false, false, true },
        .{ "$ORIGINX", false, false, false },
        .{ "${LIB", false, false, false },
        .{ "$LIBS", false, false, false },
    };
    for (want) |w| {
        const e = it.next().?;
        try testing.expectEqualStrings(w[0], e.text);
        try testing.expectEqual(w[1], e.origin);
        try testing.expectEqual(w[2], e.lib);
        try testing.expectEqual(w[3], e.platform);
    }
    try expectNull(it.next());
    var empty = elf.runPathEntries("");
    try testing.expectEqualStrings("", empty.next().?.text);
    try expectNull(empty.next());
}

test "expandOrigin replaces only $ORIGIN" {
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("/opt/app/bin/../lib", try elf.expandOrigin("$ORIGIN/../lib", "/opt/app/bin", &buf));
    try testing.expectEqualStrings("/opt/app/bin:/opt/app/bin/x", try elf.expandOrigin("${ORIGIN}:$ORIGIN/x", "/opt/app/bin", &buf));
    try testing.expectEqualStrings("/a/$LIB/${PLATFORM}/$ORIGINAL", try elf.expandOrigin("/a/$LIB/${PLATFORM}/$ORIGINAL", "/o", &buf));
    var small: [4]u8 = undefined;
    try testing.expectError(error.NoSpaceLeft, elf.expandOrigin("$ORIGIN", "/long/dir", &small));
    try testing.expectError(error.NoSpaceLeft, elf.expandOrigin("abcdef", "/d", &small));
    try testing.expectEqualStrings("abcd", try elf.expandOrigin("abcd", "/d", &small));
}

// ---- dynamic symbols --------------------------------------------------------

fn expectFullSymbols(table: elf.SymbolTable) !void {
    try testing.expectEqual(@as(u32, 1 + full_symbols.len), table.count);
    const add = try findSymbol(table, "fix_add");
    try testing.expect(add.defined);
    try testing.expectEqual(elf.SymbolKind.func, add.kind);
    try testing.expectEqual(elf.Binding.global, add.binding);
    try testing.expectEqual(elf.Visibility.default, add.visibility);
    try testing.expectEqual(@as(u64, 32), add.size);
    try expectStr("FIX_1.0", add.version.?.name);
    try expectNull(add.version.?.file);
    try testing.expect(!add.version.?.hidden);
    const old = try findSymbol(table, "fix_old");
    try testing.expect(old.version.?.hidden);
    try expectStr("FIX_1.0", old.version.?.name);
    const tab = try findSymbol(table, "fix_table");
    try testing.expectEqual(elf.SymbolKind.object, tab.kind);
    try expectStr("FIX_2.0", tab.version.?.name);
    try testing.expectEqual(@as(u16, 3), tab.version.?.index);
    try testing.expectEqual(elf.SymbolKind.tls, (try findSymbol(table, "fix_tls")).kind);
    try testing.expectEqual(elf.SymbolKind.ifunc, (try findSymbol(table, "fix_ifunc")).kind);
    try testing.expectEqual(elf.Binding.weak, (try findSymbol(table, "fix_weak")).binding);
    try testing.expectEqual(elf.Visibility.hidden, (try findSymbol(table, "fix_hidden")).visibility);
    try testing.expectEqual(elf.Visibility.protected, (try findSymbol(table, "fix_protected")).visibility);
    try testing.expectEqual(elf.SymbolKind.notype, (try findSymbol(table, "fix_notype")).kind);
    const printf = try findSymbol(table, "printf");
    try testing.expect(!printf.defined);
    try expectStr("GLIBC_2.2.5", printf.version.?.name);
    try expectStr("libc.so.6", printf.version.?.file);
    try testing.expectEqual(@as(u16, 4), printf.version.?.index);
    const malloc = try findSymbol(table, "malloc");
    try expectStr("GLIBC_2.34", malloc.version.?.name);
    try testing.expectEqual(@as(u16, 5), malloc.version.?.index);
    const tls = try findSymbol(table, "fix_tls");
    try testing.expectEqual(@as(u16, 1), tls.version.?.index);
    try expectNull(tls.version.?.name);
    try testing.expectError(error.Malformed, table.get(table.count));
}

test "dynamic symbols counted by the GNU hash, on every class and byte order" {
    const gpa = testing.allocator;
    for (combos) |c| {
        const bytes = try build(gpa, fullSpec(c));
        defer gpa.free(bytes);
        const img = try elf.Image.parse(bytes);
        const table = try img.dynamicSymbols();
        try testing.expectEqual(elf.CountSource.gnu_hash, table.source);
        try expectFullSymbols(table);
        const dyn = (try img.dynamic()).?;
        try testing.expectEqual(@as(?u32, 1 + full_symbols.len), try dyn.gnuHashCount());
        try expectNull(try dyn.sysvHashCount());
    }
}

test "dynamic symbols counted by the SysV hash" {
    const gpa = testing.allocator;
    for (combos) |c| {
        var spec = fullSpec(c);
        spec.hash = .sysv;
        const bytes = try build(gpa, spec);
        defer gpa.free(bytes);
        const img = try elf.Image.parse(bytes);
        const table = try img.dynamicSymbols();
        try testing.expectEqual(elf.CountSource.sysv_hash, table.source);
        try expectFullSymbols(table);
    }
}

test "both hash tables give the same count, as does the .dynsym section" {
    const gpa = testing.allocator;
    for (combos) |c| {
        var spec = fullSpec(c);
        spec.hash = .both;
        spec.sections = true;
        const bytes = try build(gpa, spec);
        defer gpa.free(bytes);
        const img = try elf.Image.parse(bytes);
        const dyn = (try img.dynamic()).?;
        const g = (try dyn.gnuHashCount()).?;
        const s = (try dyn.sysvHashCount()).?;
        try testing.expectEqual(g, s);
        var secs = try img.sections();
        var from_section: ?u64 = null;
        while (try secs.next()) |sec| if (sec.kind == 11) {
            from_section = sec.size / sec.entsize;
        };
        try testing.expectEqual(@as(?u64, g), from_section);
    }
}

test "dynamic symbols from the .dynsym section when no hash table exists" {
    const gpa = testing.allocator;
    for (combos) |c| {
        var spec = fullSpec(c);
        spec.hash = .none;
        spec.sections = true;
        const bytes = try build(gpa, spec);
        defer gpa.free(bytes);
        const img = try elf.Image.parse(bytes);
        const table = try img.dynamicSymbols();
        try testing.expectEqual(elf.CountSource.section, table.source);
        try expectFullSymbols(table);
        spec.no_phdrs = true;
        const bytes2 = try build(gpa, spec);
        defer gpa.free(bytes2);
        const table2 = try (try elf.Image.parse(bytes2)).dynamicSymbols();
        try testing.expectEqual(elf.CountSource.section, table2.source);
        try testing.expectEqual(table.count, table2.count);
        try expectFullSymbols(table2);
    }
}

test "a symbol table that nothing sizes is malformed, and none at all is empty" {
    const gpa = testing.allocator;
    var spec = fullSpec(combos[0]);
    spec.hash = .none;
    const bytes = try build(gpa, spec);
    defer gpa.free(bytes);
    try testing.expectError(error.Malformed, (try elf.Image.parse(bytes)).dynamicSymbols());
    var bare: Spec = .{ .hash = .none, .no_phdrs = true };
    bare.symbols = &.{};
    const bytes2 = try build(gpa, bare);
    defer gpa.free(bytes2);
    const table = try (try elf.Image.parse(bytes2)).dynamicSymbols();
    try testing.expectEqual(@as(u32, 0), table.count);
    try testing.expectEqual(elf.CountSource.none, table.source);
    var it = table.iterator();
    try expectNull(try it.next());
}

test "GNU hash count with no defined symbols, one, and many buckets" {
    const gpa = testing.allocator;
    const only_undef = [_]SymSpec{ .{ .name = "a", .defined = false }, .{ .name = "b", .defined = false } };
    const one = [_]SymSpec{ .{ .name = "a", .defined = false }, .{ .name = "z" } };
    for (combos) |c| {
        var spec: Spec = .{ .wide = c.wide, .endian = c.endian, .machine = c.machine, .symbols = &only_undef };
        const b1 = try build(gpa, spec);
        defer gpa.free(b1);
        const d1 = (try (try elf.Image.parse(b1)).dynamic()).?;
        try expectNull(try d1.gnuHashCount());
        const t1 = try (try elf.Image.parse(b1)).dynamicSymbols();
        try testing.expectEqual(@as(u32, 3), t1.count);
        try testing.expectEqual(elf.CountSource.symtab_gap, t1.source);
        spec.sections = true;
        const b1s = try build(gpa, spec);
        defer gpa.free(b1s);
        const t1s = try (try elf.Image.parse(b1s)).dynamicSymbols();
        try testing.expectEqual(@as(u32, 3), t1s.count);
        try testing.expectEqual(elf.CountSource.section, t1s.source);
        spec.sections = false;
        spec.symbols = &one;
        const b2 = try build(gpa, spec);
        defer gpa.free(b2);
        const t2 = try (try elf.Image.parse(b2)).dynamicSymbols();
        try testing.expectEqual(@as(u32, 3), t2.count);
        spec.symbols = &full_symbols;
        for ([_]u32{ 1, 2, 7, 64 }) |nb| {
            spec.nbuckets = nb;
            const b3 = try build(gpa, spec);
            defer gpa.free(b3);
            const t3 = try (try elf.Image.parse(b3)).dynamicSymbols();
            try testing.expectEqual(@as(u32, 1 + full_symbols.len), t3.count);
        }
    }
}

// ---- versions -----------------------------------------------------------------

test "version definitions and needs" {
    const gpa = testing.allocator;
    for (combos) |c| {
        const bytes = try build(gpa, fullSpec(c));
        defer gpa.free(bytes);
        const dyn = (try (try elf.Image.parse(bytes)).dynamic()).?;
        var defs = dyn.versionDefs();
        const base = (try defs.next()).?;
        try testing.expect(base.base);
        try testing.expectEqual(@as(u16, 1), base.index);
        try testing.expectEqualStrings("libfix.so.1", base.name);
        const v1 = (try defs.next()).?;
        try testing.expect(!v1.base);
        try testing.expect(!v1.weak);
        try testing.expectEqual(@as(u16, 2), v1.index);
        try testing.expectEqualStrings("FIX_1.0", v1.name);
        try testing.expectEqualStrings("FIX_2.0", (try defs.next()).?.name);
        try expectNull(try defs.next());

        var needs = dyn.versionNeeds();
        const n = (try needs.next()).?;
        try testing.expectEqualStrings("libc.so.6", n.file);
        try testing.expectEqual(@as(u16, 2), n.count);
        var vs = n.versions();
        const a = (try vs.next()).?;
        try testing.expectEqualStrings("GLIBC_2.2.5", a.name);
        try testing.expectEqual(@as(u16, 4), a.index);
        try testing.expectEqualStrings("GLIBC_2.34", (try vs.next()).?.name);
        try expectNull(try vs.next());
        try expectNull(try needs.next());
    }
}

test "a file without versions has empty version tables and no symbol versions" {
    const gpa = testing.allocator;
    var spec = fullSpec(combos[0]);
    spec.verdefs = &.{};
    spec.verneeds = &.{};
    var syms: [full_symbols.len]SymSpec = undefined;
    for (full_symbols, 0..) |s, i| {
        syms[i] = s;
        syms[i].version = null;
        syms[i].hidden = false;
    }
    spec.symbols = &syms;
    const bytes = try build(gpa, spec);
    defer gpa.free(bytes);
    const img = try elf.Image.parse(bytes);
    const dyn = (try img.dynamic()).?;
    var d = dyn.versionDefs();
    try expectNull(try d.next());
    var n = dyn.versionNeeds();
    try expectNull(try n.next());
    const table = try img.dynamicSymbols();
    try expectNull((try table.get(1)).version);
}

// ---- notes and properties --------------------------------------------------

test "build id" {
    const gpa = testing.allocator;
    for (combos) |c| {
        const bytes = try build(gpa, fullSpec(c));
        defer gpa.free(bytes);
        const img = try elf.Image.parse(bytes);
        try testing.expectEqualSlices(u8, build_id_bytes, (try img.buildId()).?);
    }
    var spec = fullSpec(combos[0]);
    spec.build_id = null;
    const bytes = try build(gpa, spec);
    defer gpa.free(bytes);
    try expectNull(try (try elf.Image.parse(bytes)).buildId());
}

test "x86 GNU properties on every class and byte order" {
    const gpa = testing.allocator;
    const props = [_]Prop{
        .{ .kind = 0xc0000002, .value = elf.x86_feature_1.ibt | elf.x86_feature_1.shstk },
        .{ .kind = 0xc0008002, .value = elf.x86_isa_1.baseline | elf.x86_isa_1.v2 },
        .{ .kind = 0xc0010002, .value = elf.x86_isa_1.baseline | elf.x86_isa_1.v2 | elf.x86_isa_1.v3 },
        .{ .kind = 0xc0008001, .value = 0x11 },
        .{ .kind = 0xc0010001, .value = 0x22 },
        .{ .kind = 0xdeadbeef, .value = 1 },
    };
    for (combos) |c| {
        for ([_]u16{ elf.em.x86_64, elf.em.x86 }) |m| {
            var spec = fullSpec(c);
            spec.machine = m;
            spec.props = &props;
            const bytes = try build(gpa, spec);
            defer gpa.free(bytes);
            const p = try (try elf.Image.parse(bytes)).gnuProperties();
            try testing.expectEqual(@as(?u32, 3), p.x86_feature_1_and);
            try testing.expectEqual(@as(?u32, 3), p.x86_isa_1_needed);
            try testing.expectEqual(@as(?u32, 7), p.x86_isa_1_used);
            try testing.expectEqual(@as(?u32, 0x11), p.x86_feature_2_needed);
            try testing.expectEqual(@as(?u32, 0x22), p.x86_feature_2_used);
            try expectNull(p.aarch64_feature_1_and);
            try testing.expectEqualSlices(u8, build_id_bytes, (try (try elf.Image.parse(bytes)).buildId()).?);
        }
    }
}

test "AArch64 GNU properties" {
    const gpa = testing.allocator;
    const props = [_]Prop{.{ .kind = 0xc0000000, .value = elf.aarch64_feature_1.bti | elf.aarch64_feature_1.pac }};
    for (combos) |c| {
        var spec = fullSpec(c);
        spec.machine = elf.em.aarch64;
        spec.props = &props;
        const bytes = try build(gpa, spec);
        defer gpa.free(bytes);
        const p = try (try elf.Image.parse(bytes)).gnuProperties();
        try testing.expectEqual(@as(?u32, 3), p.aarch64_feature_1_and);
        try expectNull(p.x86_feature_1_and);
        spec.machine = elf.em.x86_64;
        const bytes2 = try build(gpa, spec);
        defer gpa.free(bytes2);
        const p2 = try (try elf.Image.parse(bytes2)).gnuProperties();
        try expectNull(p2.aarch64_feature_1_and);
        try expectNull(p2.x86_feature_1_and);
    }
}

test "notes of a file that has sections and no program headers" {
    const gpa = testing.allocator;
    for (combos) |c| {
        var spec = fullSpec(c);
        spec.machine = elf.em.x86_64;
        spec.no_phdrs = true;
        spec.sections = true;
        spec.e_type = 1;
        spec.props = &.{.{ .kind = 0xc0008002, .value = 4 }};
        const bytes = try build(gpa, spec);
        defer gpa.free(bytes);
        const img = try elf.Image.parse(bytes);
        try testing.expectEqualSlices(u8, build_id_bytes, (try img.buildId()).?);
        try testing.expectEqual(@as(?u32, 4), (try img.gnuProperties()).x86_isa_1_needed);
    }
}

// ---- copy relocations --------------------------------------------------------

fn expectCopies(img: elf.Image, want: []const []const u8, size: u64) !void {
    var it = try img.copyRelocations();
    var i: usize = 0;
    while (try it.next()) |r| : (i += 1) {
        try testing.expect(i < want.len);
        try testing.expectEqualStrings(want[i], r.name);
        try testing.expectEqual(size, r.size);
        try testing.expectEqual(@as(u64, 0x600000 + 8 * (i + 1)), r.offset);
    }
    try testing.expectEqual(want.len, i);
}

test "copy relocations from DT_RELA and DT_REL on every class and byte order" {
    const gpa = testing.allocator;
    for (combos) |c| {
        for ([_]RelocKind{ .rela, .rel }) |kind| {
            var spec = fullSpec(c);
            spec.reloc = kind;
            const bytes = try build(gpa, spec);
            defer gpa.free(bytes);
            try expectCopies(try elf.Image.parse(bytes), &.{"environ"}, 8);
        }
    }
}

test "copy relocation types per machine" {
    const gpa = testing.allocator;
    try testing.expectEqual(@as(?u32, 5), elf.copyRelocationType(elf.em.x86_64));
    try testing.expectEqual(@as(?u32, 5), elf.copyRelocationType(elf.em.x86));
    try testing.expectEqual(@as(?u32, 1024), elf.copyRelocationType(elf.em.aarch64));
    try testing.expectEqual(@as(?u32, 20), elf.copyRelocationType(elf.em.arm));
    try testing.expectEqual(@as(?u32, 19), elf.copyRelocationType(elf.em.ppc));
    try testing.expectEqual(@as(?u32, 19), elf.copyRelocationType(elf.em.ppc64));
    try testing.expectEqual(@as(?u32, 4), elf.copyRelocationType(elf.em.riscv));
    try testing.expectEqual(@as(?u32, 9), elf.copyRelocationType(elf.em.s390));
    try expectNull(elf.copyRelocationType(8));
    for ([_]u16{ elf.em.aarch64, elf.em.arm, elf.em.riscv, elf.em.s390 }) |m| {
        var spec = fullSpec(combos[0]);
        spec.machine = m;
        const bytes = try build(gpa, spec);
        defer gpa.free(bytes);
        try expectCopies(try elf.Image.parse(bytes), &.{"environ"}, 8);
    }
    var spec = fullSpec(combos[0]);
    spec.machine = 8;
    const bytes = try build(gpa, spec);
    defer gpa.free(bytes);
    try expectCopies(try elf.Image.parse(bytes), &.{}, 0);
}

test "several copy relocations, other relocation types skipped, none without a table" {
    const gpa = testing.allocator;
    const syms = [_]SymSpec{
        .{ .name = "stdout", .kind = 1, .size = 8 },
        .{ .name = "stderr", .kind = 1, .size = 8 },
        .{ .name = "fn", .defined = false },
    };
    for (combos) |c| {
        var spec: Spec = .{ .wide = c.wide, .endian = c.endian, .machine = c.machine, .symbols = &syms, .copy_relocs = &.{ "stderr", "stdout" } };
        const bytes = try build(gpa, spec);
        defer gpa.free(bytes);
        try expectCopies(try elf.Image.parse(bytes), &.{ "stderr", "stdout" }, 8);
        spec.copy_relocs = &.{};
        const bytes2 = try build(gpa, spec);
        defer gpa.free(bytes2);
        try expectCopies(try elf.Image.parse(bytes2), &.{}, 0);
    }
}

// ---- interface and diff ---------------------------------------------------------

test "interface lists exported symbols and non-base versions" {
    const gpa = testing.allocator;
    for (combos) |c| {
        const bytes = try build(gpa, fullSpec(c));
        defer gpa.free(bytes);
        const i = try (try elf.Image.parse(bytes)).interface(gpa);
        defer i.deinit(gpa);
        try expectStr("libfix.so.1", i.soname);
        try testing.expectEqual(@as(usize, 2), i.versions.len);
        try testing.expectEqualStrings("FIX_1.0", i.versions[0]);
        const exported = [_][]const u8{ "environ", "fix_add", "fix_old", "fix_table", "fix_tls", "fix_ifunc", "fix_weak", "fix_protected" };
        try testing.expectEqual(exported.len, i.symbols.len);
        for (exported) |name| {
            var found = false;
            for (i.symbols) |s| if (std.mem.eql(u8, s.name, name)) {
                found = true;
            };
            try testing.expect(found);
        }
        for (i.symbols) |s| {
            try testing.expect(!std.mem.eql(u8, s.name, "fix_hidden"));
            try testing.expect(!std.mem.eql(u8, s.name, "fix_notype"));
            try testing.expect(!std.mem.eql(u8, s.name, "printf"));
        }
    }
}

test "interface leaves out local symbols" {
    const gpa = testing.allocator;
    const syms = [_]SymSpec{ .{ .name = "g" }, .{ .name = "l", .bind = 0 } };
    const spec: Spec = .{ .symbols = &syms, .hash = .sysv };
    const bytes = try build(gpa, spec);
    defer gpa.free(bytes);
    const i = try (try elf.Image.parse(bytes)).interface(gpa);
    defer i.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), i.symbols.len);
    try testing.expectEqualStrings("g", i.symbols[0].name);
}

const old_syms = [_]SymSpec{
    .{ .name = "A", .size = 10 },
    .{ .name = "B", .kind = 1, .size = 16 },
    .{ .name = "C", .kind = 6, .size = 4 },
    .{ .name = "D", .size = 8 },
    .{ .name = "F" },
    .{ .name = "G" },
    .{ .name = "H", .kind = 1, .size = 4 },
};
const new_syms = [_]SymSpec{
    .{ .name = "B", .kind = 1, .size = 32 },
    .{ .name = "C", .kind = 6, .size = 4 },
    .{ .name = "D", .size = 99 },
    .{ .name = "E" },
    .{ .name = "F", .vis = 2 },
    .{ .name = "G", .bind = 0 },
    .{ .name = "H", .kind = 1, .size = 4, .version = "N1" },
};

test "diff reports missing symbols, resized objects and missing versions" {
    const gpa = testing.allocator;
    for (combos) |c| {
        const old_spec: Spec = .{ .wide = c.wide, .endian = c.endian, .machine = c.machine, .symbols = &old_syms, .verdefs = &.{ "V2", "V1" }, .hash = .gnu };
        const new_spec: Spec = .{ .wide = c.wide, .endian = c.endian, .machine = c.machine, .symbols = &new_syms, .verdefs = &.{ "V1", "N1" }, .hash = .sysv };
        const ob = try build(gpa, old_spec);
        defer gpa.free(ob);
        const nb = try build(gpa, new_spec);
        defer gpa.free(nb);
        const oi = try (try elf.Image.parse(ob)).interface(gpa);
        defer oi.deinit(gpa);
        const ni = try (try elf.Image.parse(nb)).interface(gpa);
        defer ni.deinit(gpa);
        const d = try elf.diff(gpa, oi, ni);
        defer d.deinit(gpa);
        try testing.expect(!d.clean());
        try testing.expectEqual(@as(usize, 3), d.missing_symbols.len);
        try testing.expectEqualStrings("A", d.missing_symbols[0]);
        try testing.expectEqualStrings("F", d.missing_symbols[1]);
        try testing.expectEqualStrings("G", d.missing_symbols[2]);
        try testing.expectEqual(@as(usize, 1), d.resized_objects.len);
        try testing.expectEqualStrings("B", d.resized_objects[0].name);
        try testing.expectEqual(@as(u64, 16), d.resized_objects[0].old);
        try testing.expectEqual(@as(u64, 32), d.resized_objects[0].new);
        try testing.expectEqual(@as(usize, 1), d.missing_versions.len);
        try testing.expectEqualStrings("V2", d.missing_versions[0]);

        const same = try elf.diff(gpa, oi, oi);
        defer same.deinit(gpa);
        try testing.expect(same.clean());
        const grown = try elf.diff(gpa, ni, oi);
        defer grown.deinit(gpa);
        try testing.expectEqual(@as(usize, 1), grown.missing_symbols.len);
        try testing.expectEqualStrings("E", grown.missing_symbols[0]);
    }
}

test "diff counts a repeated name once and takes the last definition of the new library" {
    const gpa = testing.allocator;
    const old_i: elf.Interface = .{
        .soname = null,
        .symbols = &.{ .{ .name = "x", .kind = .object, .size = 1 }, .{ .name = "x", .kind = .object, .size = 1 }, .{ .name = "y", .kind = .func, .size = 1 } },
        .versions = &.{ "V", "V" },
    };
    const new_i: elf.Interface = .{
        .soname = null,
        .symbols = &.{ .{ .name = "x", .kind = .object, .size = 5 }, .{ .name = "x", .kind = .object, .size = 1 } },
        .versions = &.{},
    };
    const d = try elf.diff(gpa, old_i, new_i);
    defer d.deinit(gpa);
    try testing.expectEqual(@as(usize, 1), d.missing_symbols.len);
    try testing.expectEqualStrings("y", d.missing_symbols[0]);
    try testing.expectEqual(@as(usize, 0), d.resized_objects.len);
    try testing.expectEqual(@as(usize, 1), d.missing_versions.len);
}

test "diff enforces per-symbol version bindings and detects incompatible symbol kind transitions" {
    const gpa = testing.allocator;
    const old_i: elf.Interface = .{
        .soname = "libdemo.so.1",
        .symbols = &.{
            // Multi-versioned symbol: compat foo@V1 + default foo@@V2
            .{ .name = "foo", .kind = .func, .size = 16, .version = "V1", .hidden = true },
            .{ .name = "foo", .kind = .func, .size = 24, .version = "V2", .hidden = false },
            // Moved from V1 to V2 (must be flagged as missing bar@V1)
            .{ .name = "bar", .kind = .func, .size = 16, .version = "V1", .hidden = false },
            // Unversioned matched by default @@V2 in new (compatible)
            .{ .name = "unv_ok", .kind = .func, .size = 8 },
            // Unversioned where new only has hidden @V1 (incompatible)
            .{ .name = "unv_hid", .kind = .func, .size = 8 },
            // Incompatible kind transitions: func->object, object->tls
            .{ .name = "sym_fn_to_obj", .kind = .func, .size = 8 },
            .{ .name = "sym_obj_to_tls", .kind = .object, .size = 8 },
            // Compatible kind transition: func<->ifunc
            .{ .name = "sym_fn_to_ifunc", .kind = .func, .size = 8 },
        },
        .versions = &.{ "V1", "V2" },
    };
    const new_i: elf.Interface = .{
        .soname = "libdemo.so.1",
        .symbols = &.{
            // Keep both foo@V1 and foo@@V2
            .{ .name = "foo", .kind = .func, .size = 16, .version = "V1", .hidden = true },
            .{ .name = "foo", .kind = .func, .size = 32, .version = "V2", .hidden = false },
            // bar moved to V2 (no bar@V1)
            .{ .name = "bar", .kind = .func, .size = 16, .version = "V2", .hidden = false },
            .{ .name = "unv_ok", .kind = .func, .size = 8, .version = "V2", .hidden = false },
            .{ .name = "unv_hid", .kind = .func, .size = 8, .version = "V1", .hidden = true },
            .{ .name = "sym_fn_to_obj", .kind = .object, .size = 8 },
            .{ .name = "sym_obj_to_tls", .kind = .tls, .size = 8 },
            .{ .name = "sym_fn_to_ifunc", .kind = .ifunc, .size = 8 },
        },
        .versions = &.{ "V1", "V2" },
    };
    const d = try elf.diff(gpa, old_i, new_i);
    defer d.deinit(gpa);
    try testing.expect(!d.clean());
    // Only unv_hid is missing among unversioned symbols.
    try testing.expectEqual(@as(usize, 1), d.missing_symbols.len);
    try testing.expectEqualStrings("unv_hid", d.missing_symbols[0]);
    // bar@V1 moved to V2 -> reported in missing_versioned_symbols; foo@V1 & foo@@V2 preserved.
    try testing.expectEqual(@as(usize, 1), d.missing_versioned_symbols.len);
    try testing.expectEqualStrings("bar", d.missing_versioned_symbols[0].name);
    try testing.expectEqualStrings("V1", d.missing_versioned_symbols[0].version);
    // sym_fn_to_obj and sym_obj_to_tls flagged; sym_fn_to_ifunc allowed.
    try testing.expectEqual(@as(usize, 2), d.changed_kinds.len);
    try testing.expectEqualStrings("sym_fn_to_obj", d.changed_kinds[0].name);
    try testing.expectEqual(elf.ExportKind.func, d.changed_kinds[0].old);
    try testing.expectEqual(elf.ExportKind.object, d.changed_kinds[0].new);
    try testing.expectEqualStrings("sym_obj_to_tls", d.changed_kinds[1].name);
    try testing.expectEqual(elf.ExportKind.object, d.changed_kinds[1].old);
    try testing.expectEqual(elf.ExportKind.tls, d.changed_kinds[1].new);
}

// ---- resolver ---------------------------------------------------------------------

const Fs = struct { entries: []const [2][]const u8 };

fn fsHolds(fs: Fs, dir: []const u8, soname: []const u8) bool {
    for (fs.entries) |e| if (std.mem.eql(u8, e[0], dir) and std.mem.eql(u8, e[1], soname)) return true;
    return false;
}

test "resolver follows the loader's search order" {
    const fs: Fs = .{ .entries = &.{
        .{ "/rp", "liba.so" },
        .{ "/inh", "liba.so" },
        .{ "/llp", "liba.so" },
        .{ "/run", "liba.so" },
        .{ "/def", "liba.so" },
        .{ "/inh", "libb.so" },
        .{ "/llp", "libb.so" },
        .{ "/llp", "libc.so" },
        .{ "/run", "libc.so" },
        .{ "/run", "libd.so" },
        .{ "/def", "libd.so" },
        .{ "/def", "libe.so" },
        .{ "/inh", "libf.so" },
    } };
    const rp = [_][]const u8{ "/none", "/rp" };
    const inh = [_][]const u8{"/inh"};
    const llp = [_][]const u8{"/llp"};
    const run = [_][]const u8{ "/none", "/run" };
    const def = [_][]const u8{"/def"};
    const only_rpath: elf.SearchPaths = .{ .rpath = &rp, .inherited_rpath = &inh, .ld_library_path = &llp, .defaults = &def };
    const r1 = elf.resolveNeeded("liba.so", only_rpath, fs, fsHolds).?;
    try testing.expectEqualStrings("/rp", r1.dir);
    try testing.expectEqual(elf.Source.rpath, r1.source);
    const r2 = elf.resolveNeeded("libb.so", only_rpath, fs, fsHolds).?;
    try testing.expectEqual(elf.Source.inherited_rpath, r2.source);

    const rf = elf.resolveNeeded("libf.so", only_rpath, fs, fsHolds).?;
    try testing.expectEqualStrings("/inh", rf.dir);
    try testing.expectEqual(elf.Source.inherited_rpath, rf.source);

    // DT_RUNPATH present: no DT_RPATH is searched, neither the object's
    // own nor an inherited one, and the run path comes after
    // LD_LIBRARY_PATH.
    const both: elf.SearchPaths = .{ .rpath = &rp, .runpath = &run, .inherited_rpath = &inh, .ld_library_path = &llp, .defaults = &def };
    const r3 = elf.resolveNeeded("liba.so", both, fs, fsHolds).?;
    try testing.expectEqualStrings("/llp", r3.dir);
    try testing.expectEqual(elf.Source.ld_library_path, r3.source);
    const r3b = elf.resolveNeeded("libb.so", both, fs, fsHolds).?;
    try testing.expectEqualStrings("/llp", r3b.dir);
    // libf.so is held by the inherited DT_RPATH directory alone.
    try expectNull(elf.resolveNeeded("libf.so", both, fs, fsHolds));
    const r4 = elf.resolveNeeded("libc.so", both, fs, fsHolds).?;
    try testing.expectEqualStrings("/llp", r4.dir);
    try testing.expectEqual(elf.Source.ld_library_path, r4.source);
    const r5 = elf.resolveNeeded("libd.so", both, fs, fsHolds).?;
    try testing.expectEqualStrings("/run", r5.dir);
    try testing.expectEqual(elf.Source.runpath, r5.source);
    const none_inh: elf.SearchPaths = .{ .runpath = &run, .defaults = &def };
    try testing.expectEqual(elf.Source.default, elf.resolveNeeded("libe.so", none_inh, fs, fsHolds).?.source);

    // An empty DT_RUNPATH is present all the same.
    const empty_run: elf.SearchPaths = .{ .rpath = &rp, .runpath = &.{}, .defaults = &def };
    try testing.expectEqual(elf.Source.default, elf.resolveNeeded("liba.so", empty_run, fs, fsHolds).?.source);

    try expectNull(elf.resolveNeeded("libz.so", both, fs, fsHolds));
    try expectNull(elf.resolveNeeded("/def/libe.so", both, fs, fsHolds));
    try expectNull(elf.resolveNeeded("sub/libe.so", both, fs, fsHolds));

    var out: [3]?elf.Resolution = undefined;
    try elf.resolveAll(&out, &.{ "liba.so", "libz.so", "libe.so" }, both, fs, fsHolds);
    try testing.expectEqualStrings("/llp", out[0].?.dir);
    try testing.expectEqual(elf.Source.ld_library_path, out[0].?.source);
    try expectNull(out[1]);
    try testing.expectEqualStrings("/def", out[2].?.dir);
    var small: [1]?elf.Resolution = undefined;
    try testing.expectError(error.OutputTooSmall, elf.resolveAll(&small, &.{ "a", "b" }, both, fs, fsHolds));
}

// ---- mapping a file -------------------------------------------------------------------

fn writeFile(dir: fsx.fd_t, name: []const u8, data: []const u8) !void {
    const fd = try sys.openat(dir, name, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, 0o644);
    defer sys.close(fd);
    try sys.writeAll(fd, data);
}

test "mapFile maps or reads a regular file within the limit" {
    const gpa = testing.allocator;
    const scratch = try test_support.ScratchDir.init(gpa, "elfinfo-map");
    defer scratch.deinit();
    const bytes = try build(gpa, fullSpec(combos[0]));
    defer gpa.free(bytes);
    try writeFile(scratch.fd, "lib.so", bytes);
    try writeFile(scratch.fd, "empty", "");

    const fd = try sys.openat(scratch.fd, "lib.so", .{ .ACCMODE = .RDONLY }, 0);
    defer sys.close(fd);
    const mapped = try elf.mapFile(gpa, fd, 1 << 20);
    defer mapped.deinit();
    try testing.expect(mapped.isMapped());
    try testing.expectEqualSlices(u8, bytes, mapped.bytes);
    try expectStr("libfix.so.1", try (try (try elf.Image.parse(mapped.bytes)).dynamic()).?.soname());

    const copy = try elf.mapFileWith(gpa, fd, 1 << 20, .read);
    defer copy.deinit();
    try testing.expect(!copy.isMapped());
    try testing.expectEqualSlices(u8, bytes, copy.bytes);

    try testing.expectError(error.TooBig, elf.mapFile(gpa, fd, bytes.len - 1));
    const exact = try elf.mapFile(gpa, fd, bytes.len);
    exact.deinit();

    const efd = try sys.openat(scratch.fd, "empty", .{ .ACCMODE = .RDONLY }, 0);
    defer sys.close(efd);
    const empty = try elf.mapFile(gpa, efd, 10);
    defer empty.deinit();
    try testing.expectEqual(@as(usize, 0), empty.bytes.len);
    try testing.expectError(error.NotElf, elf.Image.parse(empty.bytes));

    try testing.expectError(error.NotRegularFile, elf.mapFile(gpa, scratch.fd, 1 << 20));
}

// ---- files without PT_DYNAMIC -------------------------------------------------

fn sectionOnly(c: Combo, kind: RelocKind) Spec {
    var spec = fullSpec(c);
    spec.no_phdrs = true;
    spec.sections = true;
    spec.hash = .none;
    spec.reloc = kind;
    spec.e_type = 1;
    return spec;
}

test "without PT_DYNAMIC, versions and copy relocations come from the sections" {
    const gpa = testing.allocator;
    for (combos) |c| {
        for ([_]RelocKind{ .rela, .rel }) |kind| {
            const bytes = try build(gpa, sectionOnly(c, kind));
            defer gpa.free(bytes);
            const img = try elf.Image.parse(bytes);
            try expectNull(try img.dynamic());

            var defs = img.versionDefs();
            const base = (try defs.next()).?;
            try testing.expect(base.base);
            try testing.expectEqualStrings("libfix.so.1", base.name);
            try testing.expectEqualStrings("FIX_1.0", (try defs.next()).?.name);
            try testing.expectEqualStrings("FIX_2.0", (try defs.next()).?.name);
            try expectNull(try defs.next());

            var needs = img.versionNeeds();
            const n = (try needs.next()).?;
            try testing.expectEqualStrings("libc.so.6", n.file);
            var vs = n.versions();
            try testing.expectEqualStrings("GLIBC_2.2.5", (try vs.next()).?.name);
            try testing.expectEqualStrings("GLIBC_2.34", (try vs.next()).?.name);
            try expectNull(try needs.next());

            const table = try img.dynamicSymbols();
            try testing.expectEqual(elf.CountSource.section, table.source);
            try expectFullSymbols(table);

            try expectCopies(img, &.{"environ"}, 8);

            const i = try img.interface(gpa);
            defer i.deinit(gpa);
            try expectNull(i.soname);
            try testing.expectEqual(@as(usize, 2), i.versions.len);
            try testing.expectEqualStrings("FIX_1.0", i.versions[0]);
            try testing.expectEqualStrings("FIX_2.0", i.versions[1]);
            try testing.expectEqual(@as(usize, 8), i.symbols.len);
        }
    }
}

test "without PT_DYNAMIC and without the sections, nothing is found" {
    const gpa = testing.allocator;
    var spec = sectionOnly(combos[0], .rela);
    spec.verdefs = &.{};
    spec.verneeds = &.{};
    spec.copy_relocs = &.{};
    var syms: [full_symbols.len]SymSpec = undefined;
    for (full_symbols, 0..) |s, i| {
        syms[i] = s;
        syms[i].version = null;
        syms[i].hidden = false;
    }
    spec.symbols = &syms;
    const bytes = try build(gpa, spec);
    defer gpa.free(bytes);
    const img = try elf.Image.parse(bytes);
    var defs = img.versionDefs();
    try expectNull(try defs.next());
    var needs = img.versionNeeds();
    try expectNull(try needs.next());
    try expectCopies(img, &.{}, 0);
    const i = try img.interface(gpa);
    defer i.deinit(gpa);
    try testing.expectEqual(@as(usize, 0), i.versions.len);
}

fn expectFullVersions(img: elf.Image, gpa: std.mem.Allocator) !void {
    var defs = img.versionDefs();
    try testing.expect((try defs.next()).?.base);
    try testing.expectEqualStrings("FIX_1.0", (try defs.next()).?.name);
    try testing.expectEqualStrings("FIX_2.0", (try defs.next()).?.name);
    try expectNull(try defs.next());
    var needs = img.versionNeeds();
    const n = (try needs.next()).?;
    try testing.expectEqualStrings("libc.so.6", n.file);
    try expectNull(try needs.next());
    try expectFullSymbols(try img.dynamicSymbols());
    try expectCopies(img, &.{"environ"}, 8);
    const i = try img.interface(gpa);
    defer i.deinit(gpa);
    try testing.expectEqual(@as(usize, 2), i.versions.len);
}

/// Overwrite one field of the first section header of `kind`. `info` and
/// `size` are the two fields the tests change.
fn patchSection(bytes: []u8, kind: u32, field: enum { size, info }, value: u64) !void {
    const img = try elf.Image.parse(bytes);
    var it = try img.sections();
    var idx: usize = 0;
    while (try it.next()) |sec| : (idx += 1) {
        if (sec.kind != kind) continue;
        const at: usize = @intCast(img.shoff + idx * img.shentsize);
        if (img.class == .elf64) {
            switch (field) {
                .size => std.mem.writeInt(u64, bytes[at + 32 ..][0..8], value, img.endian),
                .info => std.mem.writeInt(u32, bytes[at + 44 ..][0..4], @intCast(value), img.endian),
            }
        } else {
            switch (field) {
                .size => std.mem.writeInt(u32, bytes[at + 20 ..][0..4], @intCast(value), img.endian),
                .info => std.mem.writeInt(u32, bytes[at + 28 ..][0..4], @intCast(value), img.endian),
            }
        }
        return;
    }
    return error.TestUnexpectedResult;
}

test "PT_DYNAMIC without the version and relocation tags falls back to the sections per item" {
    const gpa = testing.allocator;
    for (combos) |c| {
        for ([_]RelocKind{ .rela, .rel }) |kind| {
            var spec = fullSpec(c);
            spec.sections = true;
            spec.omit_dyn_tables = true;
            spec.reloc = kind;
            const bytes = try build(gpa, spec);
            defer gpa.free(bytes);
            const img = try elf.Image.parse(bytes);
            try testing.expect((try img.dynamic()) != null);
            try expectFullVersions(img, gpa);
            const i = try img.interface(gpa);
            defer i.deinit(gpa);
            try expectStr("libfix.so.1", i.soname);
        }
    }
}

test "a present dynamic tag wins over different section contents" {
    const gpa = testing.allocator;
    for (combos) |c| {
        var spec = fullSpec(c);
        spec.sections = true;
        const bytes = try build(gpa, spec);
        defer gpa.free(bytes);
        try patchSection(bytes, elf.sht.gnu_verdef, .info, 0);
        try patchSection(bytes, elf.sht.gnu_verneed, .info, 0);
        try patchSection(bytes, elf.sht.gnu_versym, .size, 0);
        try patchSection(bytes, elf.sht.rela, .size, 0);
        const img = try elf.Image.parse(bytes);
        try expectFullVersions(img, gpa);
    }
}

test "a present but malformed dynamic tag is an error, not a fallback" {
    const gpa = testing.allocator;
    for (combos) |c| {
        var spec = fullSpec(c);
        spec.sections = true;
        spec.verdefnum = elf.max_version_entries + 1;
        const bytes = try build(gpa, spec);
        defer gpa.free(bytes);
        const img = try elf.Image.parse(bytes);
        var defs = img.versionDefs();
        try testing.expectError(error.LimitExceeded, defs.next());
        var rel_spec = fullSpec(c);
        rel_spec.sections = true;
        rel_spec.relasz = 1 << 30;
        const bytes2 = try build(gpa, rel_spec);
        defer gpa.free(bytes2);
        const img2 = try elf.Image.parse(bytes2);
        try testing.expectError(error.Unmapped, img2.copyRelocations());
    }
}

test "section route caps: version count and relocation sections beyond the file" {
    const gpa = testing.allocator;
    const bytes = try build(gpa, sectionOnly(combos[0], .rela));
    defer gpa.free(bytes);
    const img = try elf.Image.parse(bytes);
    var it = try img.sections();
    var idx: usize = 0;
    var verdef_idx: ?usize = null;
    var rela_idx: ?usize = null;
    while (try it.next()) |sec| : (idx += 1) {
        if (sec.kind == elf.sht.gnu_verdef) verdef_idx = idx;
        if (sec.kind == 4) rela_idx = idx;
    }
    const copy = try gpa.dupe(u8, bytes);
    defer gpa.free(copy);
    // sh_info of the verdef section: offset 44 of a 64-byte ELF64 entry.
    const vd_at: usize = @intCast(img.shoff + verdef_idx.? * 64 + 44);
    std.mem.writeInt(u32, copy[vd_at..][0..4], elf.max_version_entries + 1, .little);
    var defs = (try elf.Image.parse(copy)).versionDefs();
    try testing.expectError(error.LimitExceeded, defs.next());
    @memcpy(copy, bytes);
    // sh_size of the rela section.
    const ra_at: usize = @intCast(img.shoff + rela_idx.? * 64 + 32);
    std.mem.writeInt(u64, copy[ra_at..][0..8], 1 << 40, .little);
    var copies = try (try elf.Image.parse(copy)).copyRelocations();
    try testing.expectError(error.Truncated, copies.next());
}

// ---- caps -------------------------------------------------------------------------------------

test "caps: program headers, dynamic entries, symbols, versions, notes, strings" {
    const gpa = testing.allocator;
    const bytes = try build(gpa, fullSpec(combos[0]));
    defer gpa.free(bytes);
    const copy = try gpa.dupe(u8, bytes);
    defer gpa.free(copy);
    std.mem.writeInt(u16, copy[56..58], elf.max_program_headers + 1, .little);
    try testing.expectError(error.LimitExceeded, elf.Image.parse(copy));

    var spec = fullSpec(combos[0]);
    spec.extra_dynamic = elf.max_dynamic_entries;
    const b2 = try build(gpa, spec);
    defer gpa.free(b2);
    try testing.expectError(error.LimitExceeded, (try elf.Image.parse(b2)).dynamic());
    spec.extra_dynamic = 1000;
    const b3 = try build(gpa, spec);
    defer gpa.free(b3);
    try testing.expect((try (try elf.Image.parse(b3)).dynamic()) != null);

    spec = fullSpec(combos[0]);
    spec.hash = .sysv;
    spec.sysv_nchain = elf.max_symbols + 1;
    const b4 = try build(gpa, spec);
    defer gpa.free(b4);
    try testing.expectError(error.LimitExceeded, (try elf.Image.parse(b4)).dynamicSymbols());
    spec.sysv_nchain = elf.max_symbols;
    const b5 = try build(gpa, spec);
    defer gpa.free(b5);
    try testing.expectError(error.Unmapped, (try elf.Image.parse(b5)).dynamicSymbols());

    spec = fullSpec(combos[0]);
    spec.verdefnum = elf.max_version_entries + 1;
    const b6 = try build(gpa, spec);
    defer gpa.free(b6);
    var defs = (try (try elf.Image.parse(b6)).dynamic()).?.versionDefs();
    try testing.expectError(error.LimitExceeded, defs.next());

    spec = fullSpec(combos[0]);
    spec.extra_notes = elf.max_notes;
    const b7 = try build(gpa, spec);
    defer gpa.free(b7);
    var notes = (try elf.Image.parse(b7)).notes();
    var failed = false;
    while (true) {
        const n = notes.next() catch |e| {
            try testing.expectEqual(error.LimitExceeded, e);
            failed = true;
            break;
        };
        if (n == null) break;
    }
    try testing.expect(failed);

    const long = try gpa.alloc(u8, elf.max_string_len + 10);
    defer gpa.free(long);
    @memset(long, 'x');
    spec = fullSpec(combos[0]);
    spec.soname = long;
    const b8 = try build(gpa, spec);
    defer gpa.free(b8);
    try testing.expectError(error.Malformed, (try (try elf.Image.parse(b8)).dynamic()).?.soname());
    const shorter = long[0..elf.max_string_len];
    spec.soname = shorter;
    const b9 = try build(gpa, spec);
    defer gpa.free(b9);
    try testing.expectEqual(elf.max_string_len, (try (try (try elf.Image.parse(b9)).dynamic()).?.soname()).?.len);
}

test "caps: the version lookups of one walk share a budget" {
    const gpa = testing.allocator;
    var spec = fullSpec(combos[0]);
    spec.reloc = .rela;
    const bytes = try build(gpa, spec);
    defer gpa.free(bytes);
    const img = try elf.Image.parse(bytes);
    const table = try img.dynamicSymbols();

    // A whole walk of the fixture stays far below the cap and counts.
    var it = table.iterator();
    while (try it.next()) |_| {}
    try testing.expect(it.version_steps > 0);
    try testing.expect(it.version_steps < elf.max_version_lookup_steps);

    // With the budget spent, the first versioned symbol ends the walk.
    var spent = table.iterator();
    spent.version_steps = elf.max_version_lookup_steps;
    try testing.expectError(error.LimitExceeded, spent.next());

    // A single lookup has no shared budget.
    try expectStr("GLIBC_2.2.5", (try findSymbol(table, "printf")).version.?.name);

    // `environ`, the copied symbol, has no version to look up; the budget
    // of the relocation walk is the same field.
    var copies = try img.copyRelocations();
    copies.version_steps = elf.max_version_lookup_steps;
    try testing.expectEqualStrings("environ", (try copies.next()).?.name);
}

test "a relocation table that leaves its segment is unmapped, a GNU hash with absurd buckets is capped" {
    const gpa = testing.allocator;
    var spec = fullSpec(combos[0]);
    spec.relasz = 1 << 30;
    const bytes = try build(gpa, spec);
    defer gpa.free(bytes);
    try testing.expectError(error.Unmapped, (try elf.Image.parse(bytes)).copyRelocations());

    const good = try build(gpa, fullSpec(combos[0]));
    defer gpa.free(good);
    const img = try elf.Image.parse(good);
    const dyn = (try img.dynamic()).?;
    const off = try img.vaddrToOffset(dyn.gnu_hash.?, 4);
    const copy = try gpa.dupe(u8, good);
    defer gpa.free(copy);
    std.mem.writeInt(u32, copy[@intCast(off)..][0..4], 0xffffffff, .little);
    const bad = (try (try elf.Image.parse(copy)).dynamic()).?;
    try testing.expectError(error.LimitExceeded, bad.gnuHashCount());
    std.mem.writeInt(u32, copy[@intCast(off)..][0..4], 1 << 18, .little);
    const bad2 = (try (try elf.Image.parse(copy)).dynamic()).?;
    try testing.expectError(error.Truncated, bad2.gnuHashCount());
}

// ---- corruption ---------------------------------------------------------------------------------

fn drain(it: anytype, cap: usize) !usize {
    var n: usize = 0;
    while (true) {
        const item = it.next() catch return n;
        if (item == null) return n;
        n += 1;
        if (n > cap) return error.CapExceeded;
    }
}

/// Run every reader over `bytes`. An error from a reader is a result; a
/// crash, an out-of-bounds read, a leak or a result past a cap is a failure.
fn exercise(gpa: Allocator, bytes: []const u8) !void {
    const img = elf.Image.parse(bytes) catch return;
    var ph = img.programHeaders();
    _ = try drain(&ph, elf.max_program_headers);
    _ = img.interpreter() catch null;
    _ = img.hasGnuStack() catch false;
    _ = img.executableStack() catch null;
    _ = img.hasGnuRelro() catch false;
    _ = img.vaddrToOffset(0x10040, 8) catch 0;
    _ = img.rangeFrom(0x400010) catch "";
    if (img.sections()) |s| {
        var it = s;
        _ = try drain(&it, elf.max_section_headers);
    } else |_| {}

    if (img.dynamic() catch null) |dyn| {
        var de = dyn.entries();
        _ = try drain(&de, elf.max_dynamic_entries);
        var nd = dyn.needed();
        _ = try drain(&nd, elf.max_dynamic_entries);
        _ = dyn.soname() catch null;
        const rp = dyn.rpath() catch null;
        const rup = dyn.runpath() catch null;
        for ([_]?[]const u8{ rp, rup }) |maybe| {
            if (maybe) |text| {
                var it = elf.runPathEntries(text);
                var buf: [256]u8 = undefined;
                var n: usize = 0;
                while (it.next()) |e| : (n += 1) {
                    _ = elf.expandOrigin(e.text, "/o/d", &buf) catch "";
                }
                try testing.expect(n <= text.len + 1);
            }
        }
        _ = dyn.sysvHashCount() catch null;
        _ = dyn.gnuHashCount() catch null;
        var vd = dyn.versionDefs();
        _ = try drain(&vd, elf.max_version_entries);
        var vn = dyn.versionNeeds();
        while (vn.next() catch null) |need| {
            var vi = need.versions();
            _ = try drain(&vi, std.math.maxInt(u16));
        }
    }
    var ivd = img.versionDefs();
    _ = try drain(&ivd, elf.max_version_entries);
    var ivn = img.versionNeeds();
    while (ivn.next() catch null) |need| {
        var vi = need.versions();
        _ = try drain(&vi, std.math.maxInt(u16));
    }
    if (img.dynamicSymbols()) |table| {
        var it = table.iterator();
        _ = try drain(&it, elf.max_symbols);
        _ = table.get(0) catch null;
        _ = table.get(table.count -| 1) catch null;
    } else |_| {}
    var nit = img.notes();
    _ = try drain(&nit, elf.max_notes * 64);
    _ = img.buildId() catch null;
    _ = img.gnuProperties() catch elf.Properties{};
    if (img.copyRelocations()) |c| {
        var it = c;
        _ = try drain(&it, elf.max_relocations);
    } else |_| {}
    if (img.interface(gpa)) |i| {
        defer i.deinit(gpa);
        const d = try elf.diff(gpa, i, i);
        defer d.deinit(gpa);
        try testing.expect(i.symbols.len <= elf.max_symbols);
    } else |_| {}
}

fn corruptionFixtures(gpa: Allocator, out: *std.ArrayList([]u8)) !void {
    for (combos) |c| {
        var gnu_spec = fullSpec(c);
        gnu_spec.props = &.{.{ .kind = 0xc0008002, .value = 6 }};
        gnu_spec.sections = true;
        try out.append(gpa, try build(gpa, gnu_spec));
        var sysv_spec = fullSpec(c);
        sysv_spec.hash = .both;
        sysv_spec.reloc = .rel;
        try out.append(gpa, try build(gpa, sysv_spec));
        var sec_spec = fullSpec(c);
        sec_spec.hash = .none;
        sec_spec.sections = true;
        try out.append(gpa, try build(gpa, sec_spec));
        var rel_spec = fullSpec(c);
        rel_spec.no_phdrs = true;
        rel_spec.sections = true;
        rel_spec.hash = .none;
        rel_spec.props = &.{.{ .kind = 0xc0000002, .value = 3 }};
        try out.append(gpa, try build(gpa, rel_spec));
        var rel2_spec = fullSpec(c);
        rel2_spec.no_phdrs = true;
        rel2_spec.sections = true;
        rel2_spec.hash = .none;
        rel2_spec.reloc = .rel;
        try out.append(gpa, try build(gpa, rel2_spec));
        var min_spec = fullSpec(c);
        min_spec.sections = true;
        min_spec.omit_dyn_tables = true;
        try out.append(gpa, try build(gpa, min_spec));
        var min_rel = fullSpec(c);
        min_rel.sections = true;
        min_rel.omit_dyn_tables = true;
        min_rel.hash = .none;
        min_rel.reloc = .rel;
        try out.append(gpa, try build(gpa, min_rel));
    }
}

fn corruptionWorker(
    files: []const []u8,
    next_idx: *std.atomic.Value(usize),
    failed: *std.atomic.Value(bool),
) void {
    var scratch_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch_arena.deinit();
    var copy_buf: std.ArrayList(u8) = .empty;
    defer copy_buf.deinit(std.heap.page_allocator);

    while (!failed.load(.acquire)) {
        const idx = next_idx.fetchAdd(1, .monotonic);
        if (idx >= files.len) break;
        const bytes = files[idx];

        copy_buf.clearRetainingCapacity();
        copy_buf.appendSlice(std.heap.page_allocator, bytes) catch {
            failed.store(true, .release);
            return;
        };
        const copy = copy_buf.items;

        var prng = std.Random.DefaultPrng.init(0x5eed_e1f ^ (@as(u64, idx) *% 0x9e3779b97f4a7c15));
        const rand = prng.random();

        for (0..bytes.len) |n| {
            _ = scratch_arena.reset(.retain_capacity);
            exercise(scratch_arena.allocator(), bytes[0..n]) catch {
                failed.store(true, .release);
                return;
            };
        }
        for (0..bytes.len) |i| {
            for ([_]u8{ 0xff, 0x01 }) |mask| {
                copy[i] = bytes[i] ^ mask;
                _ = scratch_arena.reset(.retain_capacity);
                exercise(scratch_arena.allocator(), copy) catch {
                    failed.store(true, .release);
                    return;
                };
            }
            copy[i] = bytes[i];
        }
        for (0..1500) |_| {
            const hits = 1 + rand.uintLessThan(usize, 4);
            for (0..hits) |_| {
                const at = rand.uintLessThan(usize, copy.len);
                copy[at] = if (rand.boolean()) rand.int(u8) else copy[at] +% 1;
                if (rand.boolean()) {
                    const end = @min(copy.len, at + 4);
                    @memset(copy[at..end], if (rand.boolean()) 0xff else 0);
                }
            }
            _ = scratch_arena.reset(.retain_capacity);
            exercise(scratch_arena.allocator(), copy) catch {
                failed.store(true, .release);
                return;
            };
            @memcpy(copy, bytes);
        }
    }
}

test "every readable file survives every prefix, every byte flip and seeded corruption" {
    const gpa = testing.allocator;
    var files: std.ArrayList([]u8) = .empty;
    defer {
        for (files.items) |f| gpa.free(f);
        files.deinit(gpa);
    }
    try corruptionFixtures(gpa, &files);
    // Leak-check every uncorrupted fixture through `testing.allocator` first.
    for (files.items) |bytes| try exercise(gpa, bytes);

    // The 28 fixtures are read-only and independent; fan them across worker
    // threads with per-thread page-backed arenas to speed up debug test runs.
    var next_idx: std.atomic.Value(usize) = .init(0);
    var failed: std.atomic.Value(bool) = .init(false);
    const max_workers: usize = 8;
    const cpu_count = std.Thread.getCpuCount() catch 1;
    const desired = @min(@min(cpu_count, max_workers), files.items.len);
    var threads: [max_workers]std.Thread = undefined;
    var spawned: usize = 0;
    if (desired > 1) {
        for (0..desired - 1) |_| {
            if (std.Thread.spawn(.{}, corruptionWorker, .{ files.items, &next_idx, &failed })) |t| {
                threads[spawned] = t;
                spawned += 1;
            } else |_| break;
        }
    }
    corruptionWorker(files.items, &next_idx, &failed);
    for (threads[0..spawned]) |t| t.join();
    try testing.expect(!failed.load(.acquire));
}

test "uncorrupted fixtures read without error through every reader" {
    const gpa = testing.allocator;
    var files: std.ArrayList([]u8) = .empty;
    defer {
        for (files.items) |f| gpa.free(f);
        files.deinit(gpa);
    }
    try corruptionFixtures(gpa, &files);
    for (files.items) |bytes| {
        const img = try elf.Image.parse(bytes);
        var it = img.notes();
        while (try it.next()) |_| {}
        _ = try img.gnuProperties();
        _ = try img.buildId();
    }
}

fn fuzzOne(_: void, smith: *testing.Smith) anyerror!void {
    var buf: [4096]u8 = undefined;
    const n = smith.slice(&buf);
    try exercise(testing.allocator, buf[0..n]);
}

test "fuzz: arbitrary bytes through every reader" {
    try testing.fuzz({}, fuzzOne, .{});
}
