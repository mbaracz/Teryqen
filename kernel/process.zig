// User programs: loading one into its own address space, its open files,
// exit and wait. The pid is just the index in the table.

const std = @import("std");
const cpu = @import("cpu.zig");
const gdt = @import("gdt.zig");
const pmm = @import("pmm.zig");
const paging = @import("paging.zig");
const thread = @import("thread.zig");
const elf = @import("elf.zig");
const fs = @import("fs.zig");
const Pipe = @import("pipe.zig").Pipe;
const channel = @import("channel.zig");
const MemoryObject = @import("memory.zig").MemoryObject;
const Event = @import("event.zig").Event;

const log = std.log.scoped(.process);

const stack_top: u64 = 0x7fff_ffff_f000;
const stack_pages = 4; // 16 KiB, std.fmt in Debug mode wants quite a bit

pub const failed = std.math.maxInt(u64);

pub const File = struct {
    node: *fs.Node,
    pos: usize = 0,
};

/// What a handle can do. Rights can only be taken away, never added: a
/// duplicate gets at most what the original has.
pub const Rights = packed struct(u8) {
    read: bool = false,
    write: bool = false,
    duplicate: bool = false, // may make copies of this handle
    transfer: bool = false, // may give it to another program
    _: u4 = 0,

    pub const all: Rights = .{ .read = true, .write = true, .duplicate = true, .transfer = true };

    pub fn intersect(a: Rights, b: Rights) Rights {
        return @bitCast(@as(u8, @bitCast(a)) & @as(u8, @bitCast(b)));
    }
};

/// What a handle points at.
pub const Object = union(enum) {
    keyboard,
    console,
    file: File,
    pipe_read: *Pipe,
    pipe_write: *Pipe,
    channel: *channel.Endpoint,
    memory: *MemoryObject,
    event: *Event,

    /// Another handle to the same thing (pipe and channel ends count users).
    pub fn dup(o: Object) Object {
        switch (o) {
            .pipe_read => |p| p.open(false),
            .pipe_write => |p| p.open(true),
            .channel => |e| e.open(),
            .memory => |m| m.open(),
            .event => |e| e.open(),
            else => {},
        }
        return o;
    }

    pub fn close(o: Object) void {
        switch (o) {
            .pipe_read => |p| p.close(false),
            .pipe_write => |p| p.close(true),
            .channel => |e| e.close(),
            .memory => |m| m.close(),
            .event => |e| e.close(),
            else => {},
        }
    }
};

/// A program's handle: what it points at + what the program may do with it.
/// Handles are numbers (slots in the program's table); 0 is stdin and 1
/// stdout, from whoever started the program.
pub const Handle = struct {
    object: Object,
    rights: Rights,

    pub fn dup(h: Handle) Handle {
        return .{ .object = h.object.dup(), .rights = h.rights };
    }

    pub fn close(h: Handle) void {
        h.object.close();
    }
};

pub const all_syscalls: u64 = std.math.maxInt(u64);

/// What spawn is asked to do, besides running `cmdline`.
pub const SpawnOptions = struct {
    stdin: ?Handle = null, // null = the caller's
    stdout: ?Handle = null,
    extra: ?Handle = null, // becomes handle 2
    interruptible: bool = false,
    uid: ?u32 = null, // null = the caller's; only uid 0 may pick another
    filter: u64 = all_syscalls, // ANDed with the caller's
};

pub const Mapping = struct { address: u64, object: *MemoryObject };

/// Where memory_map puts things, far from the program and its stack.
const map_area_start: u64 = elf.max_address;
const map_area_end: u64 = 0x2000_0000_0000;

/// Maps the memory object's pages into the calling program. Writable only
/// if asked for (and the handle allows it). Returns the address.
pub fn mapMemory(p: *Process, m: *MemoryObject, writable: bool) ?u64 {
    const slot = for (&p.mappings) |*slot| {
        if (slot.* == null) break slot;
    } else return null;
    const address = p.next_map;
    if (address + m.size() > map_area_end) return null;
    const flags = paging.USER | paging.NO_EXECUTE | (if (writable) paging.WRITABLE else 0);
    for (m.frames, 0..) |frame, i| paging.mapIn(thread.addressSpace(), address + i * pmm.page_size, frame, flags);
    p.next_map = address + m.size() + pmm.page_size; // + a gap, so mappings don't touch
    m.open(); // the mapping keeps it alive too
    slot.* = .{ .address = address, .object = m };
    return address;
}

pub fn unmapMemory(p: *Process, address: u64) bool {
    for (&p.mappings) |*slot| {
        const mapping = slot.* orelse continue;
        if (mapping.address != address) continue;
        // just the page table entries: the pages belong to the object
        for (0..mapping.object.frames.len) |i| _ = paging.unmapIn(thread.addressSpace(), address + i * pmm.page_size);
        mapping.object.close();
        slot.* = null;
        return true;
    }
    return false;
}

const keyboard_handle: Handle = .{ .object = .keyboard, .rights = .{ .read = true, .duplicate = true, .transfer = true } };
const console_handle: Handle = .{ .object = .console, .rights = .{ .write = true, .duplicate = true, .transfer = true } };

pub const Process = struct {
    used: bool = false,
    done: bool = false,
    exit_code: u64 = 0,
    waiters: thread.WaitQueue = .{}, // threads in wait() for this one
    // the whole command line, "bin/cat /etc/motd"; the program asks for it
    // with the args syscall
    cmdline: [128]u8 = undefined,
    cmdline_len: usize = 0,
    handles: [16]?Handle = .{ keyboard_handle, console_handle } ++ .{null} ** 14,
    // current directory, always a full path starting with /
    cwd: [128]u8 = .{'/'} ++ .{0} ** 127,
    cwd_len: usize = 1,
    exe: ?*fs.Node = null, // the program file, found by spawn
    // memory objects mapped into this program (memory_map)
    mappings: [16]?Mapping = @splat(null),
    next_map: u64 = map_area_start,
    thread: ?*thread.Thread = null, // set once it runs
    killed: bool = false, // Ctrl+C came before it even started
    // Ctrl+C stops it. The shell says so for what it starts, and children
    // of such a program are too; services and the shell itself aren't.
    interruptible: bool = false,
    // who it runs as: 0 = the system (svcmgr), services get their own, the
    // shell and its programs 1000. Fixed when it starts.
    uid: u32 = 0,
    // which syscalls it may use, bit n = syscall n. Only ever gets smaller:
    // a program can't give its children more than it has.
    filter: u64 = all_syscalls,

    pub fn args(p: *const Process) []const u8 {
        return p.cmdline[0..p.cmdline_len];
    }

    pub fn getCwd(p: *const Process) []const u8 {
        return p.cwd[0..p.cwd_len];
    }

    /// Turns `path` into a full path in `buf`: relative ones start at the
    /// current directory, "." and ".." are worked out.
    pub fn resolve(p: *const Process, path: []const u8, buf: *[256]u8) ?[]const u8 {
        var parts: [32][]const u8 = undefined;
        var count: usize = 0;
        const starts = if (path.len > 0 and path[0] == '/') "" else p.getCwd();
        for ([_][]const u8{ starts, path }) |piece| {
            var it = std.mem.tokenizeScalar(u8, piece, '/');
            while (it.next()) |part| {
                if (std.mem.eql(u8, part, ".")) continue;
                if (std.mem.eql(u8, part, "..")) {
                    count -|= 1; // ".." in / stays in /
                    continue;
                }
                if (count == parts.len) return null;
                parts[count] = part;
                count += 1;
            }
        }
        var w: std.Io.Writer = .fixed(buf);
        if (count == 0) w.writeAll("/") catch return null;
        for (parts[0..count]) |part| w.print("/{s}", .{part}) catch return null;
        return w.buffered();
    }
};
var processes: [16]Process = @splat(.{});

/// The process of the calling thread (only call from a user program's thread).
pub fn current() *Process {
    return @ptrFromInt(thread.process());
}

/// Is this file open in any program? (then it can't be removed)
pub fn isOpen(node: *fs.Node) bool {
    for (&processes) |*p| {
        if (!p.used) continue;
        if (p.exe == node and !p.done) return true;
        for (p.handles) |h| {
            if (h != null and h.?.object == .file and h.?.object.file.node == node) return true;
        }
    }
    return false;
}

/// Starts the program named by the first word of `cmdline`. Returns its pid.
/// The new program starts in the caller's current directory (or / if the
/// kernel starts it), with the caller's stdin/stdout unless `stdin`/`stdout`
/// say otherwise. `extra` becomes its handle 2 (a channel to talk to it).
pub fn spawn(cmdline: []const u8, o: SpawnOptions) ?u64 {
    if (cmdline.len > 128) return null;
    var words = std.mem.tokenizeScalar(u8, cmdline, ' ');
    const path = words.next() orelse return null;
    const parent: ?*Process = if (thread.process() != 0) current() else null;
    const parent_uid: u32 = if (parent) |pp| pp.uid else 0;
    if (o.uid) |uid| {
        if (uid != parent_uid and parent_uid != 0) return null; // only the system picks uids
    }
    var buf: [256]u8 = undefined;
    const full = if (parent) |pp| pp.resolve(path, &buf) orelse return null else path;
    const file = fs.lookup(full) catch return null;
    if (file.is_dir) return null;
    const irq = cpu.disableInterrupts();
    defer cpu.restoreInterrupts(irq);
    for (&processes, 0..) |*p, pid| {
        if (p.used) continue;
        // copy it: the caller's memory isn't visible from the new thread
        p.* = .{ .used = true, .cmdline_len = cmdline.len };
        @memcpy(p.cmdline[0..cmdline.len], cmdline);
        if (parent) |pp| {
            p.cwd = pp.cwd;
            p.cwd_len = pp.cwd_len;
        }
        p.interruptible = o.interruptible or (parent != null and parent.?.interruptible);
        const in = o.stdin orelse if (parent) |pp| pp.handles[0] orelse keyboard_handle else keyboard_handle;
        const out = o.stdout orelse if (parent) |pp| pp.handles[1] orelse console_handle else console_handle;
        p.handles[0] = in.dup();
        p.handles[1] = out.dup();
        if (o.extra) |e| p.handles[2] = e.dup();
        p.uid = o.uid orelse parent_uid;
        p.filter = o.filter & (if (parent) |pp| pp.filter else all_syscalls);
        p.exe = file;
        _ = thread.spawn(run, @intFromPtr(p)) catch {
            for (p.handles) |h| if (h) |hh| hh.close();
            p.used = false;
            return null;
        };
        return pid;
    }
    return null; // table full
}

/// Waits for the program to end, returns its exit code.
pub fn wait(pid: u64) u64 {
    if (pid >= processes.len or !processes[pid].used) return failed;
    const p = &processes[pid];
    while (!p.done) {
        if (thread.wasKilled()) return failed;
        thread.sleepOn(&p.waiters);
    }
    p.used = false;
    return p.exit_code;
}

/// One line per running program: "pid uid name", for ps.
pub fn list(w: *std.Io.Writer) void {
    for (&processes, 0..) |*p, pid| {
        if (!p.used or p.done) continue;
        var words = std.mem.tokenizeScalar(u8, p.args(), ' ');
        w.print("{d} {d} {s}\n", .{ pid, p.uid, words.next() orelse "?" }) catch return;
    }
}

/// Ctrl+C: stops every interruptible program (what the shell started).
/// Called from the keyboard interrupt. Returns how many it stopped.
pub fn interruptAll() usize {
    var count: usize = 0;
    for (&processes) |*p| {
        if (!p.used or p.done or !p.interruptible) continue;
        p.killed = true;
        if (p.thread) |t| thread.kill(t);
        count += 1;
    }
    return count;
}

/// Thread entry: load the program into a new address space, give it a
/// stack, then drop to ring 3. `arg` is its *Process.
fn run(arg: usize) callconv(.c) noreturn {
    const p: *Process = @ptrFromInt(arg);
    thread.setProcess(arg);
    {
        const irq = cpu.disableInterrupts();
        defer cpu.restoreInterrupts(irq);
        p.thread = thread.currentThread();
        if (p.killed) thread.kill(p.thread.?);
    }
    var words = std.mem.tokenizeScalar(u8, p.args(), ' ');
    const path = words.next().?;
    const space = paging.newAddressSpace();
    thread.setAddressSpace(space);
    const entry = elf.load(space, p.exe.?.data.items) catch |err| {
        log.err("thread {d}: can't load {s}: {s}", .{ thread.currentId(), path, @errorName(err) });
        exit(failed);
    };
    for (1..stack_pages + 1) |i| {
        const frame = pmm.alloc() orelse @panic("no memory for the user stack");
        @memset(pmm.toVirt([4096]u8, frame), 0);
        paging.mapIn(space, stack_top - i * 4096, frame, paging.USER | paging.WRITABLE | paging.NO_EXECUTE);
    }

    log.debug("thread {d}: {s} entering ring 3 at 0x{x}", .{ thread.currentId(), path, entry });
    // iretq pops rip, cs, rflags, rsp, ss. Interrupts on (0x202) in user mode.
    asm volatile (
        \\pushq %[ss]
        \\pushq %[rsp]
        \\pushq $0x202
        \\pushq %[cs]
        \\pushq %[rip]
        \\iretq
        :
        : [ss] "r" (@as(u64, gdt.user_data)),
          [rsp] "r" (stack_top),
          [cs] "r" (@as(u64, gdt.user_code)),
          [rip] "r" (entry),
    );
    unreachable;
}

/// The program is done (exit or crash): tell whoever waits, free its whole
/// address space, end the thread.
pub fn exit(code: u64) noreturn {
    if (thread.process() != 0) {
        const p = current();
        for (&p.handles) |*slot| {
            if (slot.*) |h| h.close();
            slot.* = null;
        }
        // shared pages first: freeAddressSpace below would free them too
        for (p.mappings) |m| if (m) |mapping| {
            _ = unmapMemory(p, mapping.address);
        };
        p.exit_code = code;
        p.done = true;
        thread.wakeAll(&p.waiters);
    }
    const space = thread.addressSpace();
    thread.setAddressSpace(0); // can't free the page tables we're running on
    paging.freeAddressSpace(space);
    thread.exit();
}

test "fuzz: resolved paths are absolute and have no . or .. left" {
    try std.testing.fuzz({}, fuzzResolve, .{});
}

fn fuzzResolve(_: void, smith: *std.testing.Smith) !void {
    const letters = [_]std.testing.Smith.Weight{ .rangeAtMost(u8, 0, 255, 1), .value(u8, '/', 200), .value(u8, '.', 200) };
    var p: Process = .{};
    var buf: [256]u8 = undefined;
    for (0..2) |_| { // the second one starts in the directory the first one gave
        var path_buf: [300]u8 = undefined;
        const path = path_buf[0..smith.sliceWeightedBytes(&path_buf, &letters)];
        const full = p.resolve(path, &buf) orelse return;
        try std.testing.expect(full[0] == '/');
        var parts = std.mem.splitScalar(u8, full[1..], '/');
        if (full.len > 1) while (parts.next()) |part| {
            try std.testing.expect(part.len > 0 and !std.mem.eql(u8, part, ".") and !std.mem.eql(u8, part, ".."));
        };
        if (full.len > p.cwd.len) return;
        @memcpy(p.cwd[0..full.len], full);
        p.cwd_len = full.len;
    }
}
