// hello [name]: asks the hello service for a greeting.

const std = @import("std");
const sys = @import("sys.zig");
const msg = @import("msg.zig");
const services = @import("services.zig");

comptime {
    sys.start(main);
}

pub const panic = std.debug.FullPanic(sys.panic);

fn main() void {
    var args_buf: [64]u8 = undefined;
    const args = sys.args(&args_buf);
    const name = if (args.len == 0) "world" else args;

    const hellod = services.lookup("hello") orelse {
        sys.print("hello: no hello service\n");
        sys.exit(1);
    };
    var buf: [128]u8 = undefined;
    var w = msg.Writer.init(&buf, services.greet_kind);
    w.string(name) catch sys.exit(1);
    const request = w.done();
    var reply_buf: [256]u8 = undefined;
    var reply_handles: [1]u64 = undefined;
    const reply = sys.call(hellod, request.bytes, request.handles, &reply_buf, &reply_handles) catch {
        sys.print("hello: the service didn't answer\n");
        sys.exit(1);
    };
    var r = msg.Reader.init(reply.bytes, reply.handles) catch sys.exit(1);
    const text = r.string() catch sys.exit(1);
    r.finish() catch sys.exit(1);
    sys.printf("{s}\n", .{text});
}
