const std = @import("std");
const orm = @import("orm");
pub fn main(init: std.process.Init) !void {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    const User = orm.Model("users", struct { id: i64, name: []const u8 });
    try db.exec("CREATE TABLE users(id INTEGER,name TEXT); INSERT INTO users VALUES(1,'Ada')");
    var one = try db.fetchOne(init.gpa, User.select(.sqlite, &.{ .id, .name }, .id), .{1});
    defer one.deinit();
    std.debug.print("sqlite 1 {d}\n", .{one.arena.queryCapacity()});
    const pq = try orm.Postgres.open("hostaddr=127.0.0.1 user=postgres dbname=postgres");
    defer pq.close();
    const P = struct {
        pub const dialect = orm.Dialect.postgres;
        pub const Args = @Tuple(&.{});
        pub const Row = struct { id: i64, name: []const u8 };
        pub const sql: [:0]const u8 = "SELECT n::bigint AS id,'Ada'::text AS name FROM generate_series(1,10000) AS n";
    };
    var all = try pq.fetchAll(init.gpa, P, .{});
    defer all.deinit();
    try std.testing.expectEqual(10000, all.rows.len);
    try std.testing.expectEqualStrings("Ada", all.rows[9999].name);
    std.debug.print("pg 10000 {d}\n", .{all.arena.queryCapacity()});
}
