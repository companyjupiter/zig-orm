const std = @import("std");
const orm = @import("orm");

extern fn PQsocket(*anyopaque) c_int;
extern fn mysql_get_socket(*anyopaque) c_int;
extern fn shutdown(c_int, c_int) c_int;

pub fn disconnect(db: anytype) !void {
    const fd = if (@TypeOf(db) == orm.Postgres) PQsocket(db.handle) else mysql_get_socket(db.handle);
    if (fd < 0 or shutdown(fd, 2) != 0) return error.DisconnectFailed;
    return error.InterruptedWork;
}

/// Disconnect only our leased client socket. The next checkout must replace it.
pub fn recovery(comptime Driver: type, config: Driver.PoolConfig) !void {
    const Work = struct {
        fn leak(db: Driver, _: void) !void {
            if (Driver == orm.Postgres) {
                const Begin = struct {
                    pub const dialect = orm.Dialect.postgres;
                    pub const Args = struct {};
                    pub const sql = "BEGIN";
                };
                _ = try db.run(Begin, .{});
            } else try db.exec("START TRANSACTION");
        }
        fn drop(db: Driver, calls: *usize) !void {
            calls.* += 1;
            return disconnect(db);
        }
        fn verify(db: Driver, calls: *usize) !void {
            calls.* += 1;
            if (!db.healthy()) return error.NotConnected;
        }
    };
    var pool = try orm.Pool(Driver, 1).init(config);
    defer pool.deinit();
    try pool.withConnection({}, Work.leak);
    var calls: usize = 0;
    try std.testing.expectError(error.InterruptedWork, pool.withConnection(&calls, Work.drop));
    try pool.withConnection(&calls, Work.verify);
    try std.testing.expectEqual(2, calls);
    std.debug.print("Disconnected slot recovered without replay\n", .{});
}

const Items = orm.Model("orm_read_bench", struct { id: i64, val: i64 });
const count = 500;
fn lookup(io: std.Io, db: anytype, comptime d: orm.Dialect, comptime cached: bool) !i96 {
    const Find = Items.select(d, &.{.val}, .id);
    const start = std.Io.Timestamp.now(io, .awake);
    {
        var stmt = if (cached) try db.prepareRead(Find) else {};
        defer if (cached) stmt.close();
        for (0..count) |i| {
            const id: i64 = @intCast(i % 64);
            var rows = if (cached) try stmt.query(.{id}) else try db.query(Find, .{id});
            defer rows.close();
            const row = try rows.next() orelse return error.MissingRow;
            if (row.val != 2 * id or try rows.next() != null) return error.BadResult;
        }
    }
    return @divTrunc(start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds(), count);
}
pub fn bench(io: std.Io, db: anytype, comptime d: orm.Dialect) !void {
    if (d == .postgres) {
        try db.statementTimeout(10);
        const Slow = struct {
            pub const dialect = d;
            pub const Args = struct {};
            pub const sql = "SELECT pg_sleep(0.2)";
        };
        try std.testing.expectError(error.QueryCanceled, db.run(Slow, .{}));
        try db.statementTimeout(0);
    } else {
        try db.statementTimeout(if (d == .mysql) .mysql else .mariadb, 3000);
    }
    _ = try db.run(Items.createTable(d, .{ .temporary = true, .primary_key = &.{.id} }), .{});
    for (0..64) |i| {
        const id: i64 = @intCast(i);
        _ = try db.run(Items.insert(d), .{ id, id * 2 });
    }
    for (0..3) |i| {
        const first = try lookup(io, db, d, false);
        const cached = try lookup(io, db, d, true);
        std.debug.print("{s} run {d}: query {d}, prepared {d} ns/read\n", .{ @tagName(d), i + 1, first, cached });
    }
}
