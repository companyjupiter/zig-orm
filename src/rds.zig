//! Per-physical-connection IAM authentication via the installed AWS CLI.
const std = @import("std");
const orm = @import("root.zig");
pub const Config = struct {
    io: std.Io,
    allocator: std.mem.Allocator,
    region: []const u8,
    host: [:0]const u8,
    port: u16,
    user: [:0]const u8,
    database: [:0]const u8,
    ca: [:0]const u8,

    pub fn token(self: Config) ![:0]u8 {
        if (self.port == 0) return error.InvalidConfig;
        for ([_][]const u8{ self.region, self.host, self.user, self.database, self.ca }) |v|
            if (v.len == 0 or v[0] == '-' or std.mem.findScalar(u8, v, 0) != null) return error.InvalidConfig;
        var buf: [5]u8 = undefined;
        const port = try std.fmt.bufPrint(&buf, "{d}", .{self.port});
        const a = self.allocator;
        const r = try std.process.run(a, self.io, .{
            .argv = &.{ "aws", "rds", "generate-db-auth-token", "--hostname", self.host, "--port", port, "--username", self.user, "--region", self.region, "--no-cli-pager" },
            .stdout_limit = .limited(65536),
            .stderr_limit = .limited(65536),
        });
        defer a.free(r.stdout);
        defer a.free(r.stderr);
        defer std.crypto.secureZero(u8, r.stdout);
        if (r.term != .exited or r.term.exited != 0) return error.TokenFailed;
        const raw = std.mem.trimEnd(u8, r.stdout, "\r\n");
        if (raw.len == 0 or std.mem.findAny(u8, raw, "\x00\n\r") != null) return error.TokenFailed;
        return a.dupeSentinel(u8, raw, 0);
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
            return .{ .host = c.host, .port = c.port, .user = c.user, .database = c.database, .password = password, .tls_ca = c.ca };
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

test "reject empty CA before starting AWS CLI" {
    const c: Config = .{ .io = std.testing.io, .allocator = std.testing.allocator, .host = "db", .port = 5432, .region = "us-east-1", .database = "db", .user = "user", .ca = "" };
    try std.testing.expectError(error.InvalidConfig, c.token());
}
