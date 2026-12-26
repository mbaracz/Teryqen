# Status

`zig build run` makes a disk image (GPT + FAT32 EFI partition, built by
tools/mkimage.zig) and boots it in QEMU through Limine. It prints
"hello from teryqen!" on the serial port and draws it on the screen with
my own little font.

CPU exceptions go to my own handlers now (GDT + IDT). int3 returns, anything
else prints the exception and all registers on serial and stops, instead
of QEMU silently rebooting. Page faults also show the address.

Logging goes through std.log to serial (log.info, log.err...). A panic
prints a backtrace (addresses, addr2line turns them into function names).

Physical memory: the kernel reads Limine's memory map and hands out 4 KiB
frames with a buddy allocator (kernel/buddy.zig, tested with `zig build
test`; kernel/pmm.zig sets it up). Physical memory is reached through
Limine's direct map (HHDM).

The kernel runs on its own page tables now (kernel/paging.zig): code is
read+execute, rodata read only, data read+write, and nothing is writable and
executable at the same time. Writing to kernel code page faults.

There's a kernel heap (kernel/heap.zig) that is a std.mem.Allocator, so
std.ArrayList works in the kernel.

Timer: the local APIC (x2APIC mode) interrupts 100 times a second, measured
against the PIT at boot. Interrupts are on; the kernel sleeps with hlt and
shows the uptime on screen.

Kernel threads (kernel/thread.zig): spawn, yield, exit, round robin. The
timer switches threads every 20 ms, so a thread that never yields can't keep
the CPU. Heap and pmm turn interrupts off while they work, so a switch in the
middle can't break them.

Keyboard + console: the PS/2 keyboard sends an interrupt for every key
(IRQ 1). The I/O APIC is found through the ACPI tables (MADT, kernel/acpi.zig)
and routes it to vector 33 (kernel/ioapic.zig); without an I/O APIC a thread
polls the keyboard instead. The text console on the screen
(kernel/console.zig) scrolls. Typed keys go to whoever calls read().

Services: the kernel starts svcmgr (programs/svcmgr.zig), which starts the
services in its table and then the shell. A service gets one handle, the
read end of its request channel. Programs started from the shell get a
channel to svcmgr as handle 2 and find services by name (services.lookup),
getting a handle that can only send requests. hellod is the first service,
`hello [name]` asks it for a greeting. Ctrl+C only stops what the shell
started (and their children), never services.

Every program has a uid, fixed when it starts (0 = svcmgr, hellod 100, the
shell and its programs 1000; only uid 0 can hand out another one), and a
syscall filter: a bit per syscall it may use. Children get at most their
parent's filter; calling something outside it stops the program (exit code
159). hellod may only use channel_recv, channel_send and close. `ps` lists
programs with their uid.

There's a shell (programs/shell.zig)! It runs /bin/<name> with the rest of the
line as arguments and waits for it to finish; `help`, `echo` (also `echo text >
file`), `cd`, `pwd`, `unlock` and `sync` are built in. Pipes work (`ls /bin |
wc`, kernel/pipe.zig, 4 KiB buffer), and so do `> file` and `< file` for
programs (the shell opens the file and passes it as the program's stdout/stdin).
Ctrl+C stops the running programs (not the shell; at the prompt it drops the
line), Ctrl+D ends input for a program reading the keyboard (cat, wc). Programs:
ps, ls, cat, wc, random, mkdir, rm, sleep, uptime, hello, and the demos ipcdemo,
shmdemo, mutexdemo. Every program has a current directory (inherited from
whoever started it), paths can be relative and use "..".

Handles: what a program has open are handles (like Fuchsia's): each has rights
(read, write, duplicate, transfer) that the syscalls check, and rights can only
be taken away, never added. Handle 0/1 (stdin and stdout) come from whoever
started the program: keyboard and console, or a pipe; spawn can give one more
handle as handle 2. Syscalls: exit, write, yield, read, spawn, wait, open,
close, readdir, args, mkdir, remove, chdir, getcwd, sync, unlock, sleep, uptime,
pipe, handle_duplicate, handle_reduce, channel_create, channel_send,
channel_recv, memory_create, memory_map, memory_unmap, event_create,
event_signal, event_wait, futex_wait, futex_wake, process_list, random. spawn
takes a struct (handles, Ctrl+C, uid, filter).

Channels (kernel/channel.zig): pairs of endpoints, messages of up to 64 KiB
with up to 16 handles that move from the sender to the receiver (transfer
right needed, rights stay the same). At most 16 messages wait per endpoint.
Receiving waits for a message, or says "peer closed" when the other end is
gone. Messages use a small format (programs/msg.zig: header + fields, read
strictly, tested with `zig build test`), and sys.call sends a request with
a fresh reply channel and waits for the answer. `ipcdemo` + `ipcworker` show
it: the demo calls the worker with a string and a copy of its stdout handle,
the worker prints through it and replies.

Shared memory (kernel/memory.zig): memory_create makes zeroed pages behind a
handle; memory_map puts them into the program (writable only with the write
right, never executable), so two programs can share pages: send the handle
over a channel and map it on the other side. `shmdemo` + `shmworker` show
it. Mappings go to their own area (0x1000_0000_0000 and up); the pages live
as long as there's a handle or a mapping.

Events (kernel/event.zig): 32 bits to signal and wait for. Futexes
(kernel/futex.zig): sleep while a word in user memory has some value, keyed
by its physical address so programs sharing memory share them too.
programs/sys.zig has a Mutex built on them that works across programs in
shared memory; `mutexdemo` has two programs count to 20000 under it.

Waiting: a thread waiting for something (read, wait, a channel, an event, a
futex, the disk) sleeps on a wait queue (thread.WaitQueue) and gets no CPU
until it's woken. sleep() puts the thread on a list the timer interrupt
checks every tick.

User mode: programs are written in Zig (programs/), built as normal ELF
files, packed into an initramfs (cpio archive, tools/mkinitramfs.zig) that
Limine loads next to the kernel.

Filesystem (kernel/fs.zig): a tree of directories and files in memory. At
boot it gets everything from the initramfs. Programs are loaded from it
(kernel/process.zig, kernel/elf.zig), and they can open, read and write
files and list directories. It lives in memory: only /data is saved (see
"Saving files" below).

Programs run in ring 3 and call the kernel with `syscall` (programs/sys.zig
wraps them). If a program crashes, only it gets killed. Every program has
its own page tables (the kernel half is shared), so they all use the same
addresses without seeing each other.

Disks: PCI is scanned for virtio disks (kernel/pci.zig), the driver uses the
legacy virtio interface (I/O ports). Finished requests come as MSI-X interrupts
(no I/O APIC needed), the waiting thread sleeps until then; only at boot, before
there are threads, it polls. Disk 0 is the boot image (read only, the kernel
checks its MBR and GPT header at boot), disk 1 is zig-out/data.img for saving
files.

Saving files: whatever is in /data gets written to the data disk by `sync`
(shell command / syscall) and loaded back when the disk is unlocked
(kernel/datadisk.zig, my own tiny format: a directory + files one after
another). The disk is encrypted with AES-256-XTS (kernel/xts.zig, tested
against Python's cryptography package): `unlock` asks for the passphrase,
the key comes from it with PBKDF2-SHA256 and a random salt. A new disk gets
the first passphrase it's unlocked with.

Random numbers (kernel/random.zig): a SHA-256 pool fed with RDRAND (if the CPU
has it and it doesn't look broken), CPU jitter at boot and the timing of key
presses; a ChaCha20 generator seeded from it, with fast key erasure and a
reseed every MiB (tested with a known answer). Programs get random bytes with
the random syscall, `random [count]` prints some.

Fuzzing: `zig build fuzz --fuzz=100K` gives random input to the code that
reads messages, files, paths, keys and what the hardware and Limine say (the
"fuzz" tests in programs/msg.zig and the files in kernel/fuzz.zig). An input
that crashes is saved in .zig-cache/f/crash. Read the output, Zig 0.16.0 exits
with 0 even then.

`zig build debug` + `gdb -x tools/gdb/kernel.gdb` stops at kmain, can step
through the kernel.

## Todo

- [x] build.zig that produces a freestanding x86_64 kernel
- [x] boot it with Limine in QEMU
- [x] print something on serial
- [x] figure out how to draw text on the framebuffer
- [x] uppercase letters in the font (all printable ASCII now)
- [x] debugging with gdb
- [x] GDT and IDT, so exceptions don't just reboot QEMU
- [x] print registers when an exception happens (and the page fault address)
- [x] std.log on serial
- [x] stack trace on panic
- [x] memory map from Limine, physical page allocator
- [x] my own page tables
- [x] kernel heap, so I can use std.ArrayList etc.
- [x] timer interrupt
- [x] kernel threads and switching between them
- [x] preemption: switch threads from the timer interrupt
- [x] sleeping threads (wait for N ticks without spinning)
- [x] keyboard input + a text console on the screen
- [x] keyboard interrupt instead of polling (needs the I/O APIC -> ACPI tables)
- [x] virtio disk interrupts too, instead of polling (MSI-X)
- [x] user mode: run code in ring 3, syscalls
- [x] own page tables per process
- [x] load real programs (ELF files) instead of a blob of asm
- [x] initramfs to load programs from (read only, files looked up by name)
- [x] a real filesystem in memory (directories, writing files) + file syscalls
- [x] a shell
- [x] more programs (ls, cat...) once there's a filesystem
- [x] mkdir, rm, current directory (cd)
- [x] disk driver: virtio-blk, reading sectors works (kernel/virtio_blk.zig)
- [x] writing sectors
- [x] save files somewhere: second disk, my own simple format (/data + sync)
- [ ] subdirectories in /data, bigger files than... whatever fits in 16 MiB
- [x] encrypt the data disk
- [x] a real random number generator
- [x] fuzzing for the parsers
- [ ] change the passphrase; lock again without rebooting
- [x] waiting in read()/wait() without spinning (sleep until woken up)
- [x] sleep(ms) syscall (+ sleep and uptime programs)
- [x] pipes in the shell (a | b | c)
- [x] `>` for programs too (ls > file), and `<` (wc < file)
- [x] Ctrl+C to stop a program, Ctrl+D for end of input
- [x] handles with rights instead of plain file descriptors
- [x] channels between programs (messages + passing handles), like Fuchsia
- [x] shared memory between programs
- [x] events + futexes, a mutex between programs
- [ ] timeouts for waiting (event_wait, futex_wait, channel recv)
- [x] a "call" helper: send + wait for the reply
- [x] a message format (programs/msg.zig) + first tests (`zig build test`)
- [x] buddy allocator for physical memory instead of the bitmap
- [x] service manager: start services, find them by name
- [x] services should run with less: their own user id, only the syscalls
  they need
- [ ] restart a service (or the shell) when it dies

## Notes / things to read up on

- higher half kernel, linker scripts
- virtio disk: one request at a time per disk
- heap: pages cut into small pieces are never given back, and big
  allocations never reuse virtual addresses. Fine for now.
- syscall entry uses a global for the kernel stack, fine with one CPU
- syscalls check user pointers by walking the page tables (mapped, USER,
  writable if the kernel writes there), so a bad pointer just fails the
  syscall. Fine while a program has one thread and can't unmap anything.
- "interrupts off" as a lock only works with one CPU, real spinlocks once
  there's SMP
- thread stacks have no guard page, an overflow silently eats the heap
- framebuffer is mapped like normal memory, write-combining would be faster
  (needs PAT)
- KASLR is off (boot/limine.conf) because of gdb, turn it back on later
