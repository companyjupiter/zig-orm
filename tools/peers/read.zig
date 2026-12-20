const std = @import("std");
const orm = @import("orm");
const pg = @import("pg");
const sqlite = @import("sqlite");
const Mode = enum { pg_zig, zig_sqlite, orm_pg, orm_sqlite };
fn measure(init: std.process.Init, comptime mode: Mode, db: anytype) !void {
    const postgres = mode == .pg_zig or mode == .orm_pg;
    const Plan = struct {
        pub const sql: [:0]const u8 = if (postgres) "SELECT $1::bigint AS id" else "SELECT ? AS id";
        pub const dialect: orm.Dialect = if (postgres) .postgres else .sqlite;
        pub const Args = @Tuple(&.{i64});
        pub const Row = struct { id: i64 };
    };
    var ns: [10000]i64 = undefined;
    for (0..ns.len + 500) |i| {
        const start = std.Io.Timestamp.now(init.io, .awake);
        const n: i64 = @intCast(i);
        const value = switch (mode) {
            .pg_zig => blk: {
                const rows = try db.query(Plan.sql, .{n});
                defer rows.deinit();
                const row = try rows.next() orelse return error.Empty;
                const value = try row.get(i64, 0);
                if (try rows.next() != null) return error.Extra;
                break :blk value;
            },
            .zig_sqlite => try db.one(i64, Plan.sql, .{}, .{n}) orelse return error.Empty,
            else => blk: {
                var rows = try db.query(Plan, .{n});
                defer rows.close();
                const row = try rows.next() orelse return error.Empty;
                if (try rows.next() != null) return error.Extra;
                break :blk row.id;
            },
        };
        if (value != n) return error.Mismatch;
        if (i >= 500) ns[i - 500] = @intCast(start.durationTo(std.Io.Timestamp.now(init.io, .awake)).toNanoseconds());
    }
    std.mem.sort(i64, &ns, {}, std.sort.asc(i64));
    std.debug.print("{s} {d} {d}\n", .{ @tagName(mode), ns[4999], ns[9899] });
}
pub fn main(init: std.process.Init) !void {
    var db = try sqlite.Db.init(.{});
    defer db.deinit();
    const mem = try orm.Db.open(":memory:");
    defer mem.close();
    const password = init.environ_map.get("PGPASSWORD") orelse return error.MissingPassword;
    const port = try std.fmt.parseInt(u16, init.environ_map.get("PGPORT") orelse return error.MissingPort, 10);
    var conn = try pg.Conn.openAndAuth(init.io, init.gpa, .{ .host = "127.0.0.1", .port = port }, .{ .password = password, .username = "postgres", .database = "postgres" });
    defer conn.deinit();
    const pq = try orm.Postgres.open("hostaddr=127.0.0.1 user=postgres dbname=postgres");
    defer pq.close();
    for (0..6) |i| {
        if (i % 2 == 0) {
            try measure(init, .pg_zig, &conn);
            try measure(init, .orm_pg, pq);
            try measure(init, .zig_sqlite, &db);
            try measure(init, .orm_sqlite, mem);
        } else {
            try measure(init, .orm_sqlite, mem);
            try measure(init, .zig_sqlite, &db);
            try measure(init, .orm_pg, pq);
            try measure(init, .pg_zig, &conn);
        }
    }
}
