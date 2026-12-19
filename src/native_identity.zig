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
pub fn fromPem(storage: *PemStorage, certificates: []const u8, private_key: []const u8) !Identity {
    storage.deinit();
    errdefer storage.deinit();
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
    rest = std.mem.trim(u8, private_key, " \r\n\t");
    inline for (.{ "PRIVATE KEY", "EC PRIVATE KEY", "RSA PRIVATE KEY" }, 0..) |label, i| {
        if (std.mem.startsWith(u8, rest, "-----BEGIN " ++ label ++ "-----")) {
            const bytes = try block(&rest, label, &storage.secret);
            if (rest.len != 0) return error.InvalidPem;
            const chain = storage.certs[0..count];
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
