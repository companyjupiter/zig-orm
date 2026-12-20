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
    expiration: ?[]const u8 = null,

    pub fn fromEnv(env: *const std.process.Environ.Map) !Credentials {
        return .{ .access_key = env.get("AWS_ACCESS_KEY_ID") orelse return error.MissingCredentials, .secret_key = env.get("AWS_SECRET_ACCESS_KEY") orelse return error.MissingCredentials, .session_token = env.get("AWS_SESSION_TOKEN") };
    }
};
region: []const u8,
source: Source = .automatic,

pub const Source = union(enum) {
    /// Native IMDSv2 by default. Use ecs or sts for other native providers.
    automatic,
    aws_cli,
    /// EC2 instance profile over IMDSv2.
    ec2,
    /// ECS AWS_CONTAINER_CREDENTIALS_RELATIVE_URI on the task metadata host.
    ecs: []const u8,
    sts: Sts,
    process_file: []const u8,
    credentials: Credentials,
    /// Called per physical open. Borrowed bytes must survive the signing call.
    provider: struct { context: ?*anyopaque = null, load: *const fn (?*anyopaque) anyerror!Credentials },
};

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
        .ec2, .ecs, .sts, .automatic, .aws_cli, .process_file => return error.RequiresIo,
        .credentials => |v| v,
        .provider => |p| try p.load(p.context),
    };
    if (c.access_key.len == 0 or c.secret_key.len == 0 or self.region.len == 0 or user.len == 0 or port == 0 or host.len == 0) return error.InvalidConfig;
    for (self.region) |b| if (!std.ascii.isAlphanumeric(b) and b != '-') return error.InvalidRegion;
    try std.Io.net.HostName.validate(host);
    if (c.expiration) |exp| try Export.checkExpiry(exp, seconds);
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
    var signature = try signatureFor(c, date, self.region, "rds-db", request.finalResult());
    defer std.crypto.secureZero(u8, &signature);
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
        const value = std.json.parseFromSliceLeaky(Export, a, raw, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidCredentials,
        };
        if (value.Version != 1 or value.AccessKeyId.len == 0 or value.SecretAccessKey.len == 0) return error.InvalidCredentials;
        if (value.Expiration) |exp| try checkExpiry(exp, now);
        return .{ .access_key = value.AccessKeyId, .secret_key = value.SecretAccessKey, .session_token = value.SessionToken };
    }
    fn checkExpiry(exp: []const u8, now: i64) !void {
        // AWS CLI process format uses ISO 8601 UTC seconds.
        if (exp.len < 20 or exp[4] != '-' or exp[7] != '-' or exp[10] != 'T' or exp[13] != ':' or exp[16] != ':') return error.InvalidExpiration;
        var suffix = exp[19..];
        if (suffix[0] == '.') {
            var n: usize = 1;
            while (n < suffix.len and std.ascii.isDigit(suffix[n])) n += 1;
            if (n == 1 or n > 10) return error.InvalidExpiration;
            suffix = suffix[n..];
        }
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
};

/// Native session metadata. No secret key, token or borrowed buffers.
pub const SessionInfo = struct {
    fingerprint: [32]u8,
    expiration: [20]u8,
    pub fn expired(self: SessionInfo, now: i64) !bool {
        Export.checkExpiry(&self.expiration, now) catch |err| switch (err) {
            error.ExpiredCredentials => return true,
            else => return err,
        };
        return false;
    }
};
/// Resolve credentials immediately before each physical login. No shared cache.
pub fn signConnection(self: Iam, io: std.Io, allocator: std.mem.Allocator, host: []const u8, port: u16, user: []const u8, storage: []u8) ![]const u8 {
    return self.signTracked(io, allocator, host, port, user, storage, null);
}
pub fn signTracked(self: Iam, io: std.Io, allocator: std.mem.Allocator, host: []const u8, port: u16, user: []const u8, storage: []u8, info: ?*?SessionInfo) ![]const u8 {
    if (info) |dest| dest.* = null;

    if (self.source == .automatic or self.source == .ec2 or self.source == .ecs or self.source == .sts) return self.nativeLogin(io, allocator, host, port, user, storage, info);
    if (self.source != .aws_cli and self.source != .process_file)
        return self.sign(host, port, user, std.Io.Timestamp.now(io, .real).toSeconds(), storage);
    const scratch = try allocator.alloc(u8, 512 * 1024);
    defer allocator.free(scratch);
    defer std.crypto.secureZero(u8, scratch);
    var fixed = std.heap.FixedBufferAllocator.init(scratch);
    const a = fixed.allocator();
    const raw = switch (self.source) {
        .aws_cli => blk: {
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

fn signatureFor(c: Credentials, date: [16]u8, region: []const u8, service: []const u8, digest: [32]u8) ![32]u8 {
    var buf: [512]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    const initial = try std.fmt.bufPrint(&buf, "AWS4{s}", .{c.secret_key});
    var key: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &key);
    Hmac.create(&key, date[0..8], initial);
    for ([_][]const u8{ region, service, "aws4_request" }) |part| {
        var next: [32]u8 = undefined;
        Hmac.create(&next, part, &key);
        key = next;
        std.crypto.secureZero(u8, &next);
    }
    const message = try std.fmt.bufPrint(&buf, "AWS4-HMAC-SHA256\n{s}\n{s}/{s}/{s}/aws4_request\n{x}", .{ date, date[0..8], region, service, digest });
    var signature: [32]u8 = undefined;

    Hmac.create(&signature, message, &key);
    return signature;
}

/// With role_arn set, calls AssumeRole. Otherwise uses GetSessionToken
/// with a long-lived IAM user key. The optional override is loopback only.
pub const Sts = struct {
    bootstrap: Credentials,
    role_arn: ?[]const u8 = null,
    duration_seconds: u16 = 3600,
    emulator: ?struct { port: u16, ca_file: []const u8 } = null,
};

fn nativeLogin(self: Iam, io: std.Io, allocator: std.mem.Allocator, host: []const u8, port: u16, user: []const u8, storage: []u8, info: ?*?SessionInfo) anyerror![]const u8 {
    const Result = union(enum) { login: anyerror![]const u8, deadline: void };
    var queue: [2]Result = undefined;
    var select = std.Io.Select(Result).init(io, &queue);
    defer select.cancelDiscard();
    try select.concurrent(.deadline, timeout, .{io});
    try select.concurrent(.login, resolve, .{ self, io, allocator, host, port, user, storage, info });
    return switch (try select.await()) {
        .deadline => error.CredentialTimeout,
        .login => |result| result,
    };
}
fn timeout(io: std.Io) void {
    const deadline: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(10000) } };
    deadline.sleep(io) catch {};
}
fn resolve(self: Iam, io: std.Io, allocator: std.mem.Allocator, host: []const u8, port: u16, user: []const u8, storage: []u8, info: ?*?SessionInfo) anyerror![]const u8 {
    // Wipe request, response and JSON scratch after the RDS token is signed.
    const scratch = try allocator.alloc(u8, 512 * 1024);
    defer allocator.free(scratch);
    defer std.crypto.secureZero(u8, scratch);
    var fixed = std.heap.FixedBufferAllocator.init(scratch);
    const a = fixed.allocator();
    var client: std.http.Client = .{ .io = io, .allocator = allocator };
    defer client.deinit();
    const credentials = try self.fetchNative(&client, a, "http://169.254.169.254/latest/", "http://169.254.170.2");
    var resolved = self;
    if (info) |dest| {
        const expiration = credentials.expiration orelse return error.InvalidExpiration;
        var fingerprint: [32]u8 = undefined;
        Hash.hash(credentials.access_key, &fingerprint, .{});
        dest.* = .{ .fingerprint = fingerprint, .expiration = expiration[0..19].* ++ "Z".* };
    }
    resolved.source = .{ .credentials = credentials };
    return resolved.sign(host, port, user, std.Io.Timestamp.now(io, .real).toSeconds(), storage);
}

fn fetchNative(self: Iam, client: *std.http.Client, a: std.mem.Allocator, instance_base: []const u8, task_base: []const u8) !Credentials {
    return switch (self.source) {
        .automatic, .ec2 => instance(client, a, instance_base),
        .ecs => |path| container(client, a, task_base, path),
        .sts => |opts| self.session(client, a, opts),
        else => unreachable,
    };
}

fn requestBody(client: *std.http.Client, a: std.mem.Allocator, url: []const u8, method: std.http.Method, headers: []const std.http.Header, payload: ?[]const u8) ![]const u8 {
    var out = Writer.fixed(try a.alloc(u8, 65536));
    // Keep the destination fixed. These headers must never follow redirects.
    const result = try client.fetch(.{
        .location = .{ .url = url },
        .method = method,
        .payload = payload,
        .keep_alive = false,
        .redirect_behavior = .not_allowed,
        .response_writer = &out,
        .extra_headers = headers,
        .headers = .{ .accept_encoding = .omit },
    });
    if (result.status != .ok) return error.CredentialRefreshFailed;
    return out.buffered();
}
fn metadata(a: std.mem.Allocator, raw: []const u8, now: i64) !Credentials {
    const Response = struct { AccessKeyId: []const u8, SecretAccessKey: []const u8, Token: []const u8, Expiration: []const u8, Code: []const u8 = "Success" };
    const x = std.json.parseFromSliceLeaky(Response, a, raw, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidCredentials,
    };
    if (!std.mem.eql(u8, x.Code, "Success")) return error.CredentialRefreshFailed;
    return temporary(x.AccessKeyId, x.SecretAccessKey, x.Token, x.Expiration, now);
}
fn temporary(id: []const u8, secret: []const u8, token: []const u8, expires: []const u8, now: i64) !Credentials {
    if (id.len == 0 or secret.len == 0 or token.len == 0) return error.InvalidCredentials;
    try Export.checkExpiry(expires, now);
    return .{ .access_key = id, .secret_key = secret, .session_token = token, .expiration = expires };
}
fn safePart(value: []const u8, extra: []const u8) !void {
    if (value.len == 0) return error.InvalidCredentials;
    for (value) |b| if (!std.ascii.isAlphanumeric(b) and std.mem.findScalar(u8, extra, b) == null) return error.InvalidCredentials;
}
fn instance(client: *std.http.Client, a: std.mem.Allocator, base: []const u8) !Credentials {
    const raw = try requestBody(client, a, try std.mem.concat(a, u8, &.{ base, "api/token" }), .PUT, &.{.{ .name = "X-aws-ec2-metadata-token-ttl-seconds", .value = "60" }}, "");
    const token = std.mem.trim(u8, raw, "\r\n");
    if (token.len == 0 or token.len > 4096 or std.mem.findAny(u8, token, "\r\n\x00") != null) return error.InvalidCredentials;
    const headers = [_]std.http.Header{.{ .name = "X-aws-ec2-metadata-token", .value = token }};
    const url = try std.mem.concat(a, u8, &.{ base, "meta-data/iam/security-credentials/" });
    const role = std.mem.trim(u8, try requestBody(client, a, url, .GET, &headers, null), "\r\n");
    try safePart(role, "_+=,.@-");
    const json = try requestBody(client, a, try std.mem.concat(a, u8, &.{ url, role }), .GET, &headers, null);
    return metadata(a, json, std.Io.Timestamp.now(client.io, .real).toSeconds());
}
fn container(client: *std.http.Client, a: std.mem.Allocator, base: []const u8, path: []const u8) !Credentials {
    if (!std.mem.startsWith(u8, path, "/v2/credentials/")) return error.InvalidCredentials;
    try safePart(path["/v2/credentials/".len..], "-_");
    const json = try requestBody(client, a, try std.mem.concat(a, u8, &.{ base, path }), .GET, &.{}, null);
    return metadata(a, json, std.Io.Timestamp.now(client.io, .real).toSeconds());
}

fn xml(raw: []const u8, comptime name: []const u8) ![]const u8 {
    const tag = "<" ++ name ++ ">";
    const qualified = "<" ++ name ++ " xmlns=\"https://sts.amazonaws.com/doc/2011-06-15/\">";
    const start = if (std.mem.find(u8, raw, tag)) |i| i + tag.len else if (std.mem.find(u8, raw, qualified)) |i| i + qualified.len else return error.InvalidCredentials;
    const tail = raw[start..];
    const n = std.mem.find(u8, tail, "</" ++ name ++ ">") orelse return error.InvalidCredentials;
    if (std.mem.find(u8, tail, tag) != null or (!std.mem.eql(u8, name, "Credentials") and std.mem.findAny(u8, tail[0..n], "<&") != null)) return error.InvalidCredentials;
    return tail[0..n];
}
fn session(self: Iam, client: *std.http.Client, a: std.mem.Allocator, opts: Sts) !Credentials {
    try safePart(self.region, "-");
    const c = opts.bootstrap;
    if (c.expiration) |exp| try Export.checkExpiry(exp, std.Io.Timestamp.now(client.io, .real).toSeconds());
    try safePart(c.access_key, "");
    if (c.secret_key.len == 0) return error.MissingCredentials;
    const now = std.Io.Timestamp.now(client.io, .real);
    const date = try timestamp(now.toSeconds());
    const host = if (opts.emulator) |local| blk: {
        if (!std.fs.path.isAbsolute(local.ca_file)) return error.InvalidCaPath;
        try client.ca_bundle.addCertsFromFilePathAbsolute(client.allocator, client.io, now, local.ca_file);
        client.now = now;
        break :blk try std.fmt.allocPrint(a, "127.0.0.1:{d}", .{local.port});
    } else try std.fmt.allocPrint(a, "sts.{s}.amazonaws.com{s}", .{ self.region, if (std.mem.startsWith(u8, self.region, "cn-")) @as([]const u8, ".cn") else "" });
    var body = Writer.fixed(try a.alloc(u8, 8192));
    if (opts.role_arn) |arn| {
        try body.writeAll("Action=AssumeRole&RoleArn=");
        try escape(&body, arn);
        try body.writeAll("&RoleSessionName=zig-orm");
    } else {
        if (c.session_token != null) return error.InvalidCredentials;
        try body.writeAll("Action=GetSessionToken");
    }
    if (opts.duration_seconds < 900 or opts.duration_seconds > 3600) return error.InvalidDuration;
    try body.print("&Version=2011-06-15&DurationSeconds={d}", .{opts.duration_seconds});
    const mime = "application/x-www-form-urlencoded; charset=utf-8";
    var lines = Writer.fixed(try a.alloc(u8, 65536));
    try lines.print("content-type:{s}\nhost:{s}\nx-amz-date:{s}\n", .{ mime, host, date });
    var headers: [4]std.http.Header = undefined;
    headers[0] = .{ .name = "Content-Type", .value = mime };
    headers[1] = .{ .name = "X-Amz-Date", .value = &date };
    if (c.session_token) |token| {
        try safePart(token, "+/=-_");
        try lines.print("x-amz-security-token:{s}\n", .{token});
        headers[3] = .{ .name = "X-Amz-Security-Token", .value = token };
    }
    const names: []const u8 = if (c.session_token == null) "content-type;host;x-amz-date" else "content-type;host;x-amz-date;x-amz-security-token";
    var payload: [32]u8 = undefined;
    Hash.hash(body.buffered(), &payload, .{});
    const canonical = try std.fmt.allocPrint(a, "POST\n/\n\n{s}\n{s}\n{x}", .{ lines.buffered(), names, payload });
    var digest: [32]u8 = undefined;
    Hash.hash(canonical, &digest, .{});
    const sig = try signatureFor(c, date, self.region, "sts", digest);
    headers[2] = .{ .name = "Authorization", .value = try std.fmt.allocPrint(a, "AWS4-HMAC-SHA256 Credential={s}/{s}/{s}/sts/aws4_request, SignedHeaders={s}, Signature={x}", .{ c.access_key, date[0..8], self.region, names, sig }) };
    const url = try std.fmt.allocPrint(a, "https://{s}/", .{host});
    const result = try requestBody(client, a, url, .POST, headers[0..if (c.session_token == null) @as(usize, 3) else 4], body.buffered());
    const values = try xml(result, "Credentials");
    return temporary(try xml(values, "AccessKeyId"), try xml(values, "SecretAccessKey"), try xml(values, "SessionToken"), try xml(values, "Expiration"), std.Io.Timestamp.now(client.io, .real).toSeconds());
}

test "IMDSv2 token, instance role, ECS task and redirect refusal" {
    const io = std.testing.io;
    const address = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
    var server = try address.listen(io, .{});
    defer server.deinit(io);
    const Fixture = struct {
        fn run(listener: *std.Io.net.Server) !void {
            const reply =
                \\{"AccessKeyId":"EXAMPLE","SecretAccessKey":"example","Token":"temporary","Expiration":"2099-01-01T00:00:00Z"}
            ;
            for ([_][]const u8{ "PUT /latest/api/token", "GET /latest/meta-data/iam/security-credentials/", "GET /latest/meta-data/iam/security-credentials/test", "GET /v2/credentials/example", "GET /v2/credentials/redirect" }, 0..) |path, i| {
                const stream = try listener.accept(std.testing.io);
                defer stream.close(std.testing.io);
                var rx: [4096]u8 = undefined;
                var tx: [1024]u8 = undefined;
                var input = stream.reader(std.testing.io, &rx);
                var output = stream.writer(std.testing.io, &tx);
                const r = &input.interface;
                const w = &output.interface;
                const line = (try r.takeDelimiter('\n')) orelse return error.EndOfStream;
                try std.testing.expect(std.mem.startsWith(u8, line, path) and line[path.len] == ' ');
                var authorized = false;
                while (true) {
                    const header = (try r.takeDelimiter('\n')) orelse return error.EndOfStream;
                    if (header.len == 1) break;
                    if (std.ascii.eqlIgnoreCase(header, "X-aws-ec2-metadata-token: example-token\r")) authorized = true;
                }
                try std.testing.expectEqual(i == 1 or i == 2, authorized);
                if (i == 4) {
                    try w.writeAll("HTTP/1.1 302 Found\r\nLocation: /invalid\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
                } else {
                    const body: []const u8 = switch (i) {
                        0 => "example-token",
                        1 => "test\n",
                        else => reply,
                    };
                    try w.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body });
                }
                try w.flush();
            }
        }
    };
    var worker = try io.concurrent(Fixture.run, .{&server});
    defer _ = worker.cancel(io) catch {};
    var client: std.http.Client = .{ .io = io, .allocator = std.testing.allocator };
    defer client.deinit();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}", .{server.socket.address.getPort()});
    const default_iam: Iam = .{ .region = "us-east-1" };
    const role = try default_iam.fetchNative(&client, a, try std.mem.concat(a, u8, &.{ base, "/latest/" }), base);
    try std.testing.expectEqualStrings("temporary", role.session_token.?);
    const task = try container(&client, a, base, "/v2/credentials/example");
    try std.testing.expectEqualStrings("EXAMPLE", task.access_key);
    try std.testing.expectError(error.InvalidCredentials, container(&client, a, base, "/v2/credentials/../bad"));
    try std.testing.expectError(error.TooManyHttpRedirects, container(&client, a, base, "/v2/credentials/redirect"));
    try worker.await(io);
}

test "native credentials reject expired, missing and malformed fields" {
    try std.testing.expectError(error.ExpiredCredentials, temporary("id", "secret", "token", "2001-01-01T00:00:00.000Z", 1767225600));
    try std.testing.expectError(error.InvalidCredentials, temporary("id", "secret", "", "2099-01-01T00:00:00Z", 1767225600));
    try std.testing.expectError(error.InvalidCredentials, xml("<SessionToken>a</SessionToken><SessionToken>b</SessionToken>", "SessionToken"));
    try std.testing.expectError(error.InvalidCredentials, safePart("bad\r\nheader", "+/="));
}

test "session info expires at the boundary and stale keys are rejected" {
    const info: SessionInfo = .{ .fingerprint = @splat(0), .expiration = "2026-01-01T00:00:00Z".* };
    try std.testing.expect(!try info.expired(1767225599));
    try std.testing.expect(try info.expired(1767225600));
    const aws: Iam = .{ .region = "us-east-1", .source = .{ .credentials = .{ .access_key = "EXAMPLE", .secret_key = "example", .expiration = &info.expiration } } };
    var buf: [1024]u8 = undefined;
    try std.testing.expectError(error.ExpiredCredentials, aws.sign("db.example.org", 5432, "app", 1767225600, &buf));
}

test "metadata allocation failures propagate and release temporary storage" {
    const Work = struct {
        fn parse(a: std.mem.Allocator) !void {
            var arena = std.heap.ArenaAllocator.init(a);
            defer arena.deinit();
            const raw =
                \\{"AccessKeyId":"EXAMPLE","SecretAccessKey":"test","Token":"a\u0062","Expiration":"2099-01-01T00:00:00Z"}
            ;
            const result = try metadata(arena.allocator(), raw, 1767225600);
            try std.testing.expectEqualStrings("ab", result.session_token.?);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Work.parse, .{});
}
