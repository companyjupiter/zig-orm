//! Borrowed ECDSA P-256 identity. Keep the key and leaf-first DER chain
//! alive until the last connection (including pool reconnects) closes.
const std = @import("std");
const Ecdsa = std.crypto.sign.ecdsa.EcdsaP256Sha256;
const Identity = @This();
chain: []const []const u8,
key: *const [32]u8,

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
pub fn proof(self: Identity, digest: [32]u8, buf: *[96]u8) ![]const u8 {
    var pair = try Ecdsa.KeyPair.fromSecretKey(try Ecdsa.SecretKey.fromBytes(self.key.*));
    defer std.crypto.secureZero(u8, &pair.secret_key.bytes);
    const sig = try pair.signPrehashed(digest, null);
    const bytes = sig.toDer(buf[8..][0..Ecdsa.Signature.der_encoded_length_max]);
    buf[0] = 15;
    std.mem.writeInt(u24, buf[1..4], @intCast(4 + bytes.len), .big);
    std.mem.writeInt(u16, buf[4..6], 0x0403, .big);
    std.mem.writeInt(u16, buf[6..8], @intCast(bytes.len), .big);
    return buf[0 .. 8 + bytes.len];
}
test "invalid and empty client identity are rejected" {
    try std.testing.expectError(error.InvalidClientKey, fromSec1(&.{}, ""));
    var buf: [128]u8 = undefined;
    const key: [32]u8 = @splat(0);
    try std.testing.expectError(error.InvalidClientCertificate, certificate(.{ .key = &key, .chain = &.{} }, true, &buf));
}
