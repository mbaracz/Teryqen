# Teryqen

My attempt at writing an operating system in Zig, mostly to learn how this stuff
actually works under the hood.

It started as "get hello on the serial port" and grew from there. Now it has:

- x86_64, runs in QEMU, boots with Limine
- its own page tables, threads, user programs in Zig, a shell with pipes
- handles with rights, channels and shared memory between programs, services
- an encrypted disk for /data

It's Unix-like in places but not trying to be Unix, and security was part of
it from the start. docs/STATUS.md has the details and what's next.

## Building

You need Zig 0.16.0 (see `.zigversion`), QEMU and OVMF (UEFI firmware for
QEMU, on Ubuntu `sudo apt install qemu-system-x86 ovmf`).

```
zig build run
```

Zig downloads Limine by itself on the first build. It boots into a small
shell, type `help`. Try `ls`, `cat /etc/motd`, `mkdir home`, `cd home`,
`echo hi > test`, `ls /bin | wc`. Ctrl+C stops a program.

`kernel/` is the kernel, `programs/` are the user programs. They go into the
initramfs together with the files in `initramfs/`; `tools/` has the program
that packs it.

`zig build image` only makes the disk image, `zig-out/teryqen.img`.
`zig build test` runs the tests that work without QEMU, `zig build fuzz
--fuzz=100K` feeds random input to the code that reads things from outside.

Files in `/data` are saved to a second, encrypted disk, `zig-out/data.img`:
run `unlock` in the shell (the first time it sets the passphrase), then
`sync` saves them (but not subdirectories yet). After a reboot, `unlock`
brings them back. Delete that file to start
over (it also goes away with `rm -rf zig-out`).

To debug, run `zig build debug` (QEMU waits for gdb) and in another terminal
`gdb -x tools/gdb/kernel.gdb`.

When the kernel panics it prints a backtrace with raw addresses. To see which
functions they are (`zig build` puts the kernel in `zig-out/bin`):

```
addr2line -f -e zig-out/bin/kernel 0xffffffff80001234
```
