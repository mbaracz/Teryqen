// Physical memory: which 4 KiB pages (frames) of RAM are free. The work is
// done by the buddy allocator (buddy.zig); this file sets it up from Limine's
// memory map and keeps the old simple API.

const std = @import("std");
const limine = @import("limine.zig");
const cpu = @import("cpu.zig");
const buddy = @import("buddy.zig");

const log = std.log.scoped(.pmm);

pub const page_size = 4096;

var b: buddy.Buddy = undefined;
var hhdm: u64 = 0;

pub fn init() void {
    hhdm = limine.hhdmOffset() orelse @panic("no HHDM from Limine");
    setUp(limine.memoryMap() orelse @panic("no memory map from Limine"));
}

fn setUp(map: []const *const limine.MemmapEntry) void {
    // how many frames do we need to track: up to the end of the last usable entry
    var top: u64 = 0;
    for (map) |e| {
        log.debug("{x:0>16}-{x:0>16} type {d}", .{ e.base, e.base + e.length, e.type });
        if (e.type == 0) top = @max(top, e.base + e.length);
    }
    const frame_count = top / page_size;
    const meta_size = std.mem.alignForward(u64, frame_count * buddy.Buddy.bytes_per_frame, page_size);

    // the buddy allocator's arrays go into the first usable entry big enough
    const home = for (map) |e| {
        if (e.type == 0 and e.base != 0 and e.length >= meta_size) break e;
    } else @panic("no room for the frame allocator's bookkeeping");
    const meta: [*]u8 = @ptrFromInt(hhdm + home.base);
    const next: [*]u32 = @ptrCast(@alignCast(meta));
    const prev: [*]u32 = @ptrCast(@alignCast(meta + 4 * frame_count));
    b = .init(meta[8 * frame_count ..][0..frame_count], next[0..frame_count], prev[0..frame_count]);

    // give it every usable frame, except frame 0 (address 0 = null) and the
    // frames holding its own arrays
    const meta_first = home.base / page_size;
    const meta_end = meta_first + meta_size / page_size;
    for (map) |e| {
        if (e.type != 0) continue;
        var first = std.mem.alignForward(u64, e.base, page_size) / page_size;
        const end = (e.base + e.length) / page_size;
        if (first == 0) first = 1;
        if (first < meta_end and end > meta_first) {
            // the arrays are inside this entry: what's before and after them
            if (first < meta_first) b.addFree(first, meta_first - first);
            if (end > meta_end) b.addFree(meta_end, end - meta_end);
        } else if (first < end) {
            b.addFree(first, end - first);
        }
    }
    log.info("{d} MiB free", .{b.free_frames * page_size / (1024 * 1024)});
}

/// Physical address of a free frame, or null if we're out of memory.
pub fn alloc() ?u64 {
    const irq = cpu.disableInterrupts(); // see heap.zig
    defer cpu.restoreInterrupts(irq);
    const f = b.alloc(0) orelse return null;
    return f * page_size;
}

pub fn free(phys: u64) void {
    freeContiguous(phys, 1);
}

/// `count` frames in a row (devices that read memory directly want that).
/// Zeroed. Really takes a power of two; freeContiguous gives it all back.
pub fn allocContiguous(count: u64) ?u64 {
    const irq = cpu.disableInterrupts();
    defer cpu.restoreInterrupts(irq);
    const order = buddy.orderFor(count);
    const f = b.alloc(order) orelse return null;
    @memset(@as([*]u8, @ptrFromInt(hhdm + f * page_size))[0 .. (@as(u64, 1) << order) * page_size], 0);
    return f * page_size;
}

pub fn freeContiguous(phys: u64, count: u64) void {
    const irq = cpu.disableInterrupts();
    defer cpu.restoreInterrupts(irq);
    if (phys % page_size != 0) @panic("pmm: freeing a bad address");
    b.free(phys / page_size, buddy.orderFor(count)) catch |err| switch (err) {
        error.DoubleFree => @panic("pmm: double free"),
        else => @panic("pmm: freeing a bad address"),
    };
}

pub fn freeCount() u64 {
    return b.free_frames;
}

/// Pointer to physical memory through the direct map.
pub fn toVirt(comptime T: type, phys: u64) *T {
    return @ptrFromInt(hhdm + phys);
}

var test_memory: [64 * page_size]u8 align(page_size) = undefined;

test "fuzz: every usable frame is given out once, and nothing else" {
    try std.testing.fuzz({}, fuzzMap, .{});
}

fn fuzzMap(_: void, smith: *std.testing.Smith) !void {
    const Frame = enum { unusable, usable, taken };
    hhdm = @intFromPtr(&test_memory);
    var frames: [64]Frame = @splat(.unusable);

    // like Limine's: sorted, nothing overlaps, usable entries are whole pages
    var entries: [16]limine.MemmapEntry = undefined;
    var map: [16]*const limine.MemmapEntry = undefined;
    var count: usize = 0;
    var next: u64 = 0;
    var room = false; // for the allocator's own arrays, one page here
    while (count < map.len and !smith.eos()) : (count += 1) {
        const first = next + smith.valueRangeAtMost(u8, 0, 3);
        next = first + smith.valueRangeAtMost(u8, 1, 16);
        if (next > frames.len) break;
        entries[count] = .{ .base = first * page_size, .length = (next - first) * page_size, .type = smith.valueRangeAtMost(u8, 0, 2) };
        map[count] = &entries[count];
        if (entries[count].type != 0) continue;
        @memset(frames[first..next], .usable);
        if (first != 0) room = true;
    }
    if (!room) return;
    setUp(map[0..count]);

    const usable = std.mem.count(Frame, &frames, &.{.usable});
    var given: usize = 0;
    while (b.alloc(0)) |f| : (given += 1) {
        try std.testing.expect(f != 0 and frames[f] == .usable);
        try std.testing.expect(&test_memory[f * page_size] != @as(*u8, @ptrCast(b.next.ptr))); // where the arrays are
        frames[f] = .taken;
    }
    try std.testing.expectEqual(usable - 1 - @intFromBool(frames[0] == .usable), given);
}
