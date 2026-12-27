//! Per-physical-connection IAM authentication using the same Pure Zig signer as the native clients.
const std = @import("std");
const orm = @import("root.zig");
pub const Config = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    region: []const u8,
    source: orm.Native.Iam.Source = .automatic,
    host: [:0]const u8,
    port: u16,
    user: [:0]const u8,
    database: [:0]const u8,
    ca: [:0]const u8,
    /// Set MySQL sessions to UTC. Timestamp fields require it there.
    utc: bool = false,

    pub fn token(self: Config) ![:0]u8 {
        if (self.port == 0) return error.InvalidConfig;
        for ([_][]const u8{ self.region, self.host, self.user, self.database, self.ca }) |v|
            if (v.len == 0 or v[0] == '-' or std.mem.findScalar(u8, v, 0) != null) return error.InvalidConfig;
        const iam: orm.Native.Iam = .{ .region = self.region, .source = self.source };
        const buf = try self.allocator.alloc(u8, 65535);
        defer self.allocator.free(buf);
        defer std.crypto.secureZero(u8, buf);
        const raw = try iam.signConnection(self.io, self.allocator, self.host, self.port, self.user, buf);
        return self.allocator.dupeSentinel(u8, raw, 0);
    }
};

/// A pool driver. Use connection.db inside withConnection.
pub fn Iam(comptime Driver: type) type {
    if (Driver != orm.Postgres and Driver != orm.MySql) @compileError("IAM supports Postgres and MySql");
    return struct {
        const Self = @This();
        pub const PoolConfig = Config;
        db: Driver,
        fn mysqlConfig(c: Config, password: [:0]const u8) orm.MySql.Config {
            return .{ .host = c.host, .port = c.port, .user = c.user, .database = c.database, .password = password, .tls_ca = c.ca, .utc = c.utc };
        }
        pub fn open(c: Config) !Self {
            const password = try c.token();
            defer c.allocator.free(password);
            defer std.crypto.secureZero(u8, password);
            var port: [6]u8 = undefined;
            return .{ .db = if (Driver == orm.Postgres)
                try Driver.openVerified(c.host, try std.fmt.bufPrintSentinel(&port, "{d}", .{c.port}, 0), c.user, c.database, c.ca, password)
            else
                try Driver.open(mysqlConfig(c, password)) };
        }
        pub fn healthy(self: Self) bool {
            return self.db.healthy();
        }
        pub fn close(self: Self) void {
            self.db.close();
        }
        pub fn resetSession(self: Self, c: Config) !void {
            try self.db.resetSession(if (Driver == orm.Postgres) "" else mysqlConfig(c, ""));
        }
    };
}

test "reject empty CA before resolving IAM credentials" {
    const c: Config = .{ .io = std.testing.io, .allocator = std.testing.allocator, .host = "db", .port = 5432, .region = "us-east-1", .database = "db", .user = "user", .ca = "" };
    try std.testing.expectError(error.InvalidConfig, c.token());
}

test "RDS adapter uses native signer with a sentinel and explicit credentials" {
    var cfg: Config = .{ .io = std.testing.io, .allocator = std.testing.allocator, .region = "us-east-1", .host = "db.example.org", .port = 5432, .user = "app", .database = "db", .ca = "/test.pem" };
    try std.testing.expect(cfg.source == .automatic);
    cfg.source = .{ .credentials = .{ .access_key = "EXAMPLE", .secret_key = "test" } };
    const signed = try cfg.token();
    defer cfg.allocator.free(signed);
    try std.testing.expect(std.mem.startsWith(u8, signed, "db.example.org:5432/?Action=connect&DBUser=app&"));
    try std.testing.expectEqual(0, signed[signed.len]);
}

test "RDS adapter passes the UTC session setting to MySQL" {
    var cfg: Config = .{ .io = std.testing.io, .allocator = std.testing.allocator, .region = "us-east-1", .host = "db", .port = 3306, .user = "app", .database = "db", .ca = "/test.pem" };
    try std.testing.expect(!Iam(orm.MySql).mysqlConfig(cfg, "").utc);
    cfg.utc = true;
    try std.testing.expect(Iam(orm.MySql).mysqlConfig(cfg, "").utc);
}
