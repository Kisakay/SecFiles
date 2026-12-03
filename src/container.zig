//! On-disk formats of `.sex` files.
//!
//! v2 (written by this program)
//!   Fixed 64-byte header, then the payload cut into chunks sealed with
//!   AES-256-GCM (STREAM construction):
//!
//!     off  len  field
//!       0    4  magic "SECF"
//!       4    1  version (2)
//!       5    1  kdf id (1 = Argon2id)
//!       6    2  reserved, zero
//!       8    4  argon2 t (iterations)          u32 LE
//!      12    4  argon2 m (KiB)                 u32 LE
//!      16    4  argon2 p (lanes)               u32 LE
//!      20    4  chunk size (plaintext bytes)   u32 LE
//!      24   16  kdf salt
//!      40   16  file salt
//!      56    7  nonce prefix
//!      63    1  reserved, zero
//!
//!   master key = Argon2id(password, kdf salt, t, m, p)
//!   file key   = HKDF-SHA256(salt = file salt, ikm = master key, info = "secfiles v2 file key")
//!   nonce(i)   = nonce prefix || u32 BE counter i || final flag (0 or 1)
//!   Every chunk is authenticated with the header as associated data, so
//!   parameters, order, truncation and appended data are all detected.
//!   Every chunk but the last holds exactly `chunk size` bytes; the last one
//!   holds less (possibly zero) and carries the final flag.
//!
//! legacy (sexsec npm package, read only)
//!   16-byte random IV || AES-256-CBC(PKCS#7), key = SHA-256(password).
//!   No integrity check: a wrong password is only caught by the padding,
//!   which lets roughly 1 in 256 wrong passwords through as garbage.

const std = @import("std");
const Io = std.Io;
const crypto = std.crypto;
const Aes256Gcm = crypto.aead.aes_gcm.Aes256Gcm;
const Aes256 = crypto.core.aes.Aes256;

pub const magic = "SECF";
pub const version: u8 = 2;
pub const header_len = 64;
pub const tag_len = Aes256Gcm.tag_length;
pub const key_len = 32;
pub const salt_len = 16;
pub const default_chunk_size: u32 = 64 * 1024;
pub const max_chunk_size: u32 = 1024 * 1024;

pub const Key = [key_len]u8;

pub const KdfParams = struct {
    t: u32,
    m_kib: u32,
    p: u32,

    /// ~64 MiB, 3 passes: a fraction of a second on a desktop.
    pub const default: KdfParams = .{ .t = 3, .m_kib = 64 * 1024, .p = 1 };

    /// Bounds accepted when reading a header, so a crafted file cannot make
    /// us allocate gigabytes or spin for minutes.
    pub fn isSane(k: KdfParams) bool {
        return k.t >= 1 and k.t <= 32 and
            k.m_kib >= 8 * 1024 and k.m_kib <= 2 * 1024 * 1024 and
            k.p >= 1 and k.p <= 16;
    }
};

pub const Header = struct {
    kdf: KdfParams,
    chunk_size: u32,
    kdf_salt: [salt_len]u8,
    file_salt: [salt_len]u8,
    nonce_prefix: [7]u8,

    pub fn encode(h: Header) [header_len]u8 {
        var out: [header_len]u8 = @splat(0);
        @memcpy(out[0..4], magic);
        out[4] = version;
        out[5] = 1; // Argon2id
        std.mem.writeInt(u32, out[8..12], h.kdf.t, .little);
        std.mem.writeInt(u32, out[12..16], h.kdf.m_kib, .little);
        std.mem.writeInt(u32, out[16..20], h.kdf.p, .little);
        std.mem.writeInt(u32, out[20..24], h.chunk_size, .little);
        out[24..40].* = h.kdf_salt;
        out[40..56].* = h.file_salt;
        out[56..63].* = h.nonce_prefix;
        return out;
    }

    pub fn decode(raw: *const [header_len]u8) Error!Header {
        if (!std.mem.eql(u8, raw[0..4], magic)) return error.NotSecFile;
        if (raw[4] != version) return error.UnsupportedVersion;
        if (raw[5] != 1 or raw[6] != 0 or raw[7] != 0 or raw[63] != 0) return error.CorruptHeader;
        const h: Header = .{
            .kdf = .{
                .t = std.mem.readInt(u32, raw[8..12], .little),
                .m_kib = std.mem.readInt(u32, raw[12..16], .little),
                .p = std.mem.readInt(u32, raw[16..20], .little),
            },
            .chunk_size = std.mem.readInt(u32, raw[20..24], .little),
            .kdf_salt = raw[24..40].*,
            .file_salt = raw[40..56].*,
            .nonce_prefix = raw[56..63].*,
        };
        if (!h.kdf.isSane()) return error.CorruptHeader;
        if (h.chunk_size < 1024 or h.chunk_size > max_chunk_size) return error.CorruptHeader;
        return h;
    }
};

pub const Error = error{
    NotSecFile,
    UnsupportedVersion,
    CorruptHeader,
    /// Wrong password, or the file was modified / truncated.
    AuthenticationFailed,
    /// Legacy file whose length is not IV + n*16 bytes.
    Truncated,
    TooLarge,
};

pub const Format = enum { v2, legacy };

/// Tells which format a file starting with `prefix` is in.
pub fn detect(prefix: []const u8) Format {
    return if (prefix.len >= 4 and std.mem.eql(u8, prefix[0..4], magic)) .v2 else .legacy;
}

/// file key = HKDF-SHA256(file salt, master key)
pub fn fileKey(master: Key, file_salt: [salt_len]u8) Key {
    const Hkdf = crypto.kdf.hkdf.HkdfSha256;
    const prk = Hkdf.extract(&file_salt, &master);
    var out: Key = undefined;
    Hkdf.expand(&out, "secfiles v2 file key", prk);
    return out;
}

fn nonceFor(prefix: [7]u8, counter: u32, final: bool) [Aes256Gcm.nonce_length]u8 {
    var n: [Aes256Gcm.nonce_length]u8 = undefined;
    n[0..7].* = prefix;
    std.mem.writeInt(u32, n[7..11], counter, .big);
    n[11] = @intFromBool(final);
    return n;
}

pub const Progress = struct {
    context: *anyopaque,
    callback: *const fn (context: *anyopaque, bytes_done: u64) void,

    fn report(p: ?Progress, n: u64) void {
        if (p) |pp| pp.callback(pp.context, n);
    }
};

pub const StreamError = Error || Io.Reader.ShortError || Io.Writer.Error;

/// Bytes of scratch memory `encrypt`/`decrypt` need for a given chunk size.
pub fn scratchLen(chunk_size: u32) usize {
    return 2 * @as(usize, chunk_size) + tag_len;
}

/// Encrypts everything `in` yields into `out` as a v2 container.
pub fn encrypt(
    in: *Io.Reader,
    out: *Io.Writer,
    header: Header,
    master: Key,
    scratch: []u8,
    progress: ?Progress,
) StreamError!void {
    const cs = header.chunk_size;
    std.debug.assert(scratch.len >= scratchLen(cs));
    const plain = scratch[0..cs];
    const sealed = scratch[cs..][0 .. cs + tag_len];

    const raw_header = header.encode();
    try out.writeAll(&raw_header);

    var key = fileKey(master, header.file_salt);
    defer crypto.secureZero(u8, &key);
    defer crypto.secureZero(u8, plain);

    var counter: u32 = 0;
    var done: u64 = 0;
    while (true) {
        const n = try in.readSliceShort(plain);
        const final = n < cs;
        var tag: [tag_len]u8 = undefined;
        Aes256Gcm.encrypt(sealed[0..n], &tag, plain[0..n], &raw_header, nonceFor(header.nonce_prefix, counter, final), key);
        @memcpy(sealed[n..][0..tag_len], &tag);
        try out.writeAll(sealed[0 .. n + tag_len]);
        done += n;
        Progress.report(progress, done);
        if (final) break;
        counter = std.math.add(u32, counter, 1) catch return error.TooLarge;
    }
}

/// Reads and validates a v2 header from `in`.
pub fn readHeader(in: *Io.Reader) (Error || Io.Reader.Error)!Header {
    const raw = in.takeArray(header_len) catch |err| switch (err) {
        error.EndOfStream => return error.NotSecFile,
        else => |e| return e,
    };
    return Header.decode(raw);
}

/// Decrypts a v2 payload. `header` must come from `readHeader` on `in`.
/// Plaintext is only written once each chunk is authenticated, but a later
/// chunk may still fail: the caller must discard `out` on error.
pub fn decrypt(
    in: *Io.Reader,
    out: *Io.Writer,
    header: Header,
    master: Key,
    scratch: []u8,
    progress: ?Progress,
) StreamError!void {
    const cs = header.chunk_size;
    std.debug.assert(scratch.len >= scratchLen(cs));
    const sealed = scratch[0 .. cs + tag_len];
    const plain = scratch[cs + tag_len ..][0..cs];

    const raw_header = header.encode();
    var key = fileKey(master, header.file_salt);
    defer crypto.secureZero(u8, &key);
    defer crypto.secureZero(u8, plain);

    var counter: u32 = 0;
    var done: u64 = 0;
    while (true) {
        const n = try in.readSliceShort(sealed);
        if (n < tag_len) return error.AuthenticationFailed; // truncated
        const final = n < sealed.len;
        const body = n - tag_len;
        const tag = sealed[body..][0..tag_len].*;
        Aes256Gcm.decrypt(plain[0..body], sealed[0..body], tag, &raw_header, nonceFor(header.nonce_prefix, counter, final), key) catch
            return error.AuthenticationFailed;
        try out.writeAll(plain[0..body]);
        done += body;
        Progress.report(progress, done);
        if (final) break;
        counter = std.math.add(u32, counter, 1) catch return error.TooLarge;
    }
}

/// Key used by the legacy sexsec format.
pub fn legacyKey(password: []const u8) Key {
    var k: Key = undefined;
    crypto.hash.sha2.Sha256.hash(password, &k, .{});
    return k;
}

pub const legacy_buf_len = 64 * 1024;
pub const legacy_scratch_len = 2 * legacy_buf_len;

/// Decrypts a legacy sexsec file of `total_len` bytes.
pub fn decryptLegacy(
    in: *Io.Reader,
    out: *Io.Writer,
    total_len: u64,
    key: Key,
    scratch: []u8,
    progress: ?Progress,
) StreamError!void {
    if (total_len < 32 or (total_len - 16) % 16 != 0) return error.Truncated;
    std.debug.assert(scratch.len >= legacy_scratch_len);
    const cbuf = scratch[0..legacy_buf_len];
    const pbuf = scratch[legacy_buf_len..][0..legacy_buf_len];
    defer crypto.secureZero(u8, pbuf);

    var prev: [16]u8 = (in.takeArray(16) catch |e| switch (e) {
        error.EndOfStream => return error.Truncated,
        else => |x| return x,
    }).*;
    const ctx = Aes256.initDec(key);

    var remaining = total_len - 16;
    var done: u64 = 0;
    while (remaining > 0) {
        const want: usize = @intCast(@min(remaining, cbuf.len));
        in.readSliceAll(cbuf[0..want]) catch |e| switch (e) {
            error.EndOfStream => return error.Truncated,
            else => |x| return x,
        };
        var i: usize = 0;
        while (i < want) : (i += 16) {
            const c = cbuf[i..][0..16];
            var p: [16]u8 = undefined;
            ctx.decrypt(&p, c);
            for (&p, prev) |*b, v| b.* ^= v;
            pbuf[i..][0..16].* = p;
            prev = c.*;
        }
        remaining -= want;
        var emit = want;
        if (remaining == 0) {
            // PKCS#7: 1..16 bytes, all equal to the pad length.
            const pad = pbuf[want - 1];
            if (pad == 0 or pad > 16) return error.AuthenticationFailed;
            for (pbuf[want - pad .. want]) |b| if (b != pad) return error.AuthenticationFailed;
            emit -= pad;
        }
        try out.writeAll(pbuf[0..emit]);
        done += emit;
        Progress.report(progress, done);
    }
}

// ---------------------------------------------------------------- tests

const testing = std.testing;

fn testHeader(chunk: u32) Header {
    return .{
        .kdf = KdfParams.default,
        .chunk_size = chunk,
        .kdf_salt = @splat(1),
        .file_salt = @splat(2),
        .nonce_prefix = @splat(3),
    };
}

fn expectRejected(bytes: []const u8, master: Key, scratch: []u8) !void {
    var r: Io.Reader = .fixed(bytes);
    var sink: Io.Writer.Discarding = .init(&.{});
    const h = readHeader(&r) catch return; // a broken header is a rejection too
    try testing.expectError(error.AuthenticationFailed, decrypt(&r, &sink.writer, h, master, scratch, null));
}

fn roundTrip(len: usize, chunk: u32) !void {
    const gpa = testing.allocator;
    const plain = try gpa.alloc(u8, len);
    defer gpa.free(plain);
    for (plain, 0..) |*b, i| b.* = @truncate(i *% 31 +% 7);

    const scratch = try gpa.alloc(u8, scratchLen(chunk));
    defer gpa.free(scratch);
    const master: Key = @splat(9);

    var sealed: Io.Writer.Allocating = .init(gpa);
    defer sealed.deinit();
    var r: Io.Reader = .fixed(plain);
    try encrypt(&r, &sealed.writer, testHeader(chunk), master, scratch, null);

    const chunks = len / chunk + 1;
    try testing.expectEqual(header_len + len + chunks * tag_len, sealed.written().len);

    var opened: Io.Writer.Allocating = .init(gpa);
    defer opened.deinit();
    var r2: Io.Reader = .fixed(sealed.written());
    const h = try readHeader(&r2);
    try decrypt(&r2, &opened.writer, h, master, scratch, null);
    try testing.expectEqualSlices(u8, plain, opened.written());

    const bytes = sealed.written();
    // Flipped bit in the header, the first byte of payload, the last tag.
    for ([_]usize{ 10, header_len, bytes.len - 1 }) |pos| {
        bytes[pos] ^= 1;
        defer bytes[pos] ^= 1;
        try expectRejected(bytes, master, scratch);
    }
    // Cut exactly on a chunk boundary: only the final flag catches this.
    if (len >= chunk) try expectRejected(bytes[0 .. header_len + chunk + tag_len], master, scratch);
    // Trailing garbage.
    {
        const longer = try std.mem.concat(gpa, u8, &.{ bytes, "x" });
        defer gpa.free(longer);
        try expectRejected(longer, master, scratch);
    }
    // Wrong key.
    try expectRejected(bytes, @splat(8), scratch);
}

test "v2 round trip on chunk edges" {
    const cs: u32 = 1024;
    for ([_]usize{ 0, 1, cs - 1, cs, cs + 1, 3 * cs, 3 * cs + 17 }) |len| try roundTrip(len, cs);
}

test "header encode/decode" {
    const h = testHeader(default_chunk_size);
    const raw = h.encode();
    const back = try Header.decode(&raw);
    try testing.expectEqualDeep(h, back);
    var bad = raw;
    std.mem.writeInt(u32, bad[12..16], 0xffff_ffff, .little);
    try testing.expectError(error.CorruptHeader, Header.decode(&bad));
    try testing.expectEqual(Format.v2, detect(&raw));
    try testing.expectEqual(Format.legacy, detect("xx"));
}

test "legacy: decrypts a file written by sexsec 1.1.0" {
    // Real output of the npm package: changeKey("hunter2"), then encryptFile()
    // on a file holding "hello secfiles\n".
    const file = @embedFile("testdata/legacy-hunter2.sex");
    var scratch: [legacy_scratch_len]u8 = undefined;
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    var r: Io.Reader = .fixed(file);
    try decryptLegacy(&r, &out.writer, file.len, legacyKey("hunter2"), &scratch, null);
    try testing.expectEqualStrings("hello secfiles\n", out.written());

    var r2: Io.Reader = .fixed(file);
    var sink: Io.Writer.Discarding = .init(&.{});
    try testing.expectError(error.Truncated, decryptLegacy(&r2, &sink.writer, file.len - 1, legacyKey("hunter2"), &scratch, null));
}
