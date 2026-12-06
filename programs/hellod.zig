// hellod: the first service. Answers "greet {name}" with a greeting.

const std = @import("std");
const sys = @import("sys.zig");
const msg = @import("msg.zig");
const services = @import("services.zig");

comptime {
    sys.start(main);
}

pub const panic = std.debug.FullPanic(sys.panic);

fn main() void {
    var buf: [256]u8 = undefined;
    var handles: [2]u64 = undefined;
    var count: u64 = 0;
    while (services.nextRequest(sys.extra_handle, &buf, &handles)) |req| {
        var request = req;
        if (request.reader.kind != services.greet_kind) {
            sys.close(request.reply_to);
            continue;
        }
        const name = request.reader.string() catch "?";
        request.reader.finish() catch {
            sys.close(request.reply_to);
            continue;
        };
        count += 1;
        var text_buf: [128]u8 = undefined;
        const text = std.fmt.bufPrint(&text_buf, "Hello, {s}! (hellod, greeting #{d})", .{ name, count }) catch "Hello!";
        var out_buf: [160]u8 = undefined;
        var w = msg.Writer.init(&out_buf, services.greeting_kind);
        w.string(text) catch {};
        services.sendReply(request, &w);
    }
}
