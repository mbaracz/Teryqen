// ps: the running programs, with their pid and uid.

const std = @import("std");
const sys = @import("sys.zig");

comptime {
    sys.start(main);
}

pub const panic = std.debug.FullPanic(sys.panic);

fn main() void {
    var buf: [2048]u8 = undefined;
    sys.print("PID  UID  PROGRAM\n");
    var lines = std.mem.tokenizeScalar(u8, sys.processList(&buf), '\n');
    while (lines.next()) |line| {
        var fields = std.mem.tokenizeScalar(u8, line, ' ');
        const pid = fields.next() orelse continue;
        const uid = fields.next() orelse continue;
        const name = fields.next() orelse continue;
        sys.printf("{s: >3}  {s: >4} {s}\n", .{ pid, uid, name });
    }
}
