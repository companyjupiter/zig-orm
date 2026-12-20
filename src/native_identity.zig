//! Borrowed RSA or ECDSA P-256 identity. Keep the key and leaf-first DER chain
//! alive until the last connection (including pool reconnects) closes.
const std = @import("std");
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const Identity = @This();
chain: []const []const u8,
key: *const [32]u8 = &@as([32]u8, @splat(0)),
rsa: ?Rsa = null,

/// Accept unencrypted SEC1 DER with explicit prime256v1 named-curve parameters.
pub fn fromSec1(chain: []const []const u8, der: []const u8) !Identity {
    const prefix = "\x02\x01\x01\x04\x20";
    const curve = "\xa0\x0a\x06\x08\x2a\x86\x48\xce\x3d\x03\x01\x07";
    if ((der.len != 121 and der.len != 51) or der[0] != 0x30 or der[1] != der.len - 2 or !std.mem.eql(u8, der[2..7], prefix) or !std.mem.eql(u8, der[39..51], curve)) return error.InvalidClientKey;
    if (der.len == 121 and !std.mem.eql(u8, der[51..56], "\xa1\x44\x03\x42\x00")) return error.InvalidClientKey;
    return .{ .chain = chain, .key = der[7..39] };
}

pub fn certificate(identity: ?Identity, tls13: bool, out: []u8) ![]const u8 {
    var w = std.Io.Writer.fixed(out);
    try w.writeByte(11);
    try w.writeAll("\x00\x00\x00");
    if (tls13) try w.writeByte(0);
    const start = w.end;
    try w.writeAll("\x00\x00\x00");
    if (identity) |id| {
        if (id.chain.len == 0) return error.InvalidClientCertificate;
        for (id.chain) |cert| {
            if (cert.len < 4 or cert[0] != 0x30 or cert.len > out.len) return error.InvalidClientCertificate;
            try w.writeInt(u24, @intCast(cert.len), .big);
            try w.writeAll(cert);
            if (tls13) try w.writeInt(u16, 0, .big);
        }
    }
    std.mem.writeInt(u24, out[1..4], @intCast(w.end - 4), .big);
    std.mem.writeInt(u24, out[start..][0..3], @intCast(w.end - start - 3), .big);
    return w.buffered();
}
pub fn scheme(self: Identity) u16 {
    return if (self.rsa != null) 0x0804 else 0x0403;
}
pub fn proof(self: Identity, digest: [32]u8, salt: *const [32]u8, buf: *[520]u8) ![]const u8 {
    const bytes = if (self.rsa) |rsa| try rsa.sign(digest, salt, buf[8..]) else ec: {
        var pair = try Ecdsa.KeyPair.fromSecretKey(try Ecdsa.SecretKey.fromBytes(self.key.*));
        defer std.crypto.secureZero(u8, &pair.secret_key.bytes);
        const sig = try pair.signPrehashed(digest, null);
        break :ec sig.toDer(buf[8..][0..Ecdsa.Signature.der_encoded_length_max]);
    };
    buf[0] = 15;
    std.mem.writeInt(u24, buf[1..4], @intCast(4 + bytes.len), .big);
    std.mem.writeInt(u16, buf[4..6], self.scheme(), .big);
    std.mem.writeInt(u16, buf[6..8], @intCast(bytes.len), .big);
    return buf[0 .. 8 + bytes.len];
}
test "invalid and empty client identity are rejected" {
    try std.testing.expectError(error.InvalidClientKey, fromSec1(&.{}, ""));
    var buf: [128]u8 = undefined;
    const key: [32]u8 = @splat(0);
    try std.testing.expectError(error.InvalidClientCertificate, certificate(.{ .key = &key, .chain = &.{} }, true, &buf));
}

const Rsa = @import("native_rsa.zig");
pub fn fromPkcs1(chain: []const []const u8, der: []const u8) !Identity {
    return .{ .chain = chain, .rsa = try Rsa.parse(der) };
}
pub fn fromPkcs8(chain: []const []const u8, der: []const u8) !Identity {
    var r = try Rsa.Der.sequence(der);
    if (!std.mem.eql(u8, try r.take(2), "\x00")) return error.InvalidClientKey;
    const alg = try r.take(48);
    const key_bytes = try r.take(4);
    if (r.bytes.len != 0) return error.InvalidClientKey;
    if (std.mem.eql(u8, alg, "\x06\x09\x2a\x86\x48\x86\xf7\x0d\x01\x01\x01\x05\x00")) return fromPkcs1(chain, key_bytes);
    if (!std.mem.eql(u8, alg, "\x06\x07\x2a\x86\x48\xce\x3d\x02\x01\x06\x08\x2a\x86\x48\xce\x3d\x03\x01\x07")) return error.UnsupportedKey;
    var ec = try Rsa.Der.sequence(key_bytes);
    if (!std.mem.eql(u8, try ec.take(2), "\x01")) return error.InvalidClientKey;
    const scalar = try ec.take(4);
    if (scalar.len != 32) return error.InvalidClientKey;
    if (ec.bytes.len > 0 and ec.bytes[0] == 0xa0 and !std.mem.eql(u8, try ec.take(0xa0), "\x06\x08\x2a\x86\x48\xce\x3d\x03\x01\x07")) return error.InvalidClientKey;
    if (ec.bytes.len > 0) _ = try ec.take(0xa1);
    if (ec.bytes.len != 0) return error.InvalidClientKey;
    return .{ .chain = chain, .key = scalar[0..32] };
}
pub const PemStorage = struct {
    /// Temporary scrypt workspace. Wiped before being returned to this allocator.
    scratch_allocator: std.mem.Allocator = std.heap.page_allocator,
    certs: [16][]const u8 = undefined,
    data: [15000]u8 = undefined,
    secret: [4096]u8 = undefined,
    pub fn deinit(self: *PemStorage) void {
        std.crypto.secureZero(u8, &self.secret);
    }
};
fn block(input: *[]const u8, comptime label: []const u8, dest: []u8) ![]const u8 {
    const begin = "-----BEGIN " ++ label ++ "-----";
    const end = "-----END " ++ label ++ "-----";
    if (!std.mem.startsWith(u8, input.*, begin)) return error.InvalidPem;
    const rest = input.*[begin.len..];
    const n = std.mem.find(u8, rest, end) orelse return error.InvalidPem;
    const decoder = std.base64.standard.decoderWithIgnore(" \r\n\t");
    const count = try decoder.decode(dest, rest[0..n]);
    if (count == 0) return error.InvalidPem;
    input.* = std.mem.trim(u8, rest[n + end.len ..], " \r\n\t");
    return dest[0..count];
}
fn readChain(storage: *PemStorage, certificates: []const u8) ![]const []const u8 {
    var rest = std.mem.trim(u8, certificates, " \r\n\t");
    var used: usize = 0;
    var count: usize = 0;
    while (rest.len > 0) {
        if (count == storage.certs.len) return error.InvalidClientCertificate;
        const cert = try block(&rest, "CERTIFICATE", storage.data[used..]);
        _ = try Rsa.Der.sequence(cert);
        storage.certs[count] = cert;
        used += cert.len;
        count += 1;
    }
    if (count == 0) return error.InvalidClientCertificate;
    return storage.certs[0..count];
}
pub fn fromPem(storage: *PemStorage, certificates: []const u8, private_key: []const u8) !Identity {
    storage.deinit();
    errdefer storage.deinit();
    const chain = try readChain(storage, certificates);
    var rest = std.mem.trim(u8, private_key, " \r\n\t");
    inline for (.{ "PRIVATE KEY", "EC PRIVATE KEY", "RSA PRIVATE KEY" }, 0..) |label, i| {
        if (std.mem.startsWith(u8, rest, "-----BEGIN " ++ label ++ "-----")) {
            const bytes = try block(&rest, label, &storage.secret);
            if (rest.len != 0) return error.InvalidPem;

            return switch (i) {
                0 => fromPkcs8(chain, bytes),
                1 => fromSec1(chain, bytes),
                else => fromPkcs1(chain, bytes),
            };
        }
    }
    return error.UnsupportedKey;
}
test "PEM rejects missing keys and invalid DER" {
    var storage: PemStorage = .{};
    try std.testing.expectError(error.InvalidPem, fromPem(&storage, "bad", ""));
    try std.testing.expectError(error.InvalidClientKey, fromPkcs1(&.{}, "\x30\x82\xff\xff"));
    try std.testing.expectError(error.InvalidClientKey, fromPkcs8(&.{}, ""));
}

// RFC 8018 PBES2, PBKDF2-HMAC-SHA256 and AES-CBC.
const Der = Rsa.Der;
fn expectOid(r: *Der, oid: []const u8) !void {
    if (!std.mem.eql(u8, try r.take(6), oid)) return error.UnsupportedKey;
}
fn number(r: *Der) !u32 {
    const v = try r.take(2);
    if (v.len == 0 or v.len > 4 or v[0] >= 128 or (v.len > 1 and v[0] == 0 and v[1] < 128)) return error.InvalidClientKey;
    var n: u32 = 0;
    for (v) |b| n = n * 256 + b;
    return n;
}
fn decrypt(storage: *PemStorage, bytes: []const u8, password: []const u8) ![]const u8 {
    var top = try Der.sequence(bytes);
    var alg: Der = .{ .bytes = try top.take(48) };
    try expectOid(&alg, "\x2a\x86\x48\x86\xf7\x0d\x01\x05\x0d");
    var params = try Der.sequence(alg.bytes);
    var kdf: Der = .{ .bytes = try params.take(48) };
    const algorithm = try kdf.take(6);
    const use_scrypt = std.mem.eql(u8, algorithm, "\x2b\x06\x01\x04\x01\xda\x47\x04\x0b");
    if (!use_scrypt and !std.mem.eql(u8, algorithm, "\x2a\x86\x48\x86\xf7\x0d\x01\x05\x0c")) return error.UnsupportedKey;
    var config = try Der.sequence(kdf.bytes);
    const salt = try config.take(4);
    const rounds = try number(&config);
    if (salt.len < 8 or salt.len > 128 or rounds == 0 or rounds > 2_000_000) return error.InvalidParameters;
    const params_scrypt = if (use_scrypt) try scryptParams(rounds, try number(&config), try number(&config)) else null;
    const size = if (config.bytes.len > 0 and config.bytes[0] == 2) try number(&config) else null;
    if (use_scrypt) {
        if (config.bytes.len != 0) return error.InvalidClientKey;
    } else {
        var prf = try Der.sequence(config.bytes);
        try expectOid(&prf, "\x2a\x86\x48\x86\xf7\x0d\x02\x09");
        if (prf.bytes.len != 0 and !std.mem.eql(u8, prf.bytes, "\x05\x00")) return error.InvalidClientKey;
    }
    var cipher = try Der.sequence(params.bytes);
    const oid = try cipher.take(6);
    const iv = try cipher.take(4);
    const data = try top.take(4);
    if (cipher.bytes.len != 0 or top.bytes.len != 0 or iv.len != 16 or data.len == 0 or data.len % 16 != 0 or data.len > storage.secret.len) return error.InvalidClientKey;
    inline for (.{ 16, 32 }, .{ 2, 42 }) |len, id| {
        if (std.mem.eql(u8, oid, "\x60\x86\x48\x01\x65\x03\x04\x01" ++ [1]u8{id})) {
            if (size) |declared| {
                if (declared != len) return error.InvalidParameters;
            }
            var key: [len]u8 = undefined;
            defer std.crypto.secureZero(u8, &key);
            if (params_scrypt) |cost| {
                // Keep all intermediate memory in one explicitly wiped allocation.
                const scratch_size = 128 * @as(usize, cost.r) * (@as(usize, rounds) + cost.p + 2);
                const arena = try storage.scratch_allocator.alloc(u8, scratch_size + 48);
                defer storage.scratch_allocator.free(arena);
                defer std.crypto.secureZero(u8, arena);
                var fixed = std.heap.FixedBufferAllocator.init(arena);
                try std.crypto.pwhash.scrypt.kdf(fixed.allocator(), &key, password, salt, cost);
            } else try std.crypto.pwhash.pbkdf2(&key, password, salt, rounds, std.crypto.auth.hmac.sha2.HmacSha256);
            return decryptCbc(storage, key, iv[0..16], data);
        }
    }
    return error.UnsupportedKey;
}
fn scryptParams(n: u32, r: u32, p: u32) !std.crypto.pwhash.scrypt.Params {
    // Bound both memory and CPU before allocating from key-controlled parameters.
    if (n < 2 or !std.math.isPowerOfTwo(n) or r == 0 or r > 32 or p == 0 or p > 16 or @as(u64, n) * r > 1 << 20 or @as(u64, n) * r * p > 1 << 21) return error.InvalidParameters;
    return .{ .ln = @intCast(@ctz(n)), .r = @intCast(r), .p = @intCast(p) };
}
fn decryptCbc(storage: *PemStorage, key: anytype, iv: *const [16]u8, data: []const u8) ![]const u8 {
    if (data.len == 0 or data.len % 16 != 0 or data.len > storage.secret.len) return error.InvalidClientKey;
    const Aes = if (key.len == 16) std.crypto.core.aes.Aes128 else std.crypto.core.aes.Aes256;
    var ctx = Aes.initDec(key);
    defer std.crypto.secureZero(u8, std.mem.asBytes(&ctx));
    var prev = iv;
    var i: usize = 0;
    while (i < data.len) : (i += 16) {
        const dst = storage.secret[i..][0..16];
        const src = data[i..][0..16];
        ctx.decrypt(dst, src);
        for (dst, prev) |*b, x| b.* ^= x;
        prev = src;
    }
    const pad = storage.secret[data.len - 1];
    var bad: u8 = @intFromBool(pad == 0 or pad > 16);
    for (0..16) |j| bad |= (storage.secret[data.len - 1 - j] ^ pad) & (0 -% @as(u8, @intFromBool(j < pad)));
    if (bad != 0) return error.InvalidClientKey;
    return storage.secret[0 .. data.len - pad];
}
pub fn fromEncryptedPkcs8(storage: *PemStorage, chain: []const []const u8, der: []const u8, password: []const u8) !Identity {
    storage.deinit();
    errdefer storage.deinit();
    const plain = try decrypt(storage, der, password);
    return fromPkcs8(chain, plain) catch error.InvalidClientKey;
}
pub fn fromEncryptedPem(storage: *PemStorage, certificates: []const u8, pem: []const u8, password: []const u8) !Identity {
    storage.deinit();
    const chain = try readChain(storage, certificates);
    var rest = std.mem.trim(u8, pem, " \r\n\t");
    var encrypted: [4608]u8 = undefined;
    inline for (.{ "RSA PRIVATE KEY", "EC PRIVATE KEY" }, 0..) |label, index| {
        if (std.mem.startsWith(u8, rest, "-----BEGIN " ++ label ++ "-----")) {
            errdefer storage.deinit();
            const plain = try legacy(storage, label, rest, password);
            return (if (index == 0) fromPkcs1(chain, plain) else fromSec1(chain, plain)) catch error.InvalidClientKey;
        }
    }
    const bytes = try block(&rest, "ENCRYPTED PRIVATE KEY", &encrypted);
    if (rest.len != 0) return error.InvalidPem;
    return fromEncryptedPkcs8(storage, chain, bytes, password);
}
test "encrypted key failures clear private storage" {
    var storage: PemStorage = .{};
    @memset(&storage.secret, 1);
    try std.testing.expectError(error.InvalidClientKey, fromEncryptedPkcs8(&storage, &.{}, "\x30\x80", "test"));
    try std.testing.expect(std.mem.allEqual(u8, &storage.secret, 0));
}

// Traditional OpenSSL compatibility only. Never use this KDF for new keys.
fn legacy(storage: *PemStorage, comptime label: []const u8, pem: []const u8, password: []const u8) ![]const u8 {
    const footer = "-----END " ++ label ++ "-----";
    if (!std.mem.endsWith(u8, pem, footer)) return error.InvalidPem;
    var lines = std.mem.splitScalar(u8, pem[0 .. pem.len - footer.len], '\n');
    inline for (.{ "-----BEGIN " ++ label ++ "-----", "Proc-Type: 4,ENCRYPTED" }) |expected| {
        if (!std.mem.eql(u8, std.mem.trimEnd(u8, lines.next() orelse return error.InvalidPem, "\r"), expected)) return error.InvalidPem;
    }
    const info = std.mem.trimEnd(u8, lines.next() orelse return error.InvalidPem, "\r");
    if (std.mem.trimEnd(u8, lines.next() orelse return error.InvalidPem, "\r").len != 0) return error.InvalidPem;
    inline for (.{ "AES-128-CBC", "AES-256-CBC" }, .{ 16, 32 }) |name, len| {
        const prefix = "DEK-Info: " ++ name ++ ",";
        if (std.mem.startsWith(u8, info, prefix)) {
            if (info.len != prefix.len + 32) return error.InvalidPem;
            var iv: [16]u8 = undefined;
            _ = try std.fmt.hexToBytes(&iv, info[prefix.len..]);
            var ciphertext: [4096]u8 = undefined;
            const decoder = std.base64.standard.decoderWithIgnore("\r\n \t");
            const count = try decoder.decode(&ciphertext, lines.rest());
            var key: [len]u8 = undefined;
            defer std.crypto.secureZero(u8, &key);
            inline for (0..len / 16) |i| {
                var md = std.crypto.hash.Md5.init(.{});
                defer std.crypto.secureZero(u8, std.mem.asBytes(&md));
                if (i > 0) md.update(key[0..16]);
                md.update(password);
                md.update(iv[0..8]);
                md.final(key[i * 16 ..][0..16]);
            }
            return decryptCbc(storage, key, &iv, ciphertext[0..count]);
        }
    }
    return error.UnsupportedKey;
}

test "reject unsafe scrypt costs before allocation" {
    try std.testing.expectError(error.InvalidParameters, scryptParams(3, 8, 1));
    try std.testing.expectError(error.InvalidParameters, scryptParams(1 << 20, 8, 1));
    try std.testing.expectError(error.InvalidParameters, scryptParams(1 << 17, 8, 16));
    try std.testing.expectError(error.InvalidParameters, scryptParams(16384, 0, 1));
}
