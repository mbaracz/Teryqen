// Random numbers for the kernel and for programs (salts, keys, ...).
//
// Two parts:
//   - a pool: SHA-256 of everything somewhat unpredictable we can find
//     (RDRAND if the CPU has it, jitter of the time stamp counter, the
//     timing of key presses). Nothing comes out of it directly.
//   - a generator (DRBG): ChaCha20 with a 32-byte key made from the pool.
//     Every request takes the keystream; its first 32 bytes become the next
//     key ("fast key erasure"), so even someone who reads the key later
//     can't work out earlier output. Every MiB the pool is mixed in again.

const std = @import("std");
const ChaCha = std.crypto.stream.chacha.ChaCha20IETF;
const Sha256 = std.crypto.hash.sha2.Sha256;

const log = std.log.scoped(.random);

const reseed_after = 1024 * 1024;

pub const Drbg = struct {
    key: [32]u8,
    since_reseed: u64 = 0,

    pub fn init(seed: [32]u8) Drbg {
        return .{ .key = seed };
    }

    /// Fills `out`. At most 1 KiB per round, so the next key comes quickly.
    pub fn fill(d: *Drbg, out: []u8) void {
        var done: usize = 0;
        while (done < out.len) {
            var block: [32 + 1024]u8 = undefined;
            const n = @min(1024, out.len - done);
            ChaCha.stream(block[0 .. 32 + n], 0, d.key, @splat(0));
            d.key = block[0..32].*;
            @memcpy(out[done..][0..n], block[32..][0..n]);
            std.crypto.secureZero(u8, &block);
            done += n;
        }
        d.since_reseed += out.len;
    }

    /// Mixes new seed material into the key.
    pub fn reseed(d: *Drbg, material: [32]u8) void {
        var h = Sha256.init(.{});
        h.update(&d.key);
        h.update(&material);
        h.final(&d.key);
        d.since_reseed = 0;
    }
};

var pool = Sha256.init(.{});
var drbg: ?Drbg = null;

/// Anything that might be a bit unpredictable goes in here.
pub fn addEntropy(data: []const u8) void {
    const irq = @import("cpu.zig").disableInterrupts();
    defer @import("cpu.zig").restoreInterrupts(irq);
    pool.update(data);
}

/// Called once at boot, before anything wants random numbers.
pub fn init() void {
    const cpu = @import("cpu.zig");
    var sources: [2][]const u8 = .{ "", "" };

    // RDRAND, unless it looks broken (some CPUs return the same value
    // every time, or all zeros / all ones)
    var samples: [8]u64 = undefined;
    cpu.randomBytes(std.mem.sliceAsBytes(&samples));
    var all_same = true;
    for (samples[1..]) |s| all_same = all_same and s == samples[0];
    if (cpu.hasRdrand() and !all_same) {
        addEntropy(std.mem.sliceAsBytes(&samples));
        sources[0] = "RDRAND, ";
    }

    // jitter: how long tiny loops take varies a bit (caches, interrupts...)
    var last = cpu.timestamp();
    for (0..4096) |i| {
        var x: u64 = i;
        for (0..(i % 7) + 1) |_| x = x *% 6364136223846793005 +% 1;
        std.mem.doNotOptimizeAway(x);
        const now = cpu.timestamp();
        const delta = now -% last;
        last = now;
        addEntropy(std.mem.asBytes(&delta));
    }
    sources[1] = "CPU jitter";

    var seed: [32]u8 = undefined;
    pool.final(&seed);
    pool = Sha256.init(.{});
    pool.update(&seed); // the pool keeps going from here
    drbg = Drbg.init(seed);
    std.crypto.secureZero(u8, &seed);
    log.info("random generator seeded from {s}{s}", .{ sources[0], sources[1] });
}

pub fn bytes(out: []u8) void {
    const cpu = @import("cpu.zig");
    const irq = cpu.disableInterrupts();
    defer cpu.restoreInterrupts(irq);
    const d = &(drbg orelse @panic("random numbers asked for before random.init"));
    if (d.since_reseed > reseed_after) {
        var material: [32]u8 = undefined;
        var copy = pool;
        copy.final(&material);
        d.reseed(material);
    }
    d.fill(out);
}

test "known answer: all-zero key gives the ChaCha20 keystream after its first 32 bytes" {
    var d = Drbg.init(@splat(0));
    var out: [32]u8 = undefined;
    d.fill(&out);
    var expected: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, "da41597c5157488d7724e03fb8d84a376a43b8f41518a11cc387b669b2ee6586");
    try std.testing.expectEqualSlices(u8, &expected, &out);
    // and the next key is the first 32 bytes of that keystream
    var next_key: [32]u8 = undefined;
    _ = try std.fmt.hexToBytes(&next_key, "76b8e0ada0f13d90405d6ae55386bd28bdd219b8a08ded1aa836efcc8b770dc7");
    try std.testing.expectEqualSlices(u8, &next_key, &d.key);
}

test "output never repeats and reseeding changes it" {
    var a = Drbg.init(@splat(7));
    var b = Drbg.init(@splat(7));
    var x: [64]u8 = undefined;
    var y: [64]u8 = undefined;
    a.fill(&x);
    a.fill(&y);
    try std.testing.expect(!std.mem.eql(u8, &x, &y));
    b.fill(&y);
    try std.testing.expectEqualSlices(u8, &x, &y); // same seed, same output
    a.reseed(@splat(1));
    b.reseed(@splat(2));
    a.fill(&x);
    b.fill(&y);
    try std.testing.expect(!std.mem.eql(u8, &x, &y));
}
