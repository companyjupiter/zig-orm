//! PostgreSQL SCRAM-SHA-256 and MySQL challenge responses inside verified TLS.
const std = @import("std");
const crypto = std.crypto;
const Sha = crypto.hash.sha2.Sha256;
const Mac = crypto.auth.hmac.sha2.HmacSha256;
const b64 = std.base64.standard;
pub const Scram = struct {
    nonce: [32]u8 = undefined,
    signature: [32]u8 = undefined,
    state: enum { initial, first, proof, verified } = .initial,

    pub fn start(s: *Scram, io: std.Io, mechanisms: []const u8, w: *std.Io.Writer) !void {
        if (s.state != .initial) return error.AuthenticationFailed;
        var names = std.mem.tokenizeScalar(u8, mechanisms, 0);
        while (names.next()) |name| {
            if (std.mem.eql(u8, name, "SCRAM-SHA-256")) break;
        } else return error.UnsupportedAuthentication;
        var bytes: [24]u8 = undefined;
        try io.randomSecure(&bytes);
        _ = b64.Encoder.encode(&s.nonce, &bytes);
        try w.writeAll("SCRAM-SHA-256\x00");
        try w.writeInt(u32, "n,,n=,r=".len + s.nonce.len, .big);
        try w.print("n,,n=,r={s}", .{s.nonce});
        s.state = .first;
    }
    pub fn respond(s: *Scram, password: []const u8, challenge: []const u8, w: *std.Io.Writer) !void {
        if (s.state != .first) return error.AuthenticationFailed;
        var parts = std.mem.splitScalar(u8, challenge, ',');
        const r = parts.next() orelse return error.InvalidChallenge;
        const salt = parts.next() orelse return error.InvalidChallenge;
        const it = parts.next() orelse return error.InvalidChallenge;
        if (parts.next() != null or !std.mem.startsWith(u8, r, "r=") or !std.mem.startsWith(u8, r[2..], &s.nonce) or r.len <= 34 or !std.mem.startsWith(u8, salt, "s=") or !std.mem.startsWith(u8, it, "i=")) return error.InvalidChallenge;
        const rounds = try std.fmt.parseInt(u32, it[2..], 10);
        if (rounds < 4096 or rounds > 1000000) return error.InvalidChallenge;
        var decoded: [128]u8 = undefined;
        const n = try b64.Decoder.calcSizeForSlice(salt[2..]);
        if (n == 0 or n > decoded.len) return error.InvalidChallenge;
        try b64.Decoder.decode(decoded[0..n], salt[2..]);
        var key: [32]u8 = undefined;
        defer crypto.secureZero(u8, &key);
        try crypto.pwhash.pbkdf2(&key, password, decoded[0..n], rounds, Mac);
        var client: [32]u8 = undefined;
        defer crypto.secureZero(u8, &client);
        Mac.create(&client, "Client Key", &key);
        var stored: [32]u8 = undefined;
        Sha.hash(&client, &stored, .{});
        var server: [32]u8 = undefined;
        defer crypto.secureZero(u8, &server);
        Mac.create(&server, "Server Key", &key);
        var buf: [8192]u8 = undefined;
        const auth = try std.fmt.bufPrint(&buf, "n=,r={s},{s},c=biws,{s}", .{ s.nonce, challenge, r });
        Mac.create(&s.signature, auth, &server);
        var proof: [32]u8 = undefined;
        Mac.create(&proof, auth, &stored);
        for (&proof, client) |*v, b| v.* ^= b;
        var encoded: [44]u8 = undefined;
        try w.print("c=biws,{s},p={s}", .{ r, b64.Encoder.encode(&encoded, &proof) });
        s.state = .proof;
    }
    pub fn verify(s: *Scram, msg: []const u8) !void {
        if (s.state != .proof or msg.len != 46 or !std.mem.startsWith(u8, msg, "v=")) return error.AuthenticationFailed;
        var sig: [32]u8 = undefined;
        if (try b64.Decoder.calcSizeForSlice(msg[2..]) != 32) return error.AuthenticationFailed;
        try b64.Decoder.decode(&sig, msg[2..]);
        if (!crypto.timing_safe.eql([32]u8, sig, s.signature)) return error.AuthenticationFailed;
        s.state = .verified;
    }
};

pub fn mysql(out: *[32]u8, plugin: []const u8, password: []const u8, salt: []const u8) ![]const u8 {
    if (salt.len != 20) return error.InvalidChallenge;
    inline for (.{ crypto.hash.Sha1, Sha }, .{ "mysql_native_password", "caching_sha2_password" }) |Hash, name| {
        if (std.mem.eql(u8, plugin, name)) {
            var first: [Hash.digest_length]u8 = undefined;
            defer crypto.secureZero(u8, &first);
            var second: [Hash.digest_length]u8 = undefined;
            defer crypto.secureZero(u8, &second);
            Hash.hash(password, &first, .{});
            Hash.hash(&first, &second, .{});
            var h = Hash.init(.{});
            if (Hash == Sha) {
                h.update(&second);
                h.update(salt);
            } else {
                h.update(salt);
                h.update(&second);
            }
            const result = out[0..Hash.digest_length];
            h.final(result);
            for (result, first) |*v, b| v.* ^= b;
            return result;
        }
    }
    return error.UnsupportedAuthentication;
}
test "SCRAM rejects nonce substitution before key derivation" {
    var s: Scram = .{};
    var buf: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try s.start(std.testing.io, "SCRAM-SHA-256\x00\x00", &w);
    try std.testing.expectError(error.InvalidChallenge, s.respond("example", "r=bad,s=YQ==,i=4096", &w));
    try std.testing.expectError(error.AuthenticationFailed, s.verify("v=bad"));
}
