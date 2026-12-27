const std = @import("std");
const orm = @import("orm");
pub fn main(init: std.process.Init) !void {
    const db = orm.Native.Postgres{ .io = init.io, .path = "/var/run/postgresql/.s.PGSQL.5432", .user = "postgres", .database = "postgres" };
    if (init.environ_map.get("SOCKET")) |path| {
        const local = orm.Native.MySql{ .io = init.io, .path = path, .user = "native_reader", .database = "ormdb" };
        try utcSession(local);
        return verify(local, .mysql, init.io);
    }
    try verify(db, .postgres, init.io);
}
fn utcSession(local: orm.Native.MySql) !void {
    const Now = struct {
        pub const dialect = orm.Dialect.mysql;
        pub const Args = @Tuple(&.{});
        pub const Row = struct { at: orm.Timestamp, zone: []const u8 };
        pub const sql = "SELECT CAST('2000-02-29 01:01:01.000002' AS DATETIME(6)), CAST(@@session.time_zone AS CHAR)";
    };
    var rows: [1]Now.Row = undefined;
    var text: [16]u8 = undefined;
    try std.testing.expectError(error.UtcSessionRequired, local.fetchInto(Now, .{}, &rows, &text));
    var db = local;
    db.utc = true;
    const row = (try db.fetchInto(Now, .{}, &rows, &text))[0];
    try std.testing.expectEqual(951_786_061_000_002, row.at.unix_micros);
    try std.testing.expectEqualStrings("+00:00", row.zone);
}
fn verify(db: anytype, comptime dialect: orm.Dialect, io: std.Io) !void {
    const Model = orm.Model("native_items", struct { id: i64, name: []const u8, available: bool, score: ?f64 });
    const P = Model.select(dialect, &.{ .id, .name, .available, .score }, .id);
    var rows: [1]P.Row = undefined;
    var bytes: [64]u8 = undefined;
    var future = try db.fetchAsync(P, .{42}, &rows, &bytes);
    const result = try future.await(io);
    try std.testing.expectEqual(1, result.len);
    try std.testing.expect(result[0].id == 42 and result[0].available and result[0].score == null);
    try std.testing.expectEqualStrings("Zig's 데이터", result[0].name);
    try std.testing.expectError(error.TextBufferTooSmall, db.fetchInto(P, .{42}, &rows, bytes[0..1]));
    try std.testing.expectEqual(0, (try db.fetchInto(P, .{9}, &rows, &bytes)).len);
}
