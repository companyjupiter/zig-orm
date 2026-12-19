//! Pure Zig SigV4 presigning for RDS IAM database connections.
const std = @import("std");
const Iam = @This();
const Hash = std.crypto.hash.sha2.Sha256;
const Hmac = std.crypto.auth.hmac.sha2.HmacSha256;
const Writer = std.Io.Writer;

pub const Credentials = struct {
    access_key: []const u8,
    secret_key: []const u8,
    session_token: ?[]const u8 = null,

    pub fn fromEnv(env: *const std.process.Environ.Map) !Credentials {
        return .{ .access_key = env.get("AWS_ACCESS_KEY_ID") orelse return error.MissingCredentials, .secret_key = env.get("AWS_SECRET_ACCESS_KEY") orelse return error.MissingCredentials, .session_token = env.get("AWS_SESSION_TOKEN") };
    }
};
region: []const u8,
source: union(enum) {
    credentials: Credentials,
    /// Called per physical open. Borrowed bytes must survive the signing call.
    provider: struct { context: ?*anyopaque = null, load: *const fn (?*anyopaque) anyerror!Credentials },
},

fn escape(w: *Writer, value: []const u8) !void {
    const hex = "0123456789ABCDEF";
    for (value) |b| {
        if (std.ascii.isAlphanumeric(b) or b == '-' or b == '_' or b == '.' or b == '~') try w.writeByte(b) else try w.writeAll(&.{ '%', hex[b >> 4], hex[b & 15] });
    }
}
fn timestamp(seconds: i64) ![16]u8 {
    if (seconds < 0 or seconds > 253402300799) return error.InvalidTime;
    const now = std.time.epoch.EpochSeconds{ .secs = @intCast(seconds) };
    const y = now.getEpochDay().calculateYearDay();
    const m = y.calculateMonthDay();
    const t = now.getDaySeconds();
    var out: [16]u8 = undefined;
    _ = try std.fmt.bufPrint(&out, "{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z", .{ y.year, m.month.numeric(), m.day_index + 1, t.getHoursIntoDay(), t.getMinutesIntoHour(), t.getSecondsIntoMinute() });
    return out;
}

/// Returns a token borrowing storage. Zero the entire buffer after login.
pub fn sign(self: Iam, host: []const u8, port: u16, user: []const u8, seconds: i64, storage: []u8) ![]const u8 {
    const c = switch (self.source) {
        .credentials => |v| v,
        .provider => |p| try p.load(p.context),
    };
    if (c.access_key.len == 0 or c.secret_key.len == 0 or self.region.len == 0 or user.len == 0 or port == 0 or host.len == 0) return error.InvalidConfig;
    for (self.region) |b| if (!std.ascii.isAlphanumeric(b) and b != '-') return error.InvalidRegion;
    try std.Io.net.HostName.validate(host);
    const date = try timestamp(seconds);
    var w = Writer.fixed(storage);
    for (host) |b| try w.writeByte(std.ascii.toLower(b));
    try w.print(":{d}", .{port});
    const authority = w.buffered();
    try w.writeAll("/?");
    const start = w.end;
    try w.writeAll("Action=connect&DBUser=");
    try escape(&w, user);
    try w.writeAll("&X-Amz-Algorithm=AWS4-HMAC-SHA256&X-Amz-Credential=");
    try escape(&w, c.access_key);
    try w.print("%2F{s}%2F{s}%2Frds-db%2Faws4_request&X-Amz-Date={s}&X-Amz-Expires=900", .{ date[0..8], self.region, date });
    if (c.session_token) |token| {
        if (token.len == 0) return error.MissingCredentials;
        try w.writeAll("&X-Amz-Security-Token=");
        try escape(&w, token);
    }
    try w.writeAll("&X-Amz-SignedHeaders=host");
    var request = Hash.init(.{});
    request.update("GET\n/\n");
    request.update(w.buffered()[start..]);
    request.update("\nhost:");
    request.update(authority);
    request.update("\n\nhost\ne3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855");
    var buf: [512]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    const initial = try std.fmt.bufPrint(&buf, "AWS4{s}", .{c.secret_key});
    var key: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &key);
    Hmac.create(&key, date[0..8], initial);
    for ([_][]const u8{ self.region, "rds-db", "aws4_request" }) |part| {
        var next: [32]u8 = undefined;
        Hmac.create(&next, part, &key);
        key = next;
        std.crypto.secureZero(u8, &next);
    }
    const message = try std.fmt.bufPrint(&buf, "AWS4-HMAC-SHA256\n{s}\n{s}/{s}/rds-db/aws4_request\n{x}", .{ date, date[0..8], self.region, request.finalResult() });
    var signature: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &signature);
    Hmac.create(&signature, message, &key);
    try w.print("&X-Amz-Signature={x}", .{signature});
    return w.buffered();
}

test "AWS CLI SigV4 vector with session token False" {
    const auth: Iam = .{ .region = "us-east-1", .source = .{ .credentials = .{ .access_key = "EXAMPLEONLY", .secret_key = "example-secret", .session_token = null } } };
    var buf: [2048]u8 = undefined;
    const signed = try auth.sign("db.example.org", 5432, "db +/user", 1797682925, &buf);
    try std.testing.expectEqualStrings("95cb44d5fdecaaca1015b6013628735e63e1204a46cd0bafa61aaa14619ef63a", signed[signed.len - 64 ..]);
}

test "AWS CLI SigV4 vector with session token True" {
    const auth: Iam = .{ .region = "us-east-1", .source = .{ .credentials = .{ .access_key = "EXAMPLEONLY", .secret_key = "example-secret", .session_token = "temporary/+= token" } } };
    var buf: [2048]u8 = undefined;
    const signed = try auth.sign("db.example.org", 5432, "db +/user", 1797682926, &buf);
    try std.testing.expectEqualStrings("a16f31c0c16be33e8135d51c93d3615f6d4000ce639684c0f39bbe732e31006e", signed[signed.len - 64 ..]);
}

test "provider rotates temporary credentials and propagates refresh failures" {
    const Provider = struct {
        calls: usize = 0,
        fn load(ctx: ?*anyopaque) !Credentials {
            const self: *@This() = @ptrCast(@alignCast(ctx.?));
            self.calls += 1;
            if (self.calls > 2) return error.RefreshFailed;
            return .{ .access_key = if (self.calls == 1) "FIRST" else "SECOND", .secret_key = "example-secret", .session_token = &@as([2048]u8, @splat(47)) };
        }
    };
    var provider = Provider{};
    const auth: Iam = .{ .region = "us-east-1", .source = .{ .provider = .{ .context = &provider, .load = Provider.load } } };
    var buf: [8192]u8 = undefined;
    for ([_][]const u8{ "FIRST", "SECOND" }) |expected| {
        const token = try auth.sign("db.example.org", 3306, "fixture", 1797682926, &buf);
        try std.testing.expect(std.mem.find(u8, token, expected) != null);
        try std.testing.expect(token.len > 4096);
    }
    try std.testing.expectError(error.RefreshFailed, auth.sign("db.example.org", 3306, "fixture", 1797682926, &buf));
}
