// User mode (ring 3) and system calls.
//
// A user program calls the kernel with the `syscall` instruction:
//   rax = number, rdi/rsi/rdx = arguments, result comes back in rax
//   (all ones = error).
//   0 exit(code)            1 write(h, ptr, len)    2 yield()
//   3 read(h, ptr, len)     4 spawn(*SpawnArgs)     5 wait(pid)
//   6 open(ptr, len, flags) 7 close(h)              8 readdir(h, ptr, len)
//   9 args(ptr, len)        10 mkdir(ptr, len)      11 remove(ptr, len)
//  12 chdir(ptr, len)      13 getcwd(ptr, len)     14 sync()
//  15 sleep(ms)            16 uptime() -> ms       17 pipe() -> handles
//  18 handle_duplicate(h, rights) -> new handle    19 handle_reduce(h, rights)
//  20 channel_create() -> h0 | h1 << 32
//  21 channel_send(h, *SendArgs)   22 channel_recv(h, *RecvArgs) -> bytes
//  23 memory_create(size) -> h     24 memory_map(h, writable) -> address
//  25 memory_unmap(address)
//  26 event_create() -> h          27 event_signal(h, clear, set)
//  28 event_wait(h, mask) -> bits
//  29 futex_wait(address, value)   30 futex_wake(address)
//  31 process_list(ptr, len) -> bytes: "pid uid name" lines
//  32 unlock(ptr, len) -> files loaded (| 1 << 63 if the disk was new)
//  33 random(ptr, len): fills the buffer with random bytes
// futex_wait returns 0 when woken, `value_changed` (failed - 2) if the word
// wasn't `value` anymore.
// Paths can be relative to the current directory.
// Handles are small numbers, every one has rights (read, write, duplicate,
// transfer; process.Rights) that read/write/... check. Rights only shrink:
// a duplicate gets at most what the original has, reduce takes some away.
// Handle 0 is stdin, 1 stdout (the keyboard and the console, unless the
// program was started with a pipe there). open() with flags 1 creates the
// file (or empties it) for writing. pipe() returns read h | write h << 32,
// spawn takes a SpawnArgs (below): command line, handles for the new
// program's stdin/stdout/handle 2, whether Ctrl+C may stop it, its uid and
// syscall filter. Only uid 0 may give a program another uid, and the filter
// is ANDed with the caller's: it only ever shrinks. A syscall that isn't in
// a program's filter stops the program (exit code 159). Giving a
// handle to a program needs the transfer right.
// Channels (kernel/channel.zig): send and recv need more than 3 arguments,
// so they get a pointer to a struct (SendArgs/RecvArgs below). recv returns
// `peer_closed` when nothing is queued and the other end is gone.
// The CPU jumps to syscallEntry with the user's rsp still loaded, so the
// entry first switches to the thread's kernel stack.

const std = @import("std");
const cpu = @import("cpu.zig");
const gdt = @import("gdt.zig");
const thread = @import("thread.zig");
const serial = @import("serial.zig");
const console = @import("console.zig");
const process = @import("process.zig");
const keyboard = @import("keyboard.zig");
const fs = @import("fs.zig");
const datadisk = @import("datadisk.zig");
const timer = @import("timer.zig");
const pipe_mod = @import("pipe.zig");
const channel = @import("channel.zig");
const memory = @import("memory.zig");
const event = @import("event.zig");
const futex = @import("futex.zig");
const random = @import("random.zig");
const heap = @import("heap.zig");
const paging = @import("paging.zig");

const log = std.log.scoped(.syscall);

const EFER = 0xc0000080;
const STAR = 0xc0000081;
const LSTAR = 0xc0000082;
const FMASK = 0xc0000084;

// Used by syscallEntry. One CPU, so plain globals are fine.
export var kernel_rsp: u64 = 0; // set on every thread switch
export var user_rsp_scratch: u64 = 0;

pub var console_ready = false;

pub fn init() void {
    cpu.wrmsr(EFER, cpu.rdmsr(EFER) | 1); // SCE: syscall enable
    // kernel CS for syscall at bits 32..47; sysret uses (bits 48..63) + 8 for
    // SS and + 16 for CS, so 0x10 gives user data 0x18 and user code 0x20
    cpu.wrmsr(STAR, (@as(u64, 0x10) << 48) | (@as(u64, gdt.kernel_code) << 32));
    cpu.wrmsr(LSTAR, @intFromPtr(&syscallEntry));
    cpu.wrmsr(FMASK, 1 << 9); // interrupts off while in the kernel
}

/// Called by thread.zig when it switches to a thread with this kernel stack.
pub fn setKernelStack(top: u64) void {
    kernel_rsp = top;
    gdt.setKernelStack(top);
}

export fn syscallEntry() callconv(.naked) void {
    asm volatile (
        \\movq %%rsp, user_rsp_scratch(%%rip)
        \\movq kernel_rsp(%%rip), %%rsp
        // save what we need to go back, on the kernel stack (another thread
        // may do a syscall before we return, so not in a global)
        \\pushq user_rsp_scratch(%%rip)
        \\pushq %%rcx
        \\pushq %%r11
        // don't leak kernel values in the registers the handler is free to change
        \\pushq %%rdi
        \\pushq %%rsi
        \\pushq %%rdx
        \\pushq %%r8
        \\pushq %%r9
        \\pushq %%r10
        \\subq $8, %%rsp
        // handleSyscall(number, a, b, c)
        \\movq %%rdx, %%rcx
        \\movq %%rsi, %%rdx
        \\movq %%rdi, %%rsi
        \\movq %%rax, %%rdi
        \\callq handleSyscall
        \\addq $8, %%rsp
        \\popq %%r10
        \\popq %%r9
        \\popq %%r8
        \\popq %%rdx
        \\popq %%rsi
        \\popq %%rdi
        \\popq %%r11
        \\popq %%rcx
        \\popq %%rsp
        \\sysretq
    );
}

const failed = process.failed;

export fn handleSyscall(number: u64, a: u64, b: u64, c: u64) callconv(.c) u64 {
    // not on the program's list: that's a bug or an attack, stop it (exit is
    // always allowed, so it can end on its own)
    const p = process.current();
    if (number != 0 and (number >= 64 or p.filter & (@as(u64, 1) << @intCast(number)) == 0)) {
        log.err("thread {d}: syscall {d} isn't allowed for this program, stopping it", .{ thread.currentId(), number });
        process.exit(159);
    }
    const result = doSyscall(number, a, b, c);
    // Ctrl+C while in here: stop before going back to the program
    if (thread.wasKilled()) process.exit(130);
    return result;
}

fn doSyscall(number: u64, a: u64, b: u64, c: u64) u64 {
    const p = process.current();
    switch (number) {
        0 => {
            log.debug("thread {d}: program exited with {d}", .{ thread.currentId(), a });
            process.exit(a);
        },
        1 => {
            const data = userSlice(b, c, false) orelse return failed;
            const h = getHandle(p, a, .{ .write = true }) orelse return failed;
            switch (h.object) {
                .console => {
                    serial.write(data);
                    if (console_ready) console.write(data);
                    return data.len;
                },
                .pipe_write => |pipe| return pipe.write(data) orelse failed,
                .file => |*file| {
                    if (file.node.is_dir) return failed;
                    // writing past the end makes the file longer
                    const end = file.pos + data.len;
                    if (end > file.node.data.items.len) file.node.data.resize(heap.allocator, end) catch return failed;
                    @memcpy(file.node.data.items[file.pos..end], data);
                    file.pos = end;
                    return data.len;
                },
                else => return failed,
            }
        },
        2 => {
            thread.yield();
            return 0;
        },
        3 => {
            const buf = userSlice(b, c, true) orelse return failed;
            const h = getHandle(p, a, .{ .read = true }) orelse return failed;
            switch (h.object) {
                .keyboard => return keyboard.read(buf),
                .pipe_read => |pipe| return pipe.read(buf),
                .file => |*file| {
                    if (file.node.is_dir) return failed;
                    const left = file.node.data.items[@min(file.pos, file.node.data.items.len)..];
                    const n = @min(buf.len, left.len);
                    @memcpy(buf[0..n], left[0..n]);
                    file.pos += n;
                    return n;
                },
                else => return failed,
            }
        },
        4 => {
            const raw = userSlice(a, @sizeOf(SpawnArgs), false) orelse return failed;
            const args = std.mem.bytesToValue(SpawnArgs, raw[0..@sizeOf(SpawnArgs)]);
            const cmdline = userSlice(args.cmdline, args.cmdline_len, false) orelse return failed;
            return process.spawn(cmdline, .{
                .stdin = optionalHandle(p, args.stdin) orelse return failed,
                .stdout = optionalHandle(p, args.stdout) orelse return failed,
                .extra = optionalHandle(p, args.extra) orelse return failed,
                .interruptible = args.flags & 1 != 0,
                .uid = if (args.uid == no_uid) null else @intCast(args.uid),
                .filter = args.filter,
            }) orelse failed;
        },
        5 => return process.wait(a),
        6 => {
            var buf: [256]u8 = undefined;
            const path = p.resolve(userSlice(a, b, false) orelse return failed, &buf) orelse return failed;
            const node = (if (c == 1) fs.create(path, false) else fs.lookup(path)) catch return failed;
            const rights: process.Rights = if (c == 1 or node.is_dir) .all else .{ .read = true, .duplicate = true, .transfer = true };
            return addHandle(p, .{ .object = .{ .file = .{ .node = node } }, .rights = rights }) orelse failed;
        },
        7 => {
            const h = getHandle(p, a, .{}) orelse return failed;
            h.close();
            p.handles[a] = null;
            return 0;
        },
        8 => {
            // names of everything in the directory, one per line, "/" after
            // directories
            const buf = userSlice(b, c, true) orelse return failed;
            const h = getHandle(p, a, .{ .read = true }) orelse return failed;
            if (h.object != .file or !h.object.file.node.is_dir) return failed;
            const file = &h.object.file;
            var w: std.Io.Writer = .fixed(buf);
            for (file.node.children.items) |child| {
                w.print("{s}{s}\n", .{ child.getName(), if (child.is_dir) "/" else "" }) catch break;
            }
            return w.end;
        },
        9 => {
            const buf = userSlice(a, b, true) orelse return failed;
            const n = @min(buf.len, p.args().len);
            @memcpy(buf[0..n], p.args()[0..n]);
            return n;
        },
        10 => {
            var buf: [256]u8 = undefined;
            const path = p.resolve(userSlice(a, b, false) orelse return failed, &buf) orelse return failed;
            _ = fs.mkdir(path) catch return failed;
            return 0;
        },
        11 => {
            var buf: [256]u8 = undefined;
            const path = p.resolve(userSlice(a, b, false) orelse return failed, &buf) orelse return failed;
            const node = fs.lookup(path) catch return failed;
            // someone still using it would be left with a pointer to freed memory
            if (process.isOpen(node)) return failed;
            fs.remove(path) catch return failed;
            return 0;
        },
        12 => {
            var buf: [256]u8 = undefined;
            const path = p.resolve(userSlice(a, b, false) orelse return failed, &buf) orelse return failed;
            const node = fs.lookup(path) catch return failed;
            if (!node.is_dir or path.len > p.cwd.len) return failed;
            @memcpy(p.cwd[0..path.len], path);
            p.cwd_len = path.len;
            return 0;
        },
        13 => {
            const out = userSlice(a, b, true) orelse return failed;
            const n = @min(out.len, p.cwd_len);
            @memcpy(out[0..n], p.getCwd()[0..n]);
            return n;
        },
        14 => return datadisk.sync() catch failed,
        15 => {
            // timer ticks are 10 ms, round up
            thread.sleepTicks((a + 1000 / timer.hz - 1) / (1000 / timer.hz));
            return 0;
        },
        16 => return timer.ticksSinceBoot() * (1000 / timer.hz),
        17 => {
            const pipe = pipe_mod.create() orelse return failed;
            const r = addHandle(p, .{ .object = .{ .pipe_read = pipe }, .rights = .{ .read = true, .duplicate = true, .transfer = true } }) orelse {
                pipe.close(false);
                pipe.close(true);
                return failed;
            };
            const w = addHandle(p, .{ .object = .{ .pipe_write = pipe }, .rights = .{ .write = true, .duplicate = true, .transfer = true } }) orelse {
                p.handles[r] = null;
                pipe.close(false);
                pipe.close(true);
                return failed;
            };
            return r | (w << 32);
        },
        18 => {
            const h = getHandle(p, a, .{ .duplicate = true }) orelse return failed;
            var copy = h.dup();
            copy.rights = h.rights.intersect(@bitCast(@as(u8, @truncate(b))));
            return addHandle(p, copy) orelse {
                copy.close();
                return failed;
            };
        },
        19 => {
            const h = getHandle(p, a, .{}) orelse return failed;
            h.rights = h.rights.intersect(@bitCast(@as(u8, @truncate(b))));
            return 0;
        },
        20 => {
            const pair = channel.create() orelse return failed;
            const h0 = addHandle(p, .{ .object = .{ .channel = &pair.ends[0] }, .rights = .all }) orelse {
                pair.ends[0].close();
                pair.ends[1].close();
                return failed;
            };
            const h1 = addHandle(p, .{ .object = .{ .channel = &pair.ends[1] }, .rights = .all }) orelse {
                p.handles[h0] = null;
                pair.ends[0].close();
                pair.ends[1].close();
                return failed;
            };
            return h0 | (h1 << 32);
        },
        21 => return channelSend(p, a, b),
        22 => return channelRecv(p, a, b),
        23 => {
            const m = memory.create(a) orelse return failed;
            return addHandle(p, .{ .object = .{ .memory = m }, .rights = .all }) orelse {
                m.close();
                return failed;
            };
        },
        24 => {
            // mapping needs read; mapping it writable needs write too
            const writable = b != 0;
            const h = getHandle(p, a, .{ .read = true, .write = writable }) orelse return failed;
            if (h.object != .memory) return failed;
            return process.mapMemory(p, h.object.memory, writable) orelse failed;
        },
        25 => return if (process.unmapMemory(p, a)) 0 else failed,
        26 => {
            const e = event.create() orelse return failed;
            return addHandle(p, .{ .object = .{ .event = e }, .rights = .all }) orelse {
                e.close();
                return failed;
            };
        },
        27 => {
            const h = getHandle(p, a, .{ .write = true }) orelse return failed;
            if (h.object != .event) return failed;
            h.object.event.signal(@truncate(b), @truncate(c));
            return 0;
        },
        28 => {
            const h = getHandle(p, a, .{ .read = true }) orelse return failed;
            if (h.object != .event) return failed;
            const e = h.object.event;
            e.open(); // keep it alive while sleeping, even if the handle gets closed
            defer e.close();
            return e.wait(@truncate(b)) orelse failed;
        },
        29 => return switch (futex.wait(a, @truncate(b))) {
            .woken => 0,
            .value_changed => value_changed,
            .bad_address => failed,
        },
        30 => return if (futex.wake(a)) 0 else failed,
        31 => {
            const out = userSlice(a, b, true) orelse return failed;
            var w: std.Io.Writer = .fixed(out);
            process.list(&w);
            return w.end;
        },
        33 => {
            const out = userSlice(a, b, true) orelse return failed;
            random.bytes(out);
            return out.len;
        },
        32 => {
            const passphrase = userSlice(a, b, false) orelse return failed;
            const r = datadisk.unlock(passphrase) catch return failed;
            return r.files | (@as(u64, @intFromBool(r.new)) << 63);
        },
        else => return failed,
    }
}

const SpawnArgs = extern struct {
    cmdline: u64,
    cmdline_len: u64,
    stdin: u64, // handle + 1, 0 = mine
    stdout: u64,
    extra: u64,
    flags: u64, // bit 0: Ctrl+C may stop it
    uid: u64, // no_uid = mine
    filter: u64, // syscalls it may use (bit n = syscall n)
};
const no_uid = std.math.maxInt(u64);

/// For spawn: 0 = none, else handle + 1 (needs the transfer right).
/// Outer null = bad handle, inner null = none given.
fn optionalHandle(p: *process.Process, plus_one: u64) ??process.Handle {
    if (plus_one == 0) return @as(?process.Handle, null);
    const h = getHandle(p, plus_one - 1, .{ .transfer = true }) orelse return null;
    return h.*;
}

const SendArgs = extern struct { bytes: u64, bytes_len: u64, handles: u64, handles_len: u64 };
const RecvArgs = extern struct { bytes: u64, bytes_len: u64, handles: u64, handles_len: u64, got_handles: u64 };
pub const peer_closed = failed - 1;
pub const value_changed = failed - 2;

fn channelSend(p: *process.Process, h: u64, args_ptr: u64) u64 {
    const ep = (getHandle(p, h, .{ .write = true }) orelse return failed).object;
    if (ep != .channel) return failed;
    const raw = userSlice(args_ptr, @sizeOf(SendArgs), false) orelse return failed;
    const args = std.mem.bytesToValue(SendArgs, raw[0..@sizeOf(SendArgs)]);
    if (args.bytes_len > channel.max_bytes or args.handles_len > channel.max_handles) return failed;
    const bytes = userSliceBig(args.bytes, args.bytes_len, false) orelse return failed;
    const numbers_raw = userSlice(args.handles, args.handles_len * 8, false) orelse return failed;
    const numbers = std.mem.bytesAsSlice(u64, numbers_raw);
    // check everything before taking any handle away from the sender
    channel.canSend(ep.channel, bytes.len, numbers.len) catch |err| return if (err == error.PeerClosed) peer_closed else failed;
    var moving: [channel.max_handles]process.Handle = undefined;
    for (numbers, 0..) |n, i| {
        if (n == h) return failed; // not the end we send through
        for (numbers[0..i]) |earlier| if (earlier == n) return failed; // twice
        const moved = getHandle(p, n, .{ .transfer = true }) orelse return failed;
        // an end can't travel through its own channel
        if (moved.object == .channel and moved.object.channel.pair == ep.channel.pair) return failed;
        moving[i] = moved.*;
    }
    channel.send(ep.channel, bytes, moving[0..numbers.len]) catch return failed;
    for (numbers) |n| p.handles[n] = null; // they're in the message now
    return 0;
}

fn channelRecv(p: *process.Process, h: u64, args_ptr: u64) u64 {
    const ep = (getHandle(p, h, .{ .read = true }) orelse return failed).object;
    if (ep != .channel) return failed;
    const raw = userSlice(args_ptr, @sizeOf(RecvArgs), true) orelse return failed;
    const args = std.mem.bytesToValue(RecvArgs, raw[0..@sizeOf(RecvArgs)]);
    const m = channel.waitMessage(ep.channel) orelse return peer_closed;
    // the buffers have to be big enough, otherwise the message stays queued
    if (m.bytes.len > args.bytes_len or m.handle_count > args.handles_len) return failed;
    const bytes = userSliceBig(args.bytes, m.bytes.len, true) orelse return failed;
    const numbers_raw = userSlice(args.handles, m.handle_count * 8, true) orelse return failed;
    var free_slots: usize = 0;
    for (p.handles) |slot| {
        if (slot == null) free_slots += 1;
    }
    if (free_slots < m.handle_count) return failed;
    @memcpy(bytes, m.bytes);
    const numbers = std.mem.bytesAsSlice(u64, numbers_raw);
    for (m.handles[0..m.handle_count], 0..) |moved, i| numbers[i] = addHandle(p, moved).?;
    std.mem.writeInt(u64, raw[@offsetOf(RecvArgs, "got_handles")..][0..8], m.handle_count, .little);
    const len = m.bytes.len;
    channel.take(ep.channel);
    return len;
}

/// Like userSlice, for buffers bigger than a page (channel messages).
fn userSliceBig(ptr: u64, len: u64, kernel_writes: bool) ?[]u8 {
    if (len > channel.max_bytes) return null;
    if (!paging.userCanAccess(thread.addressSpace(), ptr, len, kernel_writes)) return null;
    return @as([*]u8, @ptrFromInt(ptr))[0..len];
}

/// The handle, if the program has it and it has (at least) `needed` rights.
fn getHandle(p: *process.Process, n: u64, needed: process.Rights) ?*process.Handle {
    if (n >= p.handles.len) return null;
    if (p.handles[n]) |*h| {
        const want: u8 = @bitCast(needed);
        if (@as(u8, @bitCast(h.rights)) & want != want) return null;
        return h;
    }
    return null;
}

fn addHandle(p: *process.Process, h: process.Handle) ?u64 {
    for (&p.handles, 0..) |*slot, n| {
        if (slot.* != null) continue;
        slot.* = h;
        return n;
    }
    return null; // too many open handles
}

/// A buffer from the user. It has to be memory the program can really use
/// (mapped, user, writable if the kernel writes into it), checked in its page
/// tables; a bad pointer makes the syscall fail instead of crashing the kernel.
fn userSlice(ptr: u64, len: u64, kernel_writes: bool) ?[]u8 {
    if (len > 4096) return null;
    if (!paging.userCanAccess(thread.addressSpace(), ptr, len, kernel_writes)) return null;
    return @as([*]u8, @ptrFromInt(ptr))[0..len];
}
