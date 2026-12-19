const std = @import("std");
const orm = @import("orm");
pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    const cfg: orm.Native.Config = .{
        .io = init.io,
        .allocator = init.gpa,
        .host = "localhost",
        .address = "127.0.0.1",
        .port = try std.fmt.parseInt(u16, env.get("ORM_PORT").?, 10),
        .user = "fixture",
        .database = "fixture",
        .password = env.get("ORM_PASSWORD").?,
        .ca_file = env.get("ORM_CA").?,
    };
    inline for (.{ orm.Dialect.postgres, orm.Dialect.mysql, orm.Dialect.mariadb }) |engine| {
        if (std.mem.eql(u8, env.get("ORM_ENGINE").?, @tagName(engine))) return verify(engine, cfg, env.get("ORM_WRONG_CA").?, env.contains("ORM_TLS12"));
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
