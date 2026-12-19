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
    automatic,
    process_file: []const u8,
    credentials: Credentials,
    /// Called per physical open. Borrowed bytes must survive the signing call.
    provider: struct { context: ?*anyopaque = null, load: *const fn (?*anyopaque) anyerror!Credentials },
} = .automatic,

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
        .automatic, .process_file => return error.RequiresIo,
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

const Export = struct {
    Version: u8,
    AccessKeyId: []const u8,
    SecretAccessKey: []const u8,
    SessionToken: ?[]const u8 = null,
    Expiration: ?[]const u8 = null,

    fn parse(a: std.mem.Allocator, raw: []const u8, now: i64) !Credentials {
        const value = std.json.parseFromSliceLeaky(Export, a, raw, .{ .ignore_unknown_fields = true }) catch return error.InvalidCredentials;
        if (value.Version != 1 or value.AccessKeyId.len == 0 or value.SecretAccessKey.len == 0) return error.InvalidCredentials;
        if (value.Expiration) |exp| {
            // AWS CLI process format uses ISO 8601 UTC seconds.
            if (exp.len < 20 or exp[4] != '-' or exp[7] != '-' or exp[10] != 'T' or exp[13] != ':' or exp[16] != ':') return error.InvalidExpiration;
            const suffix = exp[19..];
            if (!std.mem.eql(u8, suffix, "Z") and !std.mem.eql(u8, suffix, "+00:00")) return error.InvalidExpiration;
            const date = exp[0..4].* ++ exp[5..7].* ++ exp[8..13].* ++ exp[14..16].* ++ exp[17..19].*;
            for (date, 0..) |b, i| if (i != 8 and !std.ascii.isDigit(b)) return error.InvalidExpiration;
            const year = try std.fmt.parseInt(u16, exp[0..4], 10);
            const month = try std.fmt.parseInt(u8, exp[5..7], 10);
            const day = try std.fmt.parseInt(u8, exp[8..10], 10);
            if (month == 0 or month > 12 or day == 0 or day > std.time.epoch.getDaysInMonth(year, @fromBackingInt(@intCast(month)))) return error.InvalidExpiration;
            if (try std.fmt.parseInt(u8, exp[11..13], 10) > 23 or try std.fmt.parseInt(u8, exp[14..16], 10) > 59 or try std.fmt.parseInt(u8, exp[17..19], 10) > 59) return error.InvalidExpiration;
            const current = try timestamp(now);
            if (std.mem.order(u8, &date, current[0..15]) != .gt) return error.ExpiredCredentials;
        }
        return .{ .access_key = value.AccessKeyId, .secret_key = value.SecretAccessKey, .session_token = value.SessionToken };
    }
};

/// Resolve credentials immediately before each physical login. No shared cache.
pub fn signConnection(self: Iam, io: std.Io, allocator: std.mem.Allocator, host: []const u8, port: u16, user: []const u8, storage: []u8) ![]const u8 {
    if (self.source != .automatic and self.source != .process_file)
        return self.sign(host, port, user, std.Io.Timestamp.now(io, .real).toSeconds(), storage);
    const scratch = try allocator.alloc(u8, 512 * 1024);
    defer allocator.free(scratch);
    defer std.crypto.secureZero(u8, scratch);
    var fixed = std.heap.FixedBufferAllocator.init(scratch);
    const a = fixed.allocator();
    const raw = switch (self.source) {
        .automatic => blk: {
            const result = try std.process.run(a, io, .{
                .argv = &.{ "aws", "configure", "export-credentials", "--format", "process", "--no-cli-pager", "--no-cli-auto-prompt" },
                .stdout_limit = .limited(65536),
                .stderr_limit = .limited(16384),
                .timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(30000) } },
            });
            if (result.term != .exited or result.term.exited != 0) return error.CredentialRefreshFailed;
            break :blk result.stdout;
        },
        .process_file => |path| blk: {
            const buf = try a.alloc(u8, 65537);
            const data = try std.Io.Dir.cwd().readFile(io, path, buf);
            if (data.len == buf.len) return error.InvalidCredentials;
            break :blk data;
        },
        else => unreachable,
    };
    const now = std.Io.Timestamp.now(io, .real).toSeconds();
    var resolved = self;
    resolved.source = .{ .credentials = try Export.parse(a, raw, now) };
    return resolved.sign(host, port, user, now, storage);
}

test "automatic credentials reject stale exports and propagate temporary tokens" {
    const raw =
        \\{"Version":1,"AccessKeyId":"EXAMPLE","SecretAccessKey":"example-secret","SessionToken":"temp","Expiration":"2026-01-01T00:00:00+00:00"}
    ;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fresh = try Export.parse(a, raw, 1767225599);
    try std.testing.expectEqualStrings("temp", fresh.session_token.?);
    try std.testing.expectError(error.ExpiredCredentials, Export.parse(a, raw, 1767225600));
    try std.testing.expectError(error.InvalidCredentials, Export.parse(a, "{}", 0));
    var invalid = raw[0..raw.len].*;
    invalid[std.mem.find(u8, raw, "01-01T").?] = '9';
    try std.testing.expectError(error.InvalidExpiration, Export.parse(a, &invalid, 0));
}

test "a fresh credential file is read at every physical login without fallback" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = "session.json";
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "" });
    const absolute = try tmp.dir.realPathFileAlloc(io, path, a);
    defer a.free(absolute);
    const auth: Iam = .{ .region = "us-east-1", .source = .{ .process_file = absolute } };
    var buf: [2048]u8 = undefined;
    inline for (.{ "FIRST", "SECOND" }) |id| {
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "{\"Version\":1,\"AccessKeyId\":\"" ++ id ++ "\",\"SecretAccessKey\":\"example\"}" });
        const token = try auth.signConnection(io, a, "db.example.org", 5432, "app", &buf);
        try std.testing.expect(std.mem.find(u8, token, "Credential=" ++ id ++ "%2F") != null);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "{}" });
    try std.testing.expectError(error.InvalidCredentials, auth.signConnection(io, a, "db.example.org", 5432, "app", &buf));
}
