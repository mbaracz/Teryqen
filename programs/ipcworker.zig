// ipcworker: started by ipcdemo with a channel as handle 2. Gets a greeting
// (a string and a handle) plus a reply channel, prints through the handle,
// answers on the reply channel.

const std = @import("std");
const sys = @import("sys.zig");
const msg = @import("msg.zig");

comptime {
    sys.start(main);
}

pub const panic = std.debug.FullPanic(sys.panic);

fn main() void {
    var buf: [128]u8 = undefined;
    var handles: [2]u64 = undefined;
    const got = sys.recv(sys.extra_handle, &buf, &handles) catch sys.exit(1);
    // the last handle is where the answer goes (sys.call puts it there)
    if (got.handles.len == 0) sys.exit(2);
    const reply_to = got.handles[got.handles.len - 1];
    var r = msg.Reader.init(got.bytes, got.handles[0 .. got.handles.len - 1]) catch sys.exit(3);
    const text = r.string() catch sys.exit(3);
    const out = r.handle() catch sys.exit(3);
    r.finish() catch sys.exit(3);
    if (r.kind != 1) sys.exit(3); // 1 = greeting, see ipcdemo

    var line: [160]u8 = undefined;
    const printed = std.fmt.bufPrint(&line, "ipcworker: got \"{s}\", printing with the handle I got\n", .{text}) catch sys.exit(4);
    _ = sys.write(out, printed) orelse sys.exit(4);

    var reply_buf: [64]u8 = undefined;
    var w = msg.Writer.init(&reply_buf, 2);
    w.string("thanks!") catch unreachable;
    sys.send(reply_to, w.done().bytes, &.{}) catch sys.exit(5);
}
