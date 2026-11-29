// Futexes: let user programs build their own mutexes. The fast path (lock is
// free) never comes here; only a program that has to wait calls
// futex_wait(&word, value): "sleep, if the word still is `value`". Unlocking
// calls futex_wake(&word).
//
// A futex is named by the *physical* address of the word, so two programs
// sharing a memory object share its futexes even at different addresses.
// Sleepers go into one of 64 queues by that address. wake wakes the whole
// queue, programs check their word again anyway.

const paging = @import("paging.zig");
const thread = @import("thread.zig");

var buckets: [64]thread.WaitQueue = @splat(.{});

fn bucket(phys: u64) *thread.WaitQueue {
    return &buckets[(phys >> 2) % buckets.len];
}

/// Physical address of the user word, if it's a real, aligned, mapped one.
fn physOf(address: u64) ?u64 {
    if (address % 4 != 0) return null;
    const space = thread.addressSpace();
    if (!paging.userCanAccess(space, address, 4, false)) return null;
    return paging.translate(space, address);
}

pub const Result = enum { woken, value_changed, bad_address };

/// Interrupts are off (syscall), so the word can't change between the check
/// and going to sleep: nobody else runs in between.
pub fn wait(address: u64, expected: u32) Result {
    const phys = physOf(address) orelse return .bad_address;
    const word: *const volatile u32 = @ptrFromInt(address);
    if (word.* != expected) return .value_changed;
    if (!thread.wasKilled()) thread.sleepOn(bucket(phys));
    return .woken;
}

pub fn wake(address: u64) bool {
    const phys = physOf(address) orelse return false;
    thread.wakeAll(bucket(phys));
    return true;
}
