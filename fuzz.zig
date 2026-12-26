// The files with a "fuzz" test, as one program. It has to be one: when two
// fuzzers start at once on macOS, one can crash creating a file both want
// (Zig 0.16.0).

test {
    _ = @import("kernel/acpi.zig");
    _ = @import("kernel/datadisk.zig");
    _ = @import("kernel/elf.zig");
    _ = @import("kernel/fb.zig");
    _ = @import("kernel/fs.zig");
    _ = @import("kernel/initramfs.zig");
    _ = @import("kernel/keyboard.zig");
    _ = @import("kernel/pci.zig");
    _ = @import("kernel/pmm.zig");
    _ = @import("kernel/process.zig");
    _ = @import("programs/msg.zig");
}
