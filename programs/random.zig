// random [count]: prints random bytes from the kernel, in hex (16 by default).

const std = @import("std");
const sys = @import("sys.zig");

comptime {
    sys.start(main);
}

pub const panic = std.debug.FullPanic(sys.panic);

fn main() void {
    var args_buf: [16]u8 = undefined;
    const arg = sys.args(&args_buf);
    const count = if (arg.len == 0) 16 else std.fmt.parseInt(usize, arg, 10) catch {
        sys.print("usage: random [count]\n");
        sys.exit(1);
    };
    var buf: [64]u8 = undefined;
    var left = count;
    while (left > 0) {
        const n = @min(buf.len, left);
        sys.random(buf[0..n]);
        for (buf[0..n]) |b| sys.printf("{x:0>2}", .{b});
        left -= n;
    }
    sys.print("\n");
}
