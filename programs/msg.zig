// The format of messages programs send each other over channels, so both
// sides agree on what the bytes mean:
//
//   "TQ"  version (1)  kind (u8)  payload length (u32)   <- 8 byte header
//   payload: the fields one after another, in the order the kind says
//     u32, u64      little endian
//     bool          one byte, 0 or 1, nothing else
//     string        u16 length + that many bytes of UTF-8
//     handle        u8: index into the message's handles
//
// Reading is strict: a message that's too short, has bytes left over, a bool
// that's 2, broken UTF-8, or a handle index that's wrong, used twice or not
// used at all is rejected. Messages come from other programs, so they can be
// anything.

const std = @import("std");

pub const max_size = 64 * 1024;
const header_size = 8;

pub const Error = error{ BadMessage, TooBig };

pub const Writer = struct {
    buf: []u8,
    len: usize = header_size,
    handles: [16]u64 = undefined,
    handle_count: usize = 0,

    pub fn init(buf: []u8, kind: u8) Writer {
        std.debug.assert(buf.len >= header_size);
        buf[0..4].* = .{ 'T', 'Q', 1, kind };
        return .{ .buf = buf };
    }

    fn bytes(w: *Writer, b: []const u8) Error!void {
        if (w.buf.len - w.len < b.len) return error.TooBig;
        @memcpy(w.buf[w.len..][0..b.len], b);
        w.len += b.len;
    }

    pub fn u32_(w: *Writer, v: u32) Error!void {
        var b: [4]u8 = undefined;
        std.mem.writeInt(u32, &b, v, .little);
        try w.bytes(&b);
    }

    pub fn u64_(w: *Writer, v: u64) Error!void {
        var b: [8]u8 = undefined;
        std.mem.writeInt(u64, &b, v, .little);
        try w.bytes(&b);
    }

    pub fn boolean(w: *Writer, v: bool) Error!void {
        try w.bytes(&.{@intFromBool(v)});
    }

    pub fn string(w: *Writer, s: []const u8) Error!void {
        if (s.len > std.math.maxInt(u16)) return error.TooBig;
        var b: [2]u8 = undefined;
        std.mem.writeInt(u16, &b, @intCast(s.len), .little);
        try w.bytes(&b);
        try w.bytes(s);
    }

    pub fn handle(w: *Writer, h: u64) Error!void {
        if (w.handle_count == w.handles.len) return error.TooBig;
        try w.bytes(&.{@intCast(w.handle_count)});
        w.handles[w.handle_count] = h;
        w.handle_count += 1;
    }

    /// The finished message, and the handles to send with it.
    pub fn done(w: *Writer) struct { bytes: []u8, handles: []u64 } {
        std.mem.writeInt(u32, w.buf[4..8], @intCast(w.len - header_size), .little);
        return .{ .bytes = w.buf[0..w.len], .handles = w.handles[0..w.handle_count] };
    }
};

pub const Reader = struct {
    payload: []const u8,
    pos: usize = 0,
    handles: []const u64,
    used: u16 = 0, // bit i = handle i was read
    kind: u8,

    /// Checks the header. `handles` are the ones that came with the message.
    pub fn init(message: []const u8, handles: []const u64) Error!Reader {
        if (message.len < header_size or handles.len > 16) return error.BadMessage;
        if (message[0] != 'T' or message[1] != 'Q' or message[2] != 1) return error.BadMessage;
        const len = std.mem.readInt(u32, message[4..8], .little);
        if (len != message.len - header_size) return error.BadMessage;
        return .{ .payload = message[header_size..], .handles = handles, .kind = message[3] };
    }

    fn bytes(r: *Reader, n: usize) Error![]const u8 {
        if (r.payload.len - r.pos < n) return error.BadMessage;
        defer r.pos += n;
        return r.payload[r.pos..][0..n];
    }

    pub fn u32_(r: *Reader) Error!u32 {
        return std.mem.readInt(u32, (try r.bytes(4))[0..4], .little);
    }

    pub fn u64_(r: *Reader) Error!u64 {
        return std.mem.readInt(u64, (try r.bytes(8))[0..8], .little);
    }

    pub fn boolean(r: *Reader) Error!bool {
        return switch ((try r.bytes(1))[0]) {
            0 => false,
            1 => true,
            else => error.BadMessage,
        };
    }

    pub fn string(r: *Reader) Error![]const u8 {
        const len = std.mem.readInt(u16, (try r.bytes(2))[0..2], .little);
        const s = try r.bytes(len);
        if (!std.unicode.utf8ValidateSlice(s)) return error.BadMessage;
        return s;
    }

    pub fn handle(r: *Reader) Error!u64 {
        const i = (try r.bytes(1))[0];
        if (i >= r.handles.len) return error.BadMessage;
        const bit = @as(u16, 1) << @intCast(i);
        if (r.used & bit != 0) return error.BadMessage; // the same handle twice
        r.used |= bit;
        return r.handles[i];
    }

    /// Call after reading every field: nothing may be left over.
    pub fn finish(r: *Reader) Error!void {
        if (r.pos != r.payload.len) return error.BadMessage;
        if (r.used != (@as(u32, 1) << @intCast(r.handles.len)) - 1) return error.BadMessage;
    }
};

test "write and read back" {
    var buf: [128]u8 = undefined;
    var w = Writer.init(&buf, 7);
    try w.u32_(42);
    try w.string("zażółć");
    try w.boolean(true);
    try w.handle(1234);
    try w.u64_(1 << 40);
    const m = w.done();

    var r = try Reader.init(m.bytes, m.handles);
    try std.testing.expectEqual(@as(u8, 7), r.kind);
    try std.testing.expectEqual(@as(u32, 42), try r.u32_());
    try std.testing.expectEqualStrings("zażółć", try r.string());
    try std.testing.expect(try r.boolean());
    try std.testing.expectEqual(@as(u64, 1234), try r.handle());
    try std.testing.expectEqual(@as(u64, 1 << 40), try r.u64_());
    try r.finish();
}

test "broken messages are rejected" {
    var buf: [64]u8 = undefined;
    var w = Writer.init(&buf, 1);
    try w.u32_(5);
    try w.boolean(false);
    const good = w.done().bytes;

    // too short, and a length that doesn't match
    try std.testing.expectError(error.BadMessage, Reader.init(good[0..5], &.{}));
    try std.testing.expectError(error.BadMessage, Reader.init(good[0 .. good.len - 1], &.{}));
    // bool that isn't 0 or 1
    var bad = buf;
    bad[good.len - 1] = 2;
    var r = try Reader.init(bad[0..good.len], &.{});
    _ = try r.u32_();
    try std.testing.expectError(error.BadMessage, r.boolean());
    // bytes left over
    r = try Reader.init(good, &.{});
    _ = try r.u32_();
    try std.testing.expectError(error.BadMessage, r.finish());
    // a handle that came with the message but wasn't read
    r = try Reader.init(good, &.{99});
    _ = try r.u32_();
    _ = try r.boolean();
    try std.testing.expectError(error.BadMessage, r.finish());
}

test "bad strings and handle indexes are rejected" {
    var buf: [64]u8 = undefined;
    var w = Writer.init(&buf, 1);
    try w.string("ab");
    try w.handle(5);
    const m = w.done();

    var bad = buf;
    bad[8 + 2] = 0xff; // not UTF-8
    var r = try Reader.init(bad[0..m.bytes.len], m.handles);
    try std.testing.expectError(error.BadMessage, r.string());

    bad = buf;
    bad[m.bytes.len - 1] = 3; // handle 3, only 1 came with it
    r = try Reader.init(bad[0..m.bytes.len], m.handles);
    _ = try r.string();
    try std.testing.expectError(error.BadMessage, r.handle());
}

test "fuzz: a message that reads fine is the same when written again" {
    try std.testing.fuzz({}, fuzzReader, .{});
}

fn fuzzReader(_: void, smith: *std.testing.Smith) !void {
    var buf: [256]u8 = undefined;
    const message = buf[0..smith.slice(&buf)];
    if (message.len >= header_size and smith.boolWeighted(1, 15)) { // a good header, to get to the fields
        message[0..3].* = .{ 'T', 'Q', 1 };
        std.mem.writeInt(u32, message[4..8], @intCast(message.len - header_size), .little);
    }
    var handles: [17]u64 = undefined;
    for (&handles, 0..) |*h, i| h.* = i; // so reading one gives its index
    // often none: every one has to be read, so with more a message rarely ends well
    const count = if (smith.value(bool)) 0 else smith.valueRangeAtMost(u8, 0, handles.len);
    var r = Reader.init(message, handles[0..count]) catch return;

    var copy: [256]u8 = undefined;
    var w = Writer.init(&copy, r.kind);
    while (!smith.eos()) switch (smith.value(enum { u32, u64, boolean, string, handle })) {
        .u32 => try w.u32_(r.u32_() catch return),
        .u64 => try w.u64_(r.u64_() catch return),
        .boolean => try w.boolean(r.boolean() catch return),
        .string => try w.string(r.string() catch return),
        .handle => try w.bytes(&.{@intCast(r.handle() catch return)}),
    };
    r.finish() catch return;
    try std.testing.expectEqualSlices(u8, message, w.done().bytes);
}
