// svcmgr: the first program the kernel starts. Starts the services in the
// table below, then the shell, and answers lookups: "which handle do I send
// to, to talk to <name>?".
//
// A service only gets one handle: the read end of its own request channel
// (as handle 2). svcmgr keeps the write end and hands out copies that can
// only send. svcmgr runs as uid 0, the only one that can give programs
// another uid.

const std = @import("std");
const sys = @import("sys.zig");
const msg = @import("msg.zig");
const services = @import("services.zig");

comptime {
    sys.start(main);
}

pub const panic = std.debug.FullPanic(sys.panic);

// Every service runs as its own uid and may only use the syscalls it needs.
// A service that calls anything else gets stopped by the kernel.
const Service = struct {
    name: []const u8,
    path: []const u8,
    uid: u32,
    filter: u64,
    send_end: u64 = 0,
};

var table = [_]Service{
    .{ .name = "hello", .path = "/bin/hellod", .uid = 100, .filter = sys.filterOf(&.{ .channel_recv, .channel_send, .close }) },
};

const shell_uid = 1000;

fn main() void {
    for (&table) |*service| {
        const ch = sys.channel() orelse continue;
        // the service may only read from its end
        sys.reduce(ch.b, .{ .read = true, .transfer = true });
        if (sys.spawnFull(service.path, .{ .extra = ch.b, .uid = service.uid, .filter = service.filter }) == null) {
            sys.printf("svcmgr: can't start {s}\n", .{service.path});
            sys.close(ch.a);
            sys.close(ch.b);
            continue;
        }
        sys.close(ch.b);
        service.send_end = ch.a;
    }

    // my own request channel: I read from one end, the shell gets the other
    const mine = sys.channel() orelse return sys.print("svcmgr: can't make a channel\n");
    sys.reduce(mine.b, .{ .write = true, .duplicate = true, .transfer = true });
    if (sys.spawnFull("/bin/shell", .{ .extra = mine.b, .uid = shell_uid }) == null) return sys.print("svcmgr: can't start the shell\n");
    sys.close(mine.b);

    var buf: [256]u8 = undefined;
    var handles: [2]u64 = undefined;
    while (services.nextRequest(mine.a, &buf, &handles)) |req| {
        var request = req;
        var out_buf: [32]u8 = undefined;
        var w = msg.Writer.init(&out_buf, services.not_found_kind);
        if (request.reader.kind == services.lookup_kind) {
            if (request.reader.string()) |name| {
                if (request.reader.finish()) |_| {
                    if (find(name)) |send_end| {
                        // a copy that can only send (and be passed on)
                        if (sys.duplicate(send_end, .{ .write = true, .duplicate = true, .transfer = true })) |copy| {
                            w = msg.Writer.init(&out_buf, services.found_kind);
                            w.handle(copy) catch {};
                        }
                    }
                } else |_| {}
            } else |_| {}
        }
        services.sendReply(request, &w);
    }
}

fn find(name: []const u8) ?u64 {
    for (table) |service| {
        if (std.mem.eql(u8, service.name, name) and service.send_end != 0) return service.send_end;
    }
    return null;
}
