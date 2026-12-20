// Local AWS Emulator only. Use its generated access keys via the environment.
const std = @import("std");
const orm = @import("orm");
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 3) return error.ExpectedEngineAndPort;
    const env = init.environ_map;
    const ca_file = env.get("AWS_CA_BUNDLE") orelse return error.MissingAwsCaBundle;
    const cfg: orm.Native.Config = .{
        .io = init.io,
        .allocator = init.gpa,
        .host = "localhost",
        .address = "127.0.0.1",
        .port = try std.fmt.parseInt(u16, args[2], 10),
        .user = "ormadmin",
        .database = "ormdb",
        .ca_file = ca_file,
        .password = "OrmLocalPass432",
    };
    const dir = std.Io.Dir.cwd();
    const cert = try dir.readFileAlloc(init.io, env.get("ORM_CLIENT_CERT") orelse return error.MissingOrmClientCert, init.gpa, .limited(16384));
    defer init.gpa.free(cert);
    const key = try dir.readFileAlloc(init.io, env.get("ORM_CLIENT_KEY") orelse return error.MissingOrmClientKey, init.gpa, .limited(8192));
    defer init.gpa.free(key);
    defer std.crypto.secureZero(u8, key);
    var storage: orm.Native.ClientIdentity.PemStorage = .{ .scratch_allocator = init.gpa };
    defer storage.deinit();
    const identity = try orm.Native.ClientIdentity.fromEncryptedPem(&storage, cert, key, "fixture");
    const iam: orm.Native.Iam = .{ .region = "us-east-1", .source = .{ .sts = .{
        .bootstrap = try orm.Native.Iam.Credentials.fromEnv(env),
        .emulator = .{ .port = try std.fmt.parseInt(u16, env.get("ORM_STS_PORT") orelse "19297", 10), .ca_file = ca_file },
    } } };
    if (args.len > 3 and std.mem.eql(u8, args[3], "expiry")) {
        var test_iam = iam;
        if (args.len > 4 and std.mem.eql(u8, args[4], "role")) test_iam.source.sts.role_arn = env.get("ORM_ROLE_ARN") orelse return error.MissingOrmRoleArn;
        if (std.mem.eql(u8, args[1], "postgresql")) return expiry(.postgres, cfg, test_iam);
        return expiry(.mysql, cfg, test_iam);
    }
    if (std.mem.eql(u8, args[1], "postgresql")) return verify(.postgres, cfg, identity, iam, env.get("ORM_ROLE_ARN") orelse return error.MissingOrmRoleArn);
    return verify(.mysql, cfg, identity, iam, env.get("ORM_ROLE_ARN") orelse return error.MissingOrmRoleArn);
}
fn verify(comptime d: orm.Dialect, cfg: orm.Native.Config, identity: orm.Native.ClientIdentity, iam: orm.Native.Iam, role: []const u8) !void {
    const Client = orm.Native.Client(d);
    const control = try Client.open(cfg);
    control.close();
    var mutual = cfg;
    mutual.identity = identity;
    if (Client.open(mutual)) |unexpected| {
        unexpected.close();
        return error.MissingCertificateRequestAccepted;
    } else |err| if (err != error.TlsUnexpectedMessage) return err;
    std.debug.print("No CertificateRequest, mTLS failed closed\n", .{});
    var c = cfg;
    c.user = "iamuser";
    c.host = "127.0.0.1";
    c.query_timeout_ms = 1000;
    c.password = "";
    c.iam = iam;
    var first: [65535]u8 = undefined;
    defer std.crypto.secureZero(u8, &first);
    var second: [65535]u8 = undefined;
    defer std.crypto.secureZero(u8, &second);
    const a = try iam.signConnection(c.io, c.allocator, c.host, c.port, c.user, &first);
    const b = try iam.signConnection(c.io, c.allocator, c.host, c.port, c.user, &second);
    if (std.mem.eql(u8, try sessionId(a), try sessionId(b))) return error.CredentialsNotRotated;
    std.debug.print("Native STS rotation verified\n", .{});
    var wrong = c;
    wrong.iam.?.region = "us-west-2";
    if (Client.open(wrong)) |unexpected| {
        unexpected.close();
        return error.UnexpectedLogin;
    } else |err| if (err != error.ServerError) return err;
    for (0..2) |i| {
        if (i == 1) c.iam.?.source.sts.role_arn = role;
        const db = try Client.open(c);
        defer db.close();
        if (!db.healthy()) return error.PingFailed;
    }
    std.debug.print("{s} IAM login accepted\n", .{@tagName(d)});
}

fn sessionId(token: []const u8) ![]const u8 {
    const prefix = "X-Amz-Credential=";
    const start = std.mem.find(u8, token, prefix) orelse return error.MissingCredentials;
    const tail = token[start + prefix.len ..];
    const end = std.mem.find(u8, tail, "%2F") orelse return error.MissingCredentials;
    if (end == 0 or std.mem.find(u8, tail, "X-Amz-Security-Token=") == null) return error.MissingCredentials;
    return tail[0..end];
}

fn expiry(comptime d: orm.Dialect, cfg: orm.Native.Config, iam: orm.Native.Iam) !void {
    const Client = orm.Native.Client(d);
    var c = cfg;
    c.user = "iamuser";
    c.host = "127.0.0.1";
    c.password = "";
    c.query_timeout_ms = 3000;
    c.iam = iam;
    c.iam.?.source.sts.duration_seconds = 900;
    const start = std.Io.Timestamp.now(c.io, .real).toSeconds();
    const mode: []const u8 = if (iam.source.sts.role_arn != null) "AssumeRole" else "GetSessionToken";
    var probes: usize = 0;
    const before = blk: {
        const db = try Client.open(c);
        defer db.close();
        const info = db.iam_session orelse return error.MissingCredentials;
        std.debug.print("{s} {s} start {d}, expires {s}\n", .{ @tagName(d), mode, start, info.expiration });
        if (try info.expired(start + 895) or !try info.expired(start + 930)) return error.InvalidExpiration;
        while (!try info.expired(std.Io.Timestamp.now(c.io, .real).toSeconds())) {
            if (!db.healthy()) return error.PingFailed;
            probes += 1;
            try std.Io.sleep(c.io, .fromSeconds(15), .awake);
        }
        try std.Io.sleep(c.io, .fromSeconds(3), .awake);
        break :blk info;
    };
    const now = std.Io.Timestamp.now(c.io, .real).toSeconds();
    const db = try Client.open(c);
    defer db.close();
    const after = db.iam_session orelse return error.MissingCredentials;
    if (!try before.expired(now) or try after.expired(now) or std.mem.eql(u8, &before.fingerprint, &after.fingerprint)) return error.CredentialsNotRotated;
    if (!db.healthy()) return error.PingFailed;
    std.debug.print("{s} {s} expiry passed after {d}s, {d} checks, new expiration {s}\n", .{ @tagName(d), mode, now - start, probes, after.expiration });
}
