// Small x86 instructions that several files need.

const std = @import("std");

pub fn outb(port: u16, value: u8) void {
    asm volatile ("outb %[value], %[port]"
        :
        : [value] "{al}" (value),
          [port] "N{dx}" (port),
    );
}

pub fn inb(port: u16) u8 {
    return asm volatile ("inb %[port], %[value]"
        : [value] "={al}" (-> u8),
        : [port] "N{dx}" (port),
    );
}

pub fn rdmsr(msr: u32) u64 {
    var low: u32 = undefined;
    var high: u32 = undefined;
    asm volatile ("rdmsr"
        : [low] "={eax}" (low),
          [high] "={edx}" (high),
        : [msr] "{ecx}" (msr),
    );
    return @as(u64, high) << 32 | low;
}

pub fn wrmsr(msr: u32, value: u64) void {
    asm volatile ("wrmsr"
        :
        : [msr] "{ecx}" (msr),
          [low] "{eax}" (@as(u32, @truncate(value))),
          [high] "{edx}" (@as(u32, @truncate(value >> 32))),
    );
}

/// CPUID leaf 1, ECX bit 21
pub fn hasX2apic() bool {
    var ecx: u32 = undefined;
    asm volatile ("cpuid"
        : [ecx] "={ecx}" (ecx),
        : [leaf] "{eax}" (@as(u32, 1)),
          [sub] "{ecx}" (@as(u32, 0)),
        : .{ .ebx = true, .edx = true });
    return ecx & (1 << 21) != 0;
}

/// Turns interrupts off and returns whether they were on before, so
/// restoreInterrupts() can put things back the way they were.
pub fn disableInterrupts() bool {
    const flags = asm volatile (
        \\pushfq
        \\popq %[flags]
        \\cli
        : [flags] "=r" (-> u64),
        :
        : .{ .memory = true });
    return flags & (1 << 9) != 0; // IF
}

pub fn restoreInterrupts(were_on: bool) void {
    if (were_on) asm volatile ("sti" ::: .{ .memory = true });
}

pub fn outw(port: u16, value: u16) void {
    asm volatile ("outw %[value], %[port]"
        :
        : [value] "{ax}" (value),
          [port] "N{dx}" (port),
    );
}

pub fn inw(port: u16) u16 {
    return asm volatile ("inw %[port], %[value]"
        : [value] "={ax}" (-> u16),
        : [port] "N{dx}" (port),
    );
}

pub fn outl(port: u16, value: u32) void {
    asm volatile ("outl %[value], %[port]"
        :
        : [value] "{eax}" (value),
          [port] "N{dx}" (port),
    );
}

pub fn inl(port: u16) u32 {
    return asm volatile ("inl %[port], %[value]"
        : [value] "={eax}" (-> u32),
        : [port] "N{dx}" (port),
    );
}

/// Random bytes from the CPU (RDRAND) if it has it. If not, falls back to
/// the time stamp counter, which is NOT really random. Good enough for a
/// salt; a proper random generator is still on the todo list.
pub fn randomBytes(out: []u8) void {
    const has_rdrand = blk: {
        var ecx: u32 = undefined;
        asm volatile ("cpuid"
            : [ecx] "={ecx}" (ecx),
            : [leaf] "{eax}" (@as(u32, 1)),
              [sub] "{ecx}" (@as(u32, 0)),
            : .{ .ebx = true, .edx = true });
        break :blk ecx & (1 << 30) != 0;
    };
    var i: usize = 0;
    while (i < out.len) : (i += 8) {
        var v: u64 = 0;
        if (has_rdrand) {
            var tries: u32 = 0;
            while (tries < 10) : (tries += 1) {
                var ok: u8 = 0;
                asm volatile ("rdrand %[v]; setc %[ok]"
                    : [v] "=r" (v),
                      [ok] "=r" (ok),
                    :
                    : .{ .cc = true });
                if (ok != 0) break;
            }
        } else {
            var low: u32 = undefined;
            var high: u32 = undefined;
            asm volatile ("rdtsc"
                : [low] "={eax}" (low),
                  [high] "={edx}" (high),
            );
            v = (@as(u64, high) << 32 | low) *% 0x9e37_79b9_7f4a_7c15;
        }
        const n = @min(8, out.len - i);
        @memcpy(out[i..][0..n], std.mem.asBytes(&v)[0..n]);
    }
}
