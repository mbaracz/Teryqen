// AES-256-XTS, the usual way to encrypt disk sectors (IEEE 1619): every
// sector is encrypted on its own, and its number changes the result, so equal
// sectors don't look equal on disk. Two AES keys: one encrypts the data, the
// other the sector number (the "tweak"). For every 16-byte block:
//   C = AES(K1, P xor T) xor T, then T = T * 2 in GF(2^128).
// std.crypto has AES but not XTS, so XTS is done here. 512-byte sectors are a
// whole number of blocks, no "ciphertext stealing" needed.

const std = @import("std");
const Aes = std.crypto.core.aes.Aes256;

pub const sector_size = 512;

pub const Xts = struct {
    data: std.crypto.core.aes.AesEncryptCtx(Aes),
    data_dec: std.crypto.core.aes.AesDecryptCtx(Aes),
    tweak: std.crypto.core.aes.AesEncryptCtx(Aes),

    /// 64 bytes: data key, then tweak key.
    pub fn init(key: *const [64]u8) Xts {
        return .{
            .data = Aes.initEnc(key[0..32].*),
            .data_dec = Aes.initDec(key[0..32].*),
            .tweak = Aes.initEnc(key[32..64].*),
        };
    }

    pub fn encrypt(x: *const Xts, sector: u64, buf: *[sector_size]u8) void {
        x.run(sector, buf, true);
    }

    pub fn decrypt(x: *const Xts, sector: u64, buf: *[sector_size]u8) void {
        x.run(sector, buf, false);
    }

    fn run(x: *const Xts, sector: u64, buf: *[sector_size]u8, enc: bool) void {
        var t: [16]u8 = @splat(0);
        std.mem.writeInt(u64, t[0..8], sector, .little);
        x.tweak.encrypt(&t, &t);
        var i: usize = 0;
        while (i < sector_size) : (i += 16) {
            const block = buf[i..][0..16];
            for (block, t) |*b, k| b.* ^= k;
            if (enc) x.data.encrypt(block, block) else x.data_dec.decrypt(block, block);
            for (block, t) |*b, k| b.* ^= k;
            timesTwo(&t);
        }
    }
};

/// T * 2 in GF(2^128), little endian like the standard says.
fn timesTwo(t: *[16]u8) void {
    var carry: u8 = 0;
    for (t) |*b| {
        const next = b.* >> 7;
        b.* = (b.* << 1) | carry;
        carry = next;
    }
    if (carry != 0) t[0] ^= 0x87;
}

test "matches another implementation" {
    // made with Python's cryptography package: key = bytes 0..63, sector 5,
    // plaintext byte i = i * 7
    var key: [64]u8 = undefined;
    for (&key, 0..) |*k, i| k.* = @intCast(i);
    var buf: [sector_size]u8 = undefined;
    for (&buf, 0..) |*b, i| b.* = @truncate(i * 7);
    const expected_hex =
        "35af686901a5cb6df9c180d99226dfef39241e48cd3d86560a8094e79936ea78" ++
        "26939d2db92bb0900349302ef52b4bf38995074cdd8d4f8ca2a0e8c85d9b4bc1" ++
        "8d476d0ec9d5be9ba0d50c15914d8a46bfcb6286f7a3c1e2d3d36bfd9914dd5a" ++
        "4333bcfcdf9c93ef9c479891bdadf4790352dce82d622bddb98d639a7bdf2fd3" ++
        "4d0599423f9fced789bd2fd400fc952e575223a577229c7dbf55302349351c76" ++
        "00722e8892d84b495e6533bf83abb010e8e31ed6b91a4a1dcb1932833d5188ea" ++
        "98c6807997499e5196380a6de724b9d25597d46c9139c22156bc8f3fae4cbe27" ++
        "16dc5d2cacdad5b62629da5292fbd2128cf7269339c1bf8f90d3779915385f13" ++
        "8a6e8d339d78c32f4480d55a27644084675806949eecc64e917472411bde8820" ++
        "62fc2c3dbe27bf9a907f95adf0531d88b752daadc9c0f373babd9c749fbf4b18" ++
        "8f124adb8f79acda18f677f5f1655beecfc63e5639d3ddac38ca8f2a44243eab" ++
        "07e8ba427d92fa7bf871e29d4df7cc3c3f95e14814f03c55e0d61ad3e4f40b1c" ++
        "b10fac365e723f84b7caf396d656ad4ad3428df49ed7f2852bed6facdce1912d" ++
        "75b6ffb9e8fbdfd6a2a31dac7afadf4f8f093c1be05bac9572d94ff52cec5ecb" ++
        "902ed87c4b654e9ac4e728fb599a4053ee303cf7f2ca6917dc024d96ad06250a" ++
        "a8b20789a7ad61e6fdde7d058f6704fcad77d4e633d77747e0390665f9c05226";
    var expected: [sector_size]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, expected_hex);
    const x = Xts.init(&key);
    x.encrypt(5, &buf);
    try std.testing.expectEqualSlices(u8, &expected, &buf);
    x.decrypt(5, &buf);
    for (buf, 0..) |b, i| try std.testing.expectEqual(@as(u8, @truncate(i * 7)), b);
}

test "same data, other sector, other ciphertext" {
    var key: [64]u8 = @splat(1);
    var a: [sector_size]u8 = @splat(0);
    var b: [sector_size]u8 = @splat(0);
    const x = Xts.init(&key);
    x.encrypt(1, &a);
    x.encrypt(2, &b);
    try std.testing.expect(!std.mem.eql(u8, &a, &b));
}
