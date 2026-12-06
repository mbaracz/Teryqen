// Talking to svcmgr: programs started from the shell get a channel to it as
// handle 2 and find services by name with lookup(). They get a handle that
// can only *send* to the service: requests go in, nobody can read other
// programs' requests.
//
// Messages (msg.zig format), every request ends with a reply channel
// (sys.call puts it there):
//   svcmgr:  lookup {name}         -> found {service handle} | not_found {}
//   hellod:  greet {name}          -> greeting {text}

const std = @import("std");
const sys = @import("sys.zig");
const msg = @import("msg.zig");

pub const lookup_kind = 1;
pub const found_kind = 2;
pub const not_found_kind = 3;

pub const greet_kind = 10;
pub const greeting_kind = 11;

/// A handle to send requests to the service called `name`.
pub fn lookup(name: []const u8) ?u64 {
    var buf: [64]u8 = undefined;
    var w = msg.Writer.init(&buf, lookup_kind);
    w.string(name) catch return null;
    const request = w.done();
    var reply_buf: [16]u8 = undefined;
    var reply_handles: [1]u64 = undefined;
    const reply = sys.call(sys.extra_handle, request.bytes, request.handles, &reply_buf, &reply_handles) catch return null;
    var r = msg.Reader.init(reply.bytes, reply.handles) catch return null;
    if (r.kind != found_kind) return null;
    const service = r.handle() catch return null;
    r.finish() catch return null;
    return service;
}

/// A request that came in to a service (or svcmgr): its kind, a reader for
/// its fields and where to send the answer.
pub const Request = struct {
    reader: msg.Reader,
    reply_to: u64,
};

/// Waits for the next request on `endpoint`. Broken ones are dropped.
pub fn nextRequest(endpoint: u64, buf: []u8, handles: []u64) ?Request {
    while (true) {
        const got = sys.recv(endpoint, buf, handles) catch return null; // nobody can send anymore
        if (got.handles.len == 0) continue; // no reply channel, can't answer
        const reply_to = got.handles[got.handles.len - 1];
        const reader = msg.Reader.init(got.bytes, got.handles[0 .. got.handles.len - 1]) catch {
            sys.close(reply_to);
            continue;
        };
        return .{ .reader = reader, .reply_to = reply_to };
    }
}

/// Sends the answer and closes the reply channel.
pub fn sendReply(req: Request, w: *msg.Writer) void {
    const m = w.done();
    sys.send(req.reply_to, m.bytes, m.handles) catch {};
    sys.close(req.reply_to);
}
