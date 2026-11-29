// Events: 32 bits that one program sets and another waits for ("I'm done",
// "there's data"). Waiting needs the read right, signalling the write right.

const heap = @import("heap.zig");
const thread = @import("thread.zig");

pub const Event = struct {
    bits: u32 = 0,
    refs: u32 = 1,
    waiters: thread.WaitQueue = .{},

    pub fn open(e: *Event) void {
        e.refs += 1;
    }

    pub fn close(e: *Event) void {
        e.refs -= 1;
        if (e.refs == 0) heap.allocator.destroy(e);
    }

    /// Clears `clear`, then sets `set`, and wakes everyone waiting.
    pub fn signal(e: *Event, clear: u32, set: u32) void {
        e.bits = (e.bits & ~clear) | set;
        thread.wakeAll(&e.waiters);
    }

    /// Waits until one of the bits in `mask` is set, returns all the bits.
    /// Interrupts off (syscall).
    pub fn wait(e: *Event, mask: u32) ?u32 {
        while (e.bits & mask == 0) {
            if (thread.wasKilled()) return null;
            thread.sleepOn(&e.waiters);
        }
        return e.bits;
    }
};

pub fn create() ?*Event {
    const e = heap.allocator.create(Event) catch return null;
    e.* = .{};
    return e;
}
