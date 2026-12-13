// Buddy allocator for physical frames. Free memory is kept in blocks of
// 2^order frames (order 0 = one 4 KiB frame ... order 10 = 4 MiB), each block
// aligned to its own size. Allocating splits a bigger block in halves until
// it's the right size; freeing merges a block with its "buddy" (the other
// half it was split from) whenever that one is free too. Much faster than
// searching a bitmap, and contiguous memory comes for free.
//
// Only bookkeeping in here, in arrays with an entry per frame; it never
// touches the frames themselves, so the tests run on the build machine.

const std = @import("std");

pub const max_order = 10;
const none = std.math.maxInt(u32);
const not_head: u8 = 0xff; // a frame inside a block, not its first one
const free_bit: u8 = 0x80;

pub const Error = error{ DoubleFree, WrongOrder, OutOfRange };

pub const Buddy = struct {
    // for the first frame of every block: its order, | free_bit if free
    order_of: []u8,
    // free lists, linked through the first frame of each free block
    next: []u32,
    prev: []u32,
    heads: [max_order + 1]u32 = @splat(none),
    free_frames: u64 = 0,

    /// Bytes of metadata needed per frame (order_of + next + prev).
    pub const bytes_per_frame = 1 + 4 + 4;

    /// Everything starts out used; add memory with addFree.
    pub fn init(order_of: []u8, next: []u32, prev: []u32) Buddy {
        @memset(order_of, not_head);
        return .{ .order_of = order_of, .next = next, .prev = prev };
    }

    fn frameCount(b: *const Buddy) u64 {
        return b.order_of.len;
    }

    /// Frames [first, first + count) are free memory.
    pub fn addFree(b: *Buddy, first: u64, count: u64) void {
        var f = first;
        const end = @min(first + count, b.frameCount());
        while (f < end) {
            // the biggest block that starts here (aligned) and still fits
            var order: u6 = max_order;
            while (order > 0 and (f % (@as(u64, 1) << order) != 0 or f + (@as(u64, 1) << order) > end)) order -= 1;
            b.order_of[f] = @intCast(order);
            b.free_frames += @as(u64, 1) << order;
            b.merge(f, order);
            f += @as(u64, 1) << order;
        }
    }

    /// First frame of a free block of 2^order frames, or null.
    pub fn alloc(b: *Buddy, order: u6) ?u64 {
        if (order > max_order) return null;
        var have: u6 = order;
        while (have <= max_order and b.heads[have] == none) have += 1;
        if (have > max_order) return null;
        const f: u64 = b.heads[have];
        b.unlink(f, have);
        // split: keep the first half, give the second half back, until it fits
        while (have > order) {
            have -= 1;
            const half = f + (@as(u64, 1) << have);
            b.order_of[half] = @as(u8, have) | free_bit;
            b.push(half, have);
        }
        b.order_of[f] = order;
        b.free_frames -= @as(u64, 1) << order;
        return f;
    }

    pub fn free(b: *Buddy, f: u64, order: u6) Error!void {
        if (f >= b.frameCount()) return error.OutOfRange;
        const meta = b.order_of[f];
        if (meta != not_head and meta & free_bit != 0) return error.DoubleFree;
        if (meta != order) return error.WrongOrder;
        b.free_frames += @as(u64, 1) << order;
        b.merge(f, order);
    }

    /// Puts block f back, merged with its buddy as far as it goes.
    fn merge(b: *Buddy, first: u64, first_order: u6) void {
        var f = first;
        var order = first_order;
        while (order < max_order) {
            const buddy = f ^ (@as(u64, 1) << order);
            if (buddy >= b.frameCount() or b.order_of[buddy] != (@as(u8, order) | free_bit)) break;
            b.unlink(buddy, order);
            b.order_of[@max(f, buddy)] = not_head;
            f = @min(f, buddy);
            order += 1;
        }
        b.order_of[f] = @as(u8, order) | free_bit;
        b.push(f, order);
    }

    fn push(b: *Buddy, f: u64, order: u6) void {
        b.next[f] = b.heads[order];
        b.prev[f] = none;
        if (b.heads[order] != none) b.prev[b.heads[order]] = @intCast(f);
        b.heads[order] = @intCast(f);
    }

    fn unlink(b: *Buddy, f: u64, order: u6) void {
        if (b.prev[f] != none) b.next[b.prev[f]] = b.next[f] else b.heads[order] = b.next[f];
        if (b.next[f] != none) b.prev[b.next[f]] = b.prev[f];
        b.order_of[f] = order; // not free anymore (caller decides what it is)
    }
};

/// The smallest order whose block holds `count` frames.
pub fn orderFor(count: u64) u6 {
    var order: u6 = 0;
    while ((@as(u64, 1) << order) < count) order += 1;
    return order;
}

const TestBuddy = struct {
    order_of: [4096]u8 = undefined,
    next: [4096]u32 = undefined,
    prev: [4096]u32 = undefined,
    b: Buddy = undefined,

    fn setUp(t: *TestBuddy) void {
        t.b = .init(&t.order_of, &t.next, &t.prev);
    }
};

test "alloc splits, free merges back" {
    var t: TestBuddy = .{};
    t.setUp();
    t.b.addFree(0, 4096);
    try std.testing.expectEqual(@as(u64, 4096), t.b.free_frames);
    const a = t.b.alloc(0).?;
    const c = t.b.alloc(3).?;
    try std.testing.expect(c % 8 == 0);
    try std.testing.expectEqual(@as(u64, 4096 - 9), t.b.free_frames);
    try t.b.free(a, 0);
    try t.b.free(c, 3);
    // all merged back into the four biggest blocks
    try std.testing.expectEqual(@as(u64, 4096), t.b.free_frames);
    var big: usize = 0;
    var f = t.b.heads[max_order];
    while (f != none) : (f = t.b.next[f]) big += 1;
    try std.testing.expectEqual(@as(usize, 4), big);
}

test "double free and wrong order are caught" {
    var t: TestBuddy = .{};
    t.setUp();
    t.b.addFree(0, 64);
    const a = t.b.alloc(2).?;
    try std.testing.expectError(error.WrongOrder, t.b.free(a, 1));
    try t.b.free(a, 2);
    try std.testing.expectError(error.DoubleFree, t.b.free(a, 2));
}

test "odd ranges and a hole" {
    var t: TestBuddy = .{};
    t.setUp();
    t.b.addFree(1, 100); // frame 0 stays used, like in the kernel
    t.b.addFree(200, 37);
    try std.testing.expectEqual(@as(u64, 137), t.b.free_frames);
    var got: [137]u64 = undefined;
    for (&got) |*g| {
        g.* = t.b.alloc(0).?;
        try std.testing.expect(g.* != 0 and !(g.* >= 101 and g.* < 200));
    }
    try std.testing.expectEqual(@as(?u64, null), t.b.alloc(0));
    for (got) |g| try t.b.free(g, 0);
    try std.testing.expectEqual(@as(u64, 137), t.b.free_frames);
}

test "random allocs and frees never hand out a frame twice" {
    var t: TestBuddy = .{};
    t.setUp();
    t.b.addFree(0, 4096);
    var owner: [4096]bool = @splat(false);
    const Block = struct { f: u64, order: u6 };
    var live: [512]Block = undefined;
    var count: usize = 0;
    var prng: std.Random.DefaultPrng = .init(1);
    const rng = prng.random();
    for (0..20_000) |_| {
        if (count > 0 and (count == live.len or rng.boolean())) {
            const i = rng.uintLessThan(usize, count);
            const blk = live[i];
            for (blk.f..blk.f + (@as(u64, 1) << blk.order)) |x| owner[x] = false;
            try t.b.free(blk.f, blk.order);
            live[i] = live[count - 1];
            count -= 1;
        } else {
            const order = rng.uintAtMost(u6, 4);
            const f = t.b.alloc(order) orelse continue;
            for (f..f + (@as(u64, 1) << order)) |x| {
                try std.testing.expect(!owner[x]);
                owner[x] = true;
            }
            live[count] = .{ .f = f, .order = order };
            count += 1;
        }
    }
    for (live[0..count]) |blk| try t.b.free(blk.f, blk.order);
    try std.testing.expectEqual(@as(u64, 4096), t.b.free_frames);
}
