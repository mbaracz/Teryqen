// The files in here with a "fuzz" test, as one program, so `zig build fuzz`
// compiles them once.

test {
    _ = @import("acpi.zig");
    _ = @import("datadisk.zig");
    _ = @import("elf.zig");
    _ = @import("fb.zig");
    _ = @import("fs.zig");
    _ = @import("initramfs.zig");
    _ = @import("keyboard.zig");
    _ = @import("pci.zig");
    _ = @import("pmm.zig");
    _ = @import("process.zig");
}
