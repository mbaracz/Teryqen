// Saving files: everything in /data goes to the second disk on sync, and comes
// back from it when the disk is unlocked. The disk is encrypted (AES-256-XTS,
// xts.zig) with a key made from a passphrase: without it the disk is just
// noise.
//
// My own simple format:
//   sector 0      not encrypted: "TERYQEN2", salt (16 bytes), check (32)
//   sector 1      number of files (u32)
//   sectors 2-9   64 entries of 64 bytes: name (48 bytes, 0 padded),
//                 first sector (u64), size in bytes (u64)
//   sector 16...  the files, one after another
// Everything after sector 0 is encrypted, each sector with its own number as
// the tweak. The key comes from the passphrase and the salt with PBKDF2; the
// check is an HMAC of a fixed string with the key, so a wrong passphrase is
// noticed instead of reading garbage. sync writes the whole thing again every
// time; sector 0 isn't touched after the disk was set up.

const std = @import("std");
const fs = @import("fs.zig");
const heap = @import("heap.zig");
const random = @import("random.zig");
const virtio_blk = @import("virtio_blk.zig");
const Xts = @import("xts.zig").Xts;

const log = std.log.scoped(.datadisk);

const magic = "TERYQEN2";
const max_files = 64;
const first_data_sector = 16;
const pbkdf2_rounds = 20_000;
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

const Entry = extern struct {
    name: [48]u8,
    start: u64 align(1),
    size: u64 align(1),
};

var xts: ?Xts = null; // null = locked

pub fn init() void {
    _ = fs.mkdir("/data") catch {};
    if (virtio_blk.disk(1) == null) {
        log.warn("no second disk, /data won't be saved", .{});
        return;
    }
    log.info("data disk is locked, `unlock` in the shell opens it", .{});
}

pub const UnlockError = error{ NoDisk, WrongPassphrase, AlreadyUnlocked, DiskError };

/// Opens the data disk with the passphrase and loads its files into /data.
/// A disk that was never set up gets set up with this passphrase. Returns
/// how many files were loaded and whether the disk is new.
pub fn unlock(passphrase: []const u8) UnlockError!struct { files: usize, new: bool } {
    if (xts != null) return error.AlreadyUnlocked;
    const d = virtio_blk.disk(1) orelse return error.NoDisk;
    var header: [512]u8 = undefined;
    d.read(0, &header) catch return error.DiskError;

    var key: [64]u8 = undefined;
    defer std.crypto.secureZero(u8, &key);
    var check: [32]u8 = undefined;

    if (!std.mem.eql(u8, header[0..8], magic)) {
        // new (or old unencrypted) disk: set it up with this passphrase
        var salt: [16]u8 = undefined;
        random.bytes(&salt);
        deriveKey(passphrase, &salt, &key, &check);
        @memset(&header, 0);
        @memcpy(header[0..8], magic);
        @memcpy(header[8..24], &salt);
        @memcpy(header[24..56], &check);
        xts = Xts.init(&key);
        writeDirectory(d, &.{}) catch return error.DiskError;
        d.write(0, &header) catch return error.DiskError;
        log.info("data disk set up with a new passphrase", .{});
        return .{ .files = 0, .new = true };
    }

    deriveKey(passphrase, header[8..24], &key, &check);
    if (!std.crypto.timing_safe.eql([32]u8, check, header[24..56].*)) return error.WrongPassphrase;
    xts = Xts.init(&key);
    return .{ .files = load(d) catch return error.DiskError, .new = false };
}

fn deriveKey(passphrase: []const u8, salt: []const u8, key: *[64]u8, check: *[32]u8) void {
    std.crypto.pwhash.pbkdf2(key, passphrase, salt, pbkdf2_rounds, HmacSha256) catch unreachable;
    HmacSha256.create(check, "teryqen data disk", key);
}

fn load(d: *virtio_blk.Disk) !usize {
    var first: [512]u8 = undefined;
    try readSectors(d, 1, &first);
    const count = std.mem.readInt(u32, first[0..4], .little);
    var dir: [4096]u8 = undefined;
    try readSectors(d, 2, &dir);
    var loaded: usize = 0;
    for (0..@min(count, max_files)) |i| {
        const e = std.mem.bytesToValue(Entry, dir[i * 64 ..][0..64]);
        if (!fits(e, d.capacity)) continue; // damaged, the size could be anything
        const name = std.mem.sliceTo(&e.name, 0);
        var path_buf: [64]u8 = undefined;
        const path = std.fmt.bufPrint(&path_buf, "/data/{s}", .{name}) catch continue;
        const file = fs.create(path, false) catch continue;
        file.data.resize(heap.allocator, e.size) catch continue;
        readFile(d, e.start, file.data.items) catch |err| {
            log.err("can't read {s}: {s}", .{ path, @errorName(err) });
            continue;
        };
        loaded += 1;
    }
    log.info("{d} files loaded into /data", .{loaded});
    return loaded;
}

/// Is the file inside a disk with this many sectors?
fn fits(e: Entry, capacity: u64) bool {
    return e.start <= capacity and e.size <= (capacity - e.start) *| 512;
}

/// Writes every file in /data to the disk. Returns how many.
pub fn sync() !usize {
    const d = virtio_blk.disk(1) orelse return error.NoDisk;
    if (xts == null) return error.Locked;
    const data = try fs.lookup("/data");
    var files: [max_files]*fs.Node = undefined;
    var count: usize = 0;
    for (data.children.items) |file| {
        if (file.is_dir) continue; // only files, no subdirectories for now
        if (count == max_files) return error.TooManyFiles;
        files[count] = file;
        count += 1;
    }
    try writeDirectory(d, files[0..count]);
    return count;
}

fn writeDirectory(d: *virtio_blk.Disk, files: []const *fs.Node) !void {
    var dir: [4096]u8 = @splat(0);
    var sector: u64 = first_data_sector;
    for (files, 0..) |file, i| {
        try writeFile(d, sector, file.data.items);
        var e: Entry = .{ .name = @splat(0), .start = sector, .size = file.data.items.len };
        @memcpy(e.name[0..file.getName().len], file.getName());
        @memcpy(dir[i * 64 ..][0..64], std.mem.asBytes(&e));
        sector += (file.data.items.len + 511) / 512;
    }
    try writeSectors(d, 2, &dir);
    var first: [512]u8 = @splat(0);
    std.mem.writeInt(u32, first[0..4], @intCast(files.len), .little);
    try writeSectors(d, 1, &first);
}

fn readFile(d: *virtio_blk.Disk, start: u64, out: []u8) !void {
    var chunk: [4096]u8 = undefined;
    var done: usize = 0;
    var sector = start;
    while (done < out.len) {
        const n = @min(chunk.len, out.len - done);
        const len = (n + 511) / 512 * 512;
        try readSectors(d, sector, chunk[0..len]);
        @memcpy(out[done..][0..n], chunk[0..n]);
        done += n;
        sector += len / 512;
    }
}

fn writeFile(d: *virtio_blk.Disk, start: u64, bytes: []const u8) !void {
    var chunk: [4096]u8 = undefined;
    var done: usize = 0;
    var sector = start;
    while (done < bytes.len) {
        const n = @min(chunk.len, bytes.len - done);
        const len = (n + 511) / 512 * 512;
        @memset(chunk[0..len], 0);
        @memcpy(chunk[0..n], bytes[done..][0..n]);
        try writeSectors(d, sector, chunk[0..len]);
        done += n;
        sector += len / 512;
    }
}

/// Up to 8 sectors, decrypted.
fn readSectors(d: *virtio_blk.Disk, first: u64, buf: []u8) !void {
    try d.read(first, buf);
    for (0..buf.len / 512) |i| xts.?.decrypt(first + i, buf[i * 512 ..][0..512]);
}

/// Up to 8 sectors, encrypted on the way (in a copy, `buf` stays readable).
fn writeSectors(d: *virtio_blk.Disk, first: u64, buf: []const u8) !void {
    var copy: [4096]u8 = undefined;
    @memcpy(copy[0..buf.len], buf);
    for (0..buf.len / 512) |i| xts.?.encrypt(first + i, copy[i * 512 ..][0..512]);
    try d.write(first, copy[0..buf.len]);
}

test "fuzz: files that fit are inside the disk" {
    try std.testing.fuzz({}, fuzzFits, .{});
}

fn fuzzFits(_: void, smith: *std.testing.Smith) !void {
    var e: Entry = undefined;
    smith.bytes(std.mem.asBytes(&e));
    if (smith.value(bool)) e.start = smith.value(u16);
    if (smith.value(bool)) e.size = smith.value(u16);
    const capacity = if (smith.value(bool)) smith.value(u16) else smith.value(u55); // in bytes that's a u64
    if (fits(e, capacity)) try std.testing.expect(e.start + (@as(u128, e.size) + 511) / 512 <= capacity);
}
