//! RSAE client authentication, RSASSA-PSS with SHA-256 (RFC 8017 §9.1.1).
const std = @import("std");
const Hash = std.crypto.hash.sha2.Sha256;
const Rsa = @This();
n: []const u8,
d: []const u8,

pub const Der = struct {
    bytes: []const u8,
    pub fn take(self: *Der, tag: u8) ![]const u8 {
        const b = self.bytes;
        if (b.len < 2 or b[0] != tag) return error.InvalidClientKey;
        var start: usize = 2;
        var len: usize = b[1];
        if (len >= 128) {
            const count = len - 128;
            if (count == 0 or count > 2 or b.len < 2 + count or b[2] == 0) return error.InvalidClientKey;
            len = 0;
            for (b[2..][0..count]) |x| len = len * 256 + x;
            if (len < 128) return error.InvalidClientKey;
            start += count;
        }
        if (len > b.len - start) return error.InvalidClientKey;
        self.bytes = b[start + len ..];
        return b[start..][0..len];
    }
    pub fn sequence(bytes: []const u8) !Der {
        var r: Der = .{ .bytes = bytes };
        const inner = try r.take(48);
        if (r.bytes.len != 0) return error.InvalidClientKey;
        return .{ .bytes = inner };
    }
    fn positive(self: *Der) ![]const u8 {
        const v = try self.take(2);
        if (v.len == 0 or v[0] >= 128) return error.InvalidClientKey;
        if (v[0] != 0) return v;
        if (v.len < 2 or v[1] < 128) return error.InvalidClientKey;
        return v[1..];
    }
};
pub fn parse(bytes: []const u8) !Rsa {
    var r = try Der.sequence(bytes);
    if (!std.mem.eql(u8, try r.take(2), "\x00")) return error.InvalidClientKey;
    const n = try r.positive();
    if ((n.len != 256 and n.len != 384 and n.len != 512) or n[0] < 128 or n[n.len - 1] & 1 == 0) return error.UnsupportedKey;
    if (!std.mem.eql(u8, try r.positive(), "\x01\x00\x01")) return error.UnsupportedKey;
    const d = try r.positive();
    if (d.len > n.len) return error.InvalidClientKey;
    for (0..5) |_| _ = try r.positive();
    if (r.bytes.len != 0) return error.InvalidClientKey;
    return .{ .n = n, .d = d };
}
pub fn sign(self: Rsa, digest: [32]u8, salt: *const [32]u8, out: []u8) ![]const u8 {
    const em = out[0..self.n.len];
    const db = em[0 .. em.len - 33];
    @memset(db, 0);
    db[db.len - 33] = 1;
    @memcpy(db[db.len - 32 ..], salt);
    var h: [32]u8 = undefined;
    Hash.hash(&(@as([8]u8, @splat(0)) ++ digest ++ salt.*), &h, .{});
    @memcpy(em[db.len..][0..32], &h);
    em[em.len - 1] = 0xbc;
    var i: usize = 0;
    while (i < db.len) : (i += 32) {
        var mask: [32]u8 = undefined;
        var counter: [4]u8 = undefined;
        std.mem.writeInt(u32, &counter, @intCast(i / 32), .big);
        Hash.hash(&(h ++ counter), &mask, .{});
        for (db[i..][0..@min(32, db.len - i)], 0..) |*b, j| b.* ^= mask[j];
    }
    em[0] &= 127;
    const M = std.crypto.ff.Modulus(4096);
    const m = try M.fromBytes(self.n, .big);
    const x = try M.Fe.fromBytes(m, em, .big);
    var padded: [512]u8 = @splat(0);
    defer std.crypto.secureZero(u8, &padded);
    @memcpy(padded[padded.len - self.d.len ..], self.d);
    const sig = try m.powWithEncodedExponent(x, padded[padded.len - self.n.len ..], .big);
    const check = try m.powWithEncodedPublicExponent(sig, "\x01\x00\x01", .big);
    if (!check.eql(x)) return error.InvalidClientKey;
    try sig.toBytes(em, .big);
    return em;
}
