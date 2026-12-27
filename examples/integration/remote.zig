const std = @import("std");
const orm = @import("orm");
const Types = @import("types.zig");
pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    if (env.contains("ORM_DDL")) {
        // The native clients run no DDL, so the script creates this table.
        inline for (.{ orm.Dialect.postgres, orm.Dialect.mysql, orm.Dialect.mariadb }) |engine|
            if (std.mem.eql(u8, env.get("ORM_ENGINE") orelse return error.MissingOrmEngine, @tagName(engine)))
                return std.Io.File.stdout().writeStreamingAll(init.io, Types.Every.createTable(engine, .{}).sql ++ (if (engine == .postgres) "" else ";" ++ Types.Legacy.table));
        return error.InvalidEngine;
    }
    const ca_file = env.get("ORM_CA") orelse return error.MissingOrmCa;
    const cfg: orm.Native.Config = .{
        .io = init.io,
        .allocator = init.gpa,
        .host = "localhost",
        .address = "127.0.0.1",
        .port = try std.fmt.parseInt(u16, env.get("ORM_PORT") orelse return error.MissingOrmPort, 10),
        .user = "fixture",
        .database = "fixture",
        .password = env.get("ORM_PASSWORD") orelse return error.MissingOrmPassword,
        .ca_file = ca_file,
    };
    inline for (.{ orm.Dialect.postgres, orm.Dialect.mysql, orm.Dialect.mariadb }) |engine| {
        if (std.mem.eql(u8, env.get("ORM_ENGINE") orelse return error.MissingOrmEngine, @tagName(engine))) {
            if (env.contains("ORM_IAM_FIXTURE")) {
                var c = cfg;
                c.password = "";
                c.iam = .{ .region = "us-east-1", .source = .aws_cli };
                if (env.get("ORM_STS_PORT")) |port| {
                    c.iam.?.source = .{ .sts = .{
                        .bootstrap = .{ .access_key = "BOOTSTRAP", .secret_key = "example-secret" },
                        .emulator = .{ .port = try std.fmt.parseInt(u16, port, 10), .ca_file = ca_file },
                    } };
                }
                for (0..2) |i| {
                    if (i == 1 and c.iam.?.source == .sts) {
                        c.iam.?.source.sts.role_arn = "arn:aws:iam::123456789012:role/fixture";
                        c.iam.?.source.sts.bootstrap.session_token = "temporary/+=";
                    }
                    const db = try orm.Native.Client(engine).open(c);
                    db.close();
                }
                if (orm.Native.Client(engine).open(c)) |bad| {
                    bad.close();
                    return error.StaleCredentialsAccepted;
                } else |err| if (err != error.CredentialRefreshFailed) return err;
                return;
            }
            if (env.contains("ORM_MTLS")) return mutual(engine, cfg, env.get("ORM_CERT") orelse return error.MissingOrmCert, env.get("ORM_KEY") orelse return error.MissingOrmKey);
            return verify(engine, cfg, env.get("ORM_WRONG_CA") orelse return error.MissingOrmWrongCa, std.mem.eql(u8, env.get("ORM_TLS12") orelse "", "1"));
        }
    }
    return error.InvalidEngine;
}
fn verify(comptime d: orm.Dialect, c: orm.Native.Config, wrong_ca: []const u8, tls12: bool) !void {
    const Client = orm.Native.Client(d);
    const Users = orm.Model("native_items", struct { id: i64, name: []const u8 });
    const P = Users.select(d, &.{ .id, .name }, .id);
    const db = try Client.open(c);
    defer db.close();
    if (tls12) try std.testing.expect(db.link.tls.tls_version == .tls_1_2) else try std.testing.expect(db.link.tls.tls_version == .tls_1_3);
    var rows: [1]P.Row = undefined;
    var text: [128]u8 = undefined;
    for (0..2) |_| {
        var pending = try db.fetchAsync(P, .{42}, &rows, &text);
        const result = try pending.await(c.io);
        try std.testing.expectEqual(1, result.len);
        try std.testing.expectEqualStrings("hello", result[0].name);
    }
    if (d != .postgres) {
        const saved = db.link.read_statement.?;
        // A cache hit must still bind the new parameter and read a fresh result.
        try std.testing.expectEqual(0, (try db.fetchInto(P, .{-1}, &rows, &text)).len);
        try std.testing.expectEqual(saved.id, db.link.read_statement.?.id);
        const Id = Users.select(d, &.{.id}, .id);
        var ids: [1]Id.Row = undefined;
        try std.testing.expectEqual(42, (try db.fetchInto(Id, .{42}, &ids, &.{}))[0].id);
        try std.testing.expectEqualStrings(Id.sql, db.link.read_statement.?.sql);
        try db.resetSession(c);
        try std.testing.expect(db.link.read_statement == null);
        try std.testing.expectEqual(42, (try db.fetchInto(Id, .{42}, &ids, &.{}))[0].id);
        try std.testing.expectEqualStrings("hello", (try db.fetchInto(P, .{42}, &rows, &text))[0].name);
    }
    if (d == .postgres) try Types.verifyInto(db, d) else try mysqlTypes(d, c);
    // Once a result cannot be fully consumed, the next call must not read
    // the tail of the old response as a new result.
    try std.testing.expectError(error.TextBufferTooSmall, db.fetchInto(P, .{42}, &rows, text[0..1]));
    try std.testing.expect(!db.healthy());
    try std.testing.expectError(error.ConnectionLost, db.fetchInto(P, .{42}, &rows, &text));
    try exercise(d, c);
    try timeoutProbe(d, c);
    inline for (.{ "host", "password", "ca_file" }) |field| {
        var bad = c;
        @field(bad, field) = if (comptime std.mem.eql(u8, field, "ca_file")) wrong_ca else "invalid.example";
        if (Client.open(bad)) |unexpected| {
            unexpected.close();
            return error.UnexpectedLogin;
        } else |err| {
            const expected: anyerror = if (comptime std.mem.eql(u8, field, "host")) error.CertificateHostMismatch else if (comptime std.mem.eql(u8, field, "ca_file")) error.TlsCertificateNotVerified else error.ServerError;
            if (err != expected) return err;
            std.debug.print("rejected " ++ field ++ " {s}\n", .{@errorName(err)});
        }
    }
}

/// Time zones, unsigned columns and wide decimals of the MySQL family.
fn mysqlTypes(comptime d: orm.Dialect, c: orm.Native.Config) !void {
    const t = std.testing;
    const Client = orm.Native.Client(d);
    const L = Types.Legacy;
    const Add = L.Model.insert(d);
    const Get = L.Model.select(d, std.enums.values(L.Model.Field), .id);
    {
        const local = try Client.open(c);
        defer local.close();
        var rows: [1]Get.Row = undefined;
        try t.expectError(error.UtcSessionRequired, local.run(Add, L.values(d)));
        try t.expectError(error.UtcSessionRequired, local.fetchInto(Get, .{1}, &rows, &.{}));
        try t.expectError(error.UtcSessionRequired, local.fetchAsync(Get, .{1}, &rows, &.{}));
        // Nothing was sent, so the session stays usable and no row exists.
        try t.expect(local.healthy());
        const Id = L.Model.select(d, &.{.id}, .id);
        var ids: [1]Id.Row = undefined;
        try t.expectEqual(0, (try local.fetchInto(Id, .{1}, &ids, &.{})).len);
    }
    var utc = c;
    utc.utc = true;
    const db = try Client.open(utc);
    defer db.close();
    try Types.verifyInto(db, d);
    try t.expectEqual(1, try db.run(Add, L.values(d)));
    var rows: [1]Get.Row = undefined;
    try t.expectEqualDeep(L.values(d)[1], (try db.fetchInto(Get, .{1}, &rows, &.{}))[0].at);
    try t.expectEqual(L.values(d)[2], rows[0].local_at);
    try t.expectEqual(4294967295, rows[0].small);
    {
        // Another session in +09:00 must see the same instant in both columns.
        const other = try Client.open(c);
        defer other.close();
        try orm.Native.MySql.control(other.link, "SET time_zone = '+09:00'", false);
        const P = L.Epochs(d);
        var got: [1]P.Row = undefined;
        const row = (try other.fetchInto(P, .{}, &got, &.{}))[0];
        try t.expectEqual(L.at.unix_micros, row.a);
        try t.expectEqual(L.at.unix_micros, row.b);
    }
    {
        const P = L.Wide.select(d, &.{.id}, .amount);
        const Put = L.Wide.insert(d);
        for ([_]i128{ 90071992547409930, 90071992547409931 }, 1..) |n, id| _ = try db.run(Put, .{ @as(i64, @intCast(id)), .{ .unscaled = n } });
        var ids: [2]P.Row = undefined;
        const found = try db.fetchInto(P, .{.{ .unscaled = 90071992547409931 }}, &ids, &.{});
        try t.expectEqual(1, found.len);
        try t.expectEqual(2, found[0].id);
    }
    const Zone = struct {
        fn change(lease: Client, _: void) !void {
            try orm.Native.MySql.control(lease.link, "SET time_zone = '+09:00'", false);
        }
        fn check(lease: Client, _: void) !void {
            const P = L.TimeZone(d);
            var got: [1]P.Row = undefined;
            var text: [16]u8 = undefined;
            try t.expectEqualStrings("+00:00", (try lease.fetchInto(P, .{}, &got, &text))[0].zone);
        }
    };
    var pool = try orm.Pool(Client, 1).initManaged(c.io, utc, 1000);
    defer pool.deinit();
    try pool.withConnection({}, Zone.change);
    try pool.withConnection({}, Zone.check);
    try t.expectEqual(0, pool.stats().reconnects);
    // Last, because a conversion error leaves the result unread.
    var ids: [1]L.Huge(d).Row = undefined;
    try t.expectError(error.IntegerOutOfRange, db.fetchInto(L.Huge(d), .{}, &ids, &.{}));
}

fn exercise(comptime d: orm.Dialect, c: orm.Native.Config) !void {
    const Client = orm.Native.Client(d);
    const M = orm.Model("native_items", struct { id: i64, name: []const u8 });
    const Get = M.select(d, &.{ .id, .name }, .id);
    const Work = struct {
        const Set = struct {
            pub const dialect = d;
            pub const sql = if (d == .postgres) "SELECT set_config('application_name', 'pool_private', false)::text" else "SELECT CAST(@orm_probe := 'pool_private' AS CHAR)";
            pub const Args = @Tuple(&.{});
            pub const Row = struct { value: []const u8 };
        };
        const Check = struct {
            pub const dialect = d;
            pub const sql = if (d == .postgres) "SELECT current_setting('application_name')::text" else "SELECT CAST(COALESCE(@orm_probe,'') AS CHAR)";
            pub const Args = Set.Args;
            pub const Row = Set.Row;
        };
        fn expect(db: Client, id: i64, want: ?[]const u8) !void {
            var rows: [1]Get.Row = undefined;
            var bytes: [128]u8 = undefined;
            const result = try db.fetchInto(Get, .{id}, &rows, &bytes);
            if (want) |name| {
                try std.testing.expectEqual(1, result.len);
                try std.testing.expectEqualStrings(name, result[0].name);
            } else try std.testing.expectEqual(0, result.len);
        }
        fn noop(_: Client, _: void) !void {}
        fn held(db: Client, pool: *orm.Pool(Client, 2)) !void {
            try std.testing.expectError(error.Timeout, pool.withConnection({}, noop));
            try std.testing.expectEqual(1, pool.stats().active);
            try expect(db, 42, "hello");
        }
        fn changes(db: Client, rollback: bool) !void {
            try std.testing.expectError(error.NestedTransaction, db.transaction({}, noop));
            try std.testing.expectEqual(1, try db.run(M.insert(d), .{ 43, "Zig's 한글" }));
            try expect(db, 43, "Zig's 한글");
            try std.testing.expectEqual(1, try db.run(M.update(d, .name, .id), .{ "updated", 43 }));
            if (rollback) return error.Stop;
        }
        fn dirty(db: Client, _: void) !void {
            var rows: [1]Set.Row = undefined;
            var bytes: [128]u8 = undefined;
            const result = try db.fetchInto(Set, .{}, &rows, &bytes);
            try std.testing.expectEqualStrings("pool_private", result[0].value);
        }
        fn clean(db: Client, _: void) !void {
            var rows: [1]Set.Row = undefined;
            var bytes: [128]u8 = undefined;
            const result = try db.fetchInto(Check, .{}, &rows, &bytes);
            try std.testing.expect(!std.mem.eql(u8, "pool_private", result[0].value));
            try expect(db, 43, "updated");
        }
        fn conflict(db: Client, _: void) !void {
            _ = try db.run(M.insert(d), .{ 44, "must roll back" });
            _ = try db.run(M.insert(d), .{ 42, "duplicate" });
        }
        fn fail(db: Client, _: void) !void {
            try db.transaction({}, conflict);
        }
        fn verifyRecovery(db: Client, _: void) !void {
            try expect(db, 44, null);
            try std.testing.expectEqual(1, try db.run(M.delete(d, .id), .{43}));
            try std.testing.expectEqual(0, try db.run(M.delete(d, .id), .{43}));
        }
    };
    const db = try Client.open(c);
    defer db.close();
    try std.testing.expectError(error.Stop, db.transaction(true, Work.changes));
    try Work.expect(db, 43, null);
    try db.transaction(false, Work.changes);
    var pool = try orm.Pool(Client, 2).initElastic(c.io, c, .{ .max = 1, .wait_ms = 25 });
    defer pool.deinit();
    try pool.withConnection(&pool, Work.held);
    try std.testing.expectEqual(1, pool.stats().rejected);
    try std.testing.expectEqual(0, pool.stats().waiting);
    try pool.withConnection({}, Work.dirty);
    try pool.withConnection({}, Work.clean);
    try std.testing.expectEqual(0, pool.stats().reconnects);
    try std.testing.expectError(error.ServerError, pool.withConnection({}, Work.fail));
    try pool.withConnection({}, Work.verifyRecovery);
    try std.testing.expectEqual(1, pool.stats().reconnects);
    try Work.expect(db, 43, null);
    try std.testing.expectEqual(0, pool.stats().active);
}

fn timeoutProbe(comptime d: orm.Dialect, c: orm.Native.Config) !void {
    const Client = orm.Native.Client(d);
    const Slow = struct {
        pub const dialect = d;
        pub const sql = if (d == .postgres) "SELECT 1::bigint FROM pg_sleep(3)" else "SELECT CAST(SLEEP(3) AS SIGNED)";
        pub const Row = struct { v: i64 };
        pub const Args = @Tuple(&.{});
    };
    const Work = struct {
        fn slow(db: Client, _: void) !void {
            var rows: [1]Slow.Row = undefined;
            var pending = try db.fetchAsync(Slow, .{}, &rows, &.{});
            _ = try pending.await(db.link.io);
        }
        fn write(db: Client, attempts: *usize) !void {
            const W = struct {
                pub const dialect = d;
                pub const sql = if (d == .postgres) "UPDATE native_items SET name='hello' WHERE id=42 AND (SELECT true FROM pg_sleep(2))" else "UPDATE native_items SET name='hello' WHERE id=42 AND SLEEP(2)=0";
                pub const Row = void;
                pub const Args = @Tuple(&.{});
            };
            attempts.* += 1;
            _ = try db.run(W, .{});
        }
        fn fast(db: Client, _: void) !void {
            const Items = orm.Model("native_items", struct { id: i64, name: []const u8 });
            const Select = Items.select(d, &.{.id}, .id);
            var rows: [1]Select.Row = undefined;
            const result = try db.fetchInto(Select, .{42}, &rows, &.{});
            try std.testing.expectEqual(1, result.len);
        }
    };
    var config = c;
    config.query_timeout_ms = 400;
    var pool = try orm.Pool(Client, 1).initManaged(c.io, config, 1000);
    defer pool.deinit();
    const start = std.Io.Timestamp.now(c.io, .awake);
    try std.testing.expectError(error.QueryTimeout, pool.withConnection({}, Work.slow));
    const elapsed = start.durationTo(std.Io.Timestamp.now(c.io, .awake)).toMilliseconds();
    try std.testing.expect(elapsed >= 350 and elapsed < 2500);
    try pool.withConnection({}, Work.fast);
    try std.testing.expectEqual(1, pool.stats().reconnects);
    var attempts: usize = 0;
    try std.testing.expectError(error.QueryTimeout, pool.withConnection(&attempts, Work.write));
    try pool.withConnection({}, Work.fast);
    try std.testing.expectEqual(1, attempts);
    try std.testing.expectEqual(2, pool.stats().reconnects);
    {
        var lease = try pool.acquire();
        defer lease.release();
        var rows: [1]Slow.Row = undefined;
        var task = try lease.db.fetchAsync(Slow, .{}, &rows, &.{});
        // Cancellation can race completion. Both outcomes must release the gate.
        _ = task.cancel(c.io) catch {};
        if (!lease.db.link.gate.tryLock()) return error.PendingAfterCancel;
        lease.db.link.gate.unlock(c.io);
    }
    try pool.withConnection({}, Work.fast);
    std.debug.print("timeout {d}ms, replacement query passed\n", .{elapsed});
}

fn mutual(comptime d: orm.Dialect, c: orm.Native.Config, cert_path: []const u8, key_path: []const u8) !void {
    const Client = orm.Native.Client(d);
    const dir = std.Io.Dir.cwd();
    const cert = try dir.readFileAlloc(c.io, cert_path, c.allocator, .limited(16384));
    defer c.allocator.free(cert);
    const key = try dir.readFileAlloc(c.io, key_path, c.allocator, .limited(8192));
    defer c.allocator.free(key);
    defer std.crypto.secureZero(u8, key);
    var cfg = c;
    var storage: orm.Native.ClientIdentity.PemStorage = .{ .scratch_allocator = c.allocator };
    defer storage.deinit();
    const pem = std.mem.startsWith(u8, cert, "-----");
    cfg.identity = if (std.mem.startsWith(u8, key, "-----BEGIN ENCRYPTED PRIVATE KEY") or std.mem.find(u8, key, "Proc-Type: 4,ENCRYPTED") != null) enc: {
        try std.testing.expectError(error.InvalidClientKey, orm.Native.ClientIdentity.fromEncryptedPem(&storage, cert, key, "wrong"));
        try std.testing.expect(std.mem.allEqual(u8, &storage.secret, 0));
        break :enc try orm.Native.ClientIdentity.fromEncryptedPem(&storage, cert, key, "fixture");
    } else if (pem) try orm.Native.ClientIdentity.fromPem(&storage, cert, key) else try orm.Native.ClientIdentity.fromSec1(&.{cert}, key);
    if (d == .postgres) cfg.password = "";
    const db = try Client.open(cfg);
    defer db.close();
    try std.testing.expect(db.healthy());
    if (pem) {
        if (cfg.identity.?.rsa != null) {
            const exponent = cfg.identity.?.rsa.?.d;
            const index = @intFromPtr(exponent.ptr) - @intFromPtr(&storage.secret);
            storage.secret[index + exponent.len - 1] ^= 1;
            if (Client.open(cfg)) |bad| {
                bad.close();
                return error.WrongKeyAccepted;
            } else |err| if (err != error.TlsIllegalParameter) return err;
        }
        std.debug.print("PEM {s} accepted\n", .{key_path});
        return;
    }
    try exercise(d, cfg);
    if (Client.open(c)) |bad| {
        bad.close();
        return error.MissingCertificateAccepted;
    } else |_| {}
    key[38] ^= 1;
    if (Client.open(cfg)) |bad| {
        bad.close();
        return error.WrongKeyAccepted;
    } else |_| {}
    std.debug.print("mTLS accepted, missing certificate and wrong key rejected\n", .{});
}
