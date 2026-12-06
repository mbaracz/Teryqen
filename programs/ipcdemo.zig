// ipcdemo: talks to ipcworker over a channel. Calls it with a message (in
// the msg.zig format) that carries a string and a handle (a copy of my
// stdout, so it can print), gets the answer, then waits for the channel to
// say the worker is gone.

const std = @import("std");
const sys = @import("sys.zig");
const msg = @import("msg.zig");

comptime {
    sys.start(main);
}

pub const panic = std.debug.FullPanic(sys.panic);

const kind_greet = 1;
const kind_reply = 2;

fn main() void {
    const ch = sys.channel() orelse return fail("can't make a channel");
    const pid = sys.spawnFull("/bin/ipcworker", .{ .extra = ch.b }) orelse return fail("can't start ipcworker");
    sys.close(ch.b); // the worker has its own copy, I keep my end only

    const out = sys.duplicate(sys.stdout, .{ .write = true, .transfer = true }) orelse return fail("can't copy stdout");
    var buf: [128]u8 = undefined;
    var w = msg.Writer.init(&buf, kind_greet);
    w.string("hello worker") catch unreachable;
    w.handle(out) catch unreachable;
    const request = w.done();
    sys.print("ipcdemo: calling the worker with a string and a handle\n");

    var reply_buf: [128]u8 = undefined;
    var reply_handles: [1]u64 = undefined;
    const reply = sys.call(ch.a, request.bytes, request.handles, &reply_buf, &reply_handles) catch return fail("call failed");
    var r = msg.Reader.init(reply.bytes, reply.handles) catch return fail("bad reply");
    const text = r.string() catch return fail("bad reply");
    r.finish() catch return fail("bad reply");
    if (r.kind != kind_reply) return fail("bad reply");
    sys.printf("ipcdemo: worker replied \"{s}\"\n", .{text});

    _ = sys.wait(pid);
    if (sys.recv(ch.a, &buf, &reply_handles)) |_| {
        sys.print("ipcdemo: another message?\n");
    } else |err| {
        sys.printf("ipcdemo: after the worker exited: {s}\n", .{@errorName(err)});
    }
}

fn fail(why: []const u8) void {
    sys.printf("ipcdemo: {s}\n", .{why});
    sys.exit(1);
}
