// Loads a static ELF executable (64-bit, x86_64, not PIE) into an address
// space. Only the program headers matter: every PT_LOAD segment gets
// fresh pages, its bytes from the file, the rest (.bss) zeroed.
//
// The file could be anything, so check it before trusting any offset in it.

const std = @import("std");
const pmm = @import("pmm.zig");
const paging = @import("paging.zig");

const page_size = pmm.page_size;

/// Programs go below this, memory_map and the stack (process.zig) above it.
pub const max_address: u64 = 0x1000_0000_0000;

pub const Error = error{ NotElf, NotSupported, BadSegment };

/// Maps the program into `space` and returns its entry point.
pub fn load(space: u64, file: []const u8) Error!u64 {
    const header = try check(file);
    for (0..header.e_phnum) |i| {
        if (segment(file, header, i)) |ph| try mapSegment(space, file, ph);
    }
    return header.e_entry;
}

/// Checks everything load() relies on, before anything gets mapped.
fn check(file: []const u8) Error!std.elf.Elf64_Ehdr {
    if (file.len < @sizeOf(std.elf.Elf64_Ehdr)) return error.NotElf;
    const header = std.mem.bytesToValue(std.elf.Elf64_Ehdr, file[0..@sizeOf(std.elf.Elf64_Ehdr)]);
    if (!std.mem.eql(u8, header.e_ident[0..4], "\x7fELF")) return error.NotElf;
    if (header.e_ident[std.elf.EI.CLASS] != std.elf.ELFCLASS64) return error.NotSupported;
    if (header.e_machine != .X86_64 or header.e_type != .EXEC) return error.NotSupported;
    if (header.e_phentsize != @sizeOf(std.elf.Elf64_Phdr)) return error.NotElf;
    const ph_end = std.math.add(u64, header.e_phoff, @as(u64, header.e_phnum) * @sizeOf(std.elf.Elf64_Phdr)) catch return error.NotElf;
    if (ph_end > file.len) return error.NotElf;

    var free_from: u64 = 0; // the first page after the previous segment
    for (0..header.e_phnum) |i| {
        const ph = segment(file, header, i) orelse continue;
        // must be in the program's part of memory, and the file part must be inside the file
        const end = std.math.add(u64, ph.p_vaddr, ph.p_memsz) catch return error.BadSegment;
        if (end > max_address or ph.p_filesz > ph.p_memsz) return error.BadSegment;
        const file_end = std.math.add(u64, ph.p_offset, ph.p_filesz) catch return error.BadSegment;
        if (file_end > file.len) return error.BadSegment;
        if (ph.p_flags & std.elf.PF_W != 0 and ph.p_flags & std.elf.PF_X != 0) return error.BadSegment; // no W+X here either
        // in order (ELF says so) and never two on one page, mapping a page twice panics
        if (ph.p_vaddr < free_from) return error.BadSegment;
        free_from = std.mem.alignForward(u64, end, page_size);
    }
    if (header.e_entry == 0 or header.e_entry >= max_address) return error.BadSegment;
    return header;
}

/// Program header `i`, or null if there's nothing to load for it.
fn segment(file: []const u8, header: std.elf.Elf64_Ehdr, i: usize) ?std.elf.Elf64_Phdr {
    const off = header.e_phoff + i * @sizeOf(std.elf.Elf64_Phdr);
    const ph = std.mem.bytesToValue(std.elf.Elf64_Phdr, file[off..][0..@sizeOf(std.elf.Elf64_Phdr)]);
    return if (ph.p_type != std.elf.PT_LOAD or ph.p_memsz == 0) null else ph;
}

fn mapSegment(space: u64, file: []const u8, ph: std.elf.Elf64_Phdr) Error!void {
    const end = ph.p_vaddr + ph.p_memsz;
    var flags: u64 = paging.USER;
    if (ph.p_flags & std.elf.PF_W != 0) flags |= paging.WRITABLE;
    if (ph.p_flags & std.elf.PF_X == 0) flags |= paging.NO_EXECUTE;

    var page = std.mem.alignBackward(u64, ph.p_vaddr, page_size);
    while (page < end) : (page += page_size) {
        const frame = pmm.alloc() orelse return error.BadSegment;
        const dest = pmm.toVirt([page_size]u8, frame);
        @memset(dest, 0);
        // copy the part of the file that lands on this page
        const from = @max(page, ph.p_vaddr);
        const to = @min(page + page_size, ph.p_vaddr + ph.p_filesz);
        if (from < to) {
            const src = file[ph.p_offset + (from - ph.p_vaddr) ..][0 .. to - from];
            @memcpy(dest[from - page ..][0 .. to - from], src);
        }
        paging.mapIn(space, page, frame, flags);
    }
}

// A program for the tests: the header, then the program headers, then its bytes.
fn testFile(buf: []u8, phdrs: []const std.elf.Elf64_Phdr) void {
    var header = std.mem.zeroes(std.elf.Elf64_Ehdr);
    header.e_ident[0..4].* = "\x7fELF".*;
    header.e_ident[std.elf.EI.CLASS] = std.elf.ELFCLASS64;
    header.e_type = .EXEC;
    header.e_machine = .X86_64;
    header.e_entry = 0x400000;
    header.e_phoff = @sizeOf(std.elf.Elf64_Ehdr);
    header.e_phentsize = @sizeOf(std.elf.Elf64_Phdr);
    header.e_phnum = @intCast(phdrs.len);
    const bytes = std.mem.sliceAsBytes(phdrs);
    @memcpy(buf[0..@sizeOf(std.elf.Elf64_Ehdr)], std.mem.asBytes(&header));
    @memcpy(buf[@sizeOf(std.elf.Elf64_Ehdr)..][0..bytes.len], bytes);
}

fn testSegment(vaddr: u64, size: u64, flags: u32) std.elf.Elf64_Phdr {
    return .{ .p_type = std.elf.PT_LOAD, .p_flags = flags, .p_offset = 0, .p_vaddr = vaddr, .p_paddr = 0, .p_filesz = 16, .p_memsz = size, .p_align = page_size };
}

test "segments that would make the kernel map a page twice are refused" {
    const r = std.elf.PF_R;
    var file: [512]u8 = @splat(0);
    testFile(&file, &.{ testSegment(0x400000, 0x1000, r | std.elf.PF_X), testSegment(0x401800, 0x1000, r | std.elf.PF_W) });
    _ = try check(&file);
    // the second one starts on the first one's last page
    testFile(&file, &.{ testSegment(0x400000, 0x1001, r), testSegment(0x401800, 0x1000, r) });
    try std.testing.expectError(error.BadSegment, check(&file));
    // where the stack goes
    testFile(&file, &.{testSegment(0x7fff_ffff_e000, 0x1000, r)});
    try std.testing.expectError(error.BadSegment, check(&file));
}

test "fuzz: a file that passes the checks can be mapped" {
    try std.testing.fuzz({}, fuzzCheck, .{});
}

fn fuzzCheck(_: void, smith: *std.testing.Smith) !void {
    var buf: [512]u8 = undefined;
    var file: []u8 = buf[0..smith.slice(&buf)];
    if (smith.value(bool)) { // a good header, to get to the segments
        file = &buf;
        @memset(file, 0);
        var phdrs: [4]std.elf.Elf64_Phdr = undefined;
        for (&phdrs) |*ph| ph.* = .{
            .p_type = @intCast(number(smith, std.elf.PT_LOAD) & 0xffff_ffff),
            .p_flags = smith.value(u3),
            .p_offset = number(smith, 256),
            .p_vaddr = number(smith, 8 * page_size),
            .p_paddr = 0,
            .p_filesz = number(smith, 256),
            .p_memsz = number(smith, 4 * page_size),
            .p_align = 0,
        };
        testFile(file, phdrs[0..smith.valueRangeAtMost(u8, 0, phdrs.len)]);
    }
    const header = check(file) catch return;

    for (0..header.e_phnum) |i| {
        const a = segment(file, header, i) orelse continue;
        try std.testing.expect(a.p_offset + a.p_filesz <= file.len and a.p_filesz <= a.p_memsz);
        try std.testing.expect(a.p_vaddr + a.p_memsz <= max_address);
        for (0..i) |j| {
            const b = segment(file, header, j) orelse continue;
            const a_last = (a.p_vaddr + a.p_memsz - 1) / page_size;
            const b_last = (b.p_vaddr + b.p_memsz - 1) / page_size;
            try std.testing.expect(a.p_vaddr / page_size > b_last or b.p_vaddr / page_size > a_last);
        }
    }
}

/// Mostly up to `max`, so it often fits, sometimes anything at all.
fn number(smith: *std.testing.Smith, max: u64) u64 {
    return if (smith.boolWeighted(1, 15)) smith.valueRangeAtMost(u64, 0, max) else smith.value(u64);
}
