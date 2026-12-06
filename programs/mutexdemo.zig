// mutexdemo: two programs count to 20000 together in shared memory, 10000
// each, with a mutex around every +1. The yield inside the locked part makes
// sure they really get in each other's way. Without the mutex the result
// would be wrong. The child says it's done with an event.

const std = @import("std");
const sys = @import("sys.zig");

comptime {
    sys.start(main);
}

pub const panic = std.debug.FullPanic(sys.panic);

const Shared = extern struct {
    mutex: sys.Mutex = .{},
    counter: u64 = 0,
};

const rounds = 10_000;

fn main() void {
    var args_buf: [32]u8 = undefined;
    if (std.mem.eql(u8, sys.args(&args_buf), "child")) return child();

    const mem = sys.memoryCreate(4096) orelse return fail("can't make memory");
    const shared: *Shared = @ptrCast(@alignCast(sys.memoryMap(mem, 4096, true) orelse return fail("can't map it")));
    shared.* = .{};
    const done = sys.eventCreate() orelse return fail("can't make an event");
    const ch = sys.channel() orelse return fail("can't make a channel");
    _ = sys.spawnFull("/bin/mutexdemo child", .{ .extra = ch.b }) orelse return fail("can't start the child");
    sys.close(ch.b);
    // the child gets its own handles to the memory and the event
    const mem2 = sys.duplicate(mem, .{ .read = true, .write = true, .transfer = true }).?;
    const done2 = sys.duplicate(done, .{ .write = true, .transfer = true }).?;
    sys.send(ch.a, "", &.{ mem2, done2 }) catch return fail("send failed");

    count(shared);
    _ = sys.eventWait(done, 1);
    sys.printf("mutexdemo: counter = {d} (should be {d}), mutex {s}\n", .{
        shared.counter, 2 * rounds, if (shared.mutex.state == 0) "free" else "still taken!",
    });
}

fn child() void {
    var buf: [1]u8 = undefined;
    var handles: [2]u64 = undefined;
    const msg = sys.recv(sys.extra_handle, &buf, &handles) catch sys.exit(1);
    const shared: *Shared = @ptrCast(@alignCast(sys.memoryMap(msg.handles[0], 4096, true) orelse sys.exit(2)));
    count(shared);
    sys.eventSignal(msg.handles[1], 0, 1);
}

fn count(shared: *Shared) void {
    for (0..rounds) |_| {
        shared.mutex.lock();
        const before = shared.counter;
        sys.yield(); // let the other one try to get in here
        shared.counter = before + 1;
        shared.mutex.unlock();
    }
}

fn fail(why: []const u8) void {
    sys.printf("mutexdemo: {s}\n", .{why});
    sys.exit(1);
}
