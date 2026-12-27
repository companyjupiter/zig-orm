const std = @import("std");
const orm = @import("orm");
const Items = orm.Model("items", struct { id: i64, name: []const u8, active: bool, score: ?f64 });
pub fn main(init: std.process.Init) !void {
    const port = try std.fmt.parseInt(u16, init.environ_map.get("ORM_PORT") orelse return error.MissingPort, 10);
    const password = try init.arena.allocator().dupeSentinel(u8, init.environ_map.get("ORM_PASSWORD") orelse return error.MissingPassword, 0);
    const config: orm.MySql.PoolConfig = .{ .host = "127.0.0.1", .port = port, .user = "fixture", .database = "fixture", .password = password };
    try checkPoolReset(init.io, config);
    if (std.mem.eql(u8, init.environ_map.get("ORM_ENGINE") orelse return error.MissingEngine, "mariadb"))
        try checkTypes(init.io, init.gpa, config, .mariadb)
    else
        try checkTypes(init.io, init.gpa, config, .mysql);
    try @import("server.zig").recovery(orm.MySql, config);
    var db = try orm.MySql.open(config);
    defer db.close();
    var diagnostic: orm.Diagnostic = .{};
    db.diagnostic = &diagnostic;
    const engine = init.environ_map.get("ORM_ENGINE") orelse return error.MissingEngine;
    try std.testing.expectError(error.InvalidSql, db.exec("SELECT 1 /*\x00*/"));
    if (std.mem.eql(u8, engine, "mariadb")) {
        const Pair = struct {
            pub const dialect = orm.Dialect.mariadb;
            pub const sql = "SELECT ?, ?";
            pub const Args = struct { first: []const u8, second: []const u8 };
            pub const Row = struct { first: []const u8, second: []const u8 };
        };
        const Wrong = struct {
            pub const dialect = Pair.dialect;
            pub const sql = Pair.sql;
            pub const Args = Pair.Args;
            pub const Row = struct { first: []const u8 };
        };
        const args: Pair.Args = .{ .first = "한글'?", .second = "second" };
        try std.testing.expectError(error.ColumnCount, db.query(Wrong, args));
        {
            var rows = try db.query(Pair, args);
            defer rows.close();
            const row = (try rows.next()).?;
            try std.testing.expectEqualStrings(args.first, row.first);
            try std.testing.expectEqualStrings(args.second, row.second);
        }
        try @import("plan_text.zig").verify(db, .mariadb);
        try @import("joins.zig").verify(db, init.gpa, .mariadb);
        try @import("server.zig").bench(init.io, db, .mariadb);
        if (init.environ_map.get("ORM_ITERATIONS") != null) try @import("load.zig").run(init, orm.MySql, config, .mariadb);
    } else if (std.mem.eql(u8, engine, "mysql")) {
        try @import("plan_text.zig").verify(db, .mysql);
        try @import("joins.zig").verify(db, init.gpa, .mysql);
        try @import("server.zig").bench(init.io, db, .mysql);
        if (init.environ_map.get("ORM_ITERATIONS") != null) try @import("load.zig").run(init, orm.MySql, config, .mysql);
    } else return error.UnknownEngine;
    try db.exec("CREATE TEMPORARY TABLE items(id BIGINT PRIMARY KEY,name VARBINARY(128),active BOOLEAN,score DOUBLE) ENGINE=InnoDB");
    const Metrics = orm.Model("order", struct { id: i64, active: bool, score: ?f64 });
    try std.testing.expectError(error.NoVisibleColumns, db.checkColumns(Metrics));
    _ = try db.run(Metrics.createTable(.mysql, .{ .temporary = true, .primary_key = &.{.id} }), .{});
    try db.checkColumns(Metrics);
    try std.testing.expectError(error.NullabilityMismatch, db.checkColumns(orm.Model("order", struct { id: i64, active: bool, score: f64 })));
    try std.testing.expectError(error.DeclaredTypeMismatch, db.checkColumns(Items));
    const Tags = orm.Model("tags", struct { id: i64, label: ?[]const u8 });
    _ = try db.run(Tags.createTable(.mysql, .{ .temporary = true }), .{});
    const Prefix = Tags.createIndex(.mysql, "tag_prefix", &.{.{ .field = .label, .prefix = 3 }}, .{ .unique = true });
    _ = try db.run(Prefix, .{});
    _ = try db.run(Tags.insert(.mysql), .{ 1, "abc-one" });
    try std.testing.expectError(error.UniqueViolation, db.run(Tags.insert(.mysql), .{ 2, "abc-two" }));
    try std.testing.expect(diagnostic.message().len != 0);
    try std.testing.expectEqual(1062, diagnostic.code.?.mysql);
    try std.testing.expectEqual(1, try db.run(Tags.insert(.mysql), .{ 3, "abd-two" }));
    const name = "별'\x00; DROP TABLE items";
    try std.testing.expectEqual(1, try db.run(Items.insert(.mysql), .{ -7, name, true, null }));
    try std.testing.expectEqual(1, try db.run(Items.update(.mysql, .score, .id), .{ -3.25, -7 }));
    try std.testing.expectEqual(2, try db.run(Items.onDuplicateUpdate(.mysql, .active), .{ -7, "", true, null, false }));
    _ = try db.run(Items.insert(.mariadb), .{ 8, "", true, null });
    {
        try @import("buffers.zig").verify(db, Items.select(.mysql, &.{.name}, .id), .{-7}, name);
        var rows = try db.query(Items.find(.mysql, &.{ .id, .name, .active, .score }, .{ .filters = &.{.{ .field = .id, .op = .gte }}, .order_by = .id }), .{-7});
        defer rows.close();
        const first = (try rows.next()).?;
        try std.testing.expectEqualStrings(name, first.name);
        try std.testing.expect(first.id == -7 and !first.active and first.score.? == -3.25);
        const second = (try rows.next()).?;
        try std.testing.expect(second.id == 8 and second.active and second.score == null and second.name.len == 0);
        try std.testing.expect(try rows.next() == null);
        try std.testing.expect(try rows.next() == null);
    }
    {
        var rows = try db.query(Items.count(.mariadb, .{}), .{});
        defer rows.close();
        try std.testing.expectEqual(2, (try rows.next()).?.total);
    }
    const Wrong = orm.Model("items", struct { id: i64, name: i64 });
    try std.testing.expectError(error.ColumnType, db.query(Wrong.select(.mysql, &.{.name}, .id), .{8}));
    try std.testing.expectEqual(1, try db.run(Items.delete(.mysql, .name), .{name}));
    try std.testing.expectEqual(0, try db.run(Items.delete(.mysql, .id), .{-7}));
    try db.exec("UPDATE items SET active=2 WHERE id=8");
    {
        var rows = try db.query(Items.select(.mysql, &.{.active}, .id), .{8});
        defer rows.close();
        try std.testing.expectError(error.InvalidBoolean, rows.next());
    }
    const Required = orm.Model("items", struct { id: i64, score: f64 });
    {
        var rows = try db.query(Required.select(.mysql, &.{.score}, .id), .{8});
        defer rows.close();
        try std.testing.expectError(error.UnexpectedNull, rows.next());
    }
    try std.testing.expectError(error.Cancelled, db.transaction(10, cancel));
    try std.testing.expectError(error.UniqueViolation, db.transaction(10, duplicate));
    try std.testing.expectError(error.TransactionEnded, db.transaction(10, abortEarly));
    try db.transaction(10, insert);
    try std.testing.expectEqual(1, try db.run(Items.delete(.mysql, .id), .{10}));
    std.debug.print("Connector/C prepared CRUD and transactions passed\n", .{});
}

fn checkTypes(io: std.Io, gpa: std.mem.Allocator, config: orm.MySql.PoolConfig, comptime d: orm.Dialect) !void {
    const t = std.testing;
    const Types = @import("types.zig");
    const L = Types.Legacy;
    const Add = L.Model.insert(d);
    const Get = L.Model.select(d, comptime std.enums.values(L.Model.Field), .id);
    var utc = config;
    utc.utc = true;
    const db = try orm.MySql.open(utc);
    defer db.close();
    try Types.verify(db, gpa, d);
    inline for (L.tables) |sql| try db.exec(sql);
    try db.checkColumns(L.Model);
    try db.checkColumns(L.Wide);
    const local = try orm.MySql.open(config);
    defer local.close();
    try t.expectError(error.UtcSessionRequired, local.run(Add, L.values(d)));
    try t.expectError(error.UtcSessionRequired, local.query(Get, .{1}));
    try t.expectError(error.UtcSessionRequired, local.prepareRead(Get));
    {
        var none = try db.query(L.Model.count(d, .{}), .{});
        defer none.close();
        try t.expectEqual(0, (try none.next()).?.total);
    }
    try t.expectEqual(1, try db.run(Add, L.values(d)));
    {
        var rows = try db.query(Get, .{1});
        defer rows.close();
        const row = (try rows.next()).?;
        try t.expectEqual(L.at, row.at);
        try t.expectEqual(L.at, row.local_at);
        try t.expectEqual(4294967295, row.small);
    }
    {
        // Another session in +09:00 must see the same instant in both columns.
        try local.exec("SET time_zone = '+09:00'");
        var rows = try local.query(L.Epochs(d), .{});
        defer rows.close();
        const row = (try rows.next()).?;
        try t.expectEqual(L.at.unix_micros, row.a);
        try t.expectEqual(L.at.unix_micros, row.b);
    }
    {
        for ([_]i128{ 90071992547409930, 90071992547409931 }, 1..) |n, id| _ = try db.run(L.Wide.insert(d), .{ @as(i64, @intCast(id)), .{ .unscaled = n } });
        var rows = try db.query(L.Wide.select(d, &.{.id}, .amount), .{.{ .unscaled = 90071992547409931 }});
        defer rows.close();
        try t.expectEqual(2, (try rows.next()).?.id);
        try t.expect(try rows.next() == null);
    }
    {
        var rows = try db.query(L.Huge(d), .{});
        defer rows.close();
        try t.expectError(error.IntegerOutOfRange, rows.next());
    }
    try db.exec("CREATE TEMPORARY TABLE odd(id BIGINT PRIMARY KEY, tiny TINYINT UNSIGNED, year4 YEAR, ratio FLOAT, mood ENUM('admin','member'), day DATE)");
    {
        const Odd = orm.Model("odd", struct { id: i64, tiny: ?u8, year4: ?i16, ratio: ?f64, mood: ?Types.Role, day: ?orm.Date });
        try t.expectEqual(1, try db.run(Odd.insert(d), .{ 1, 255, 2025, 1.5, .member, .{ .days_since_epoch = 11016 } }));
        var rows = try db.query(Odd.find(d, comptime std.enums.values(Odd.Field), .{ .filters = &.{.{ .field = .mood }} }), .{.member});
        defer rows.close();
        const row = (try rows.next()).?;
        try t.expect(row.tiny.? == 255 and row.year4.? == 2025 and row.ratio.? == 1.5);
        try t.expectEqual(Types.Role.member, row.mood.?);
        try t.expectEqual(11016, row.day.?.days_since_epoch);
    }
    {
        try db.exec("SET SESSION sql_mode = ''");
        try db.exec("INSERT INTO odd(id, day) VALUES (2, '0000-00-00')");
        const Odd = orm.Model("odd", struct { id: i64, day: orm.Date });
        var rows = try db.query(Odd.select(d, &.{.day}, .id), .{2});
        defer rows.close();
        try t.expectError(error.InvalidDate, rows.next());
    }
    // The server validates JSON columns. The ORM does not.
    const Bad = Types.Every.update(d, .doc, .id);
    const rejected = db.run(Bad, .{ orm.Json{ .text = "{" }, 1 });
    if (d == .mariadb) try t.expectError(error.CheckViolation, rejected) else try t.expectError(error.ExecutionFailed, rejected);
    const Zone = struct {
        fn change(lease: orm.MySql, defaults_differ: bool) !void {
            try lease.exec("SET time_zone = '+09:00'");
            if (defaults_differ) try lease.exec("USE information_schema");
        }
        fn check(lease: orm.MySql, _: void) !void {
            var rows = try lease.query(L.TimeZone(d), .{});
            defer rows.close();
            try t.expectEqualStrings("+00:00", (try rows.next()).?.zone);
        }
    };
    var pool = try orm.Pool(orm.MySql, 1).initManaged(io, utc, 1000);
    defer pool.deinit();
    for ([_]bool{ false, true }) |differ| {
        try pool.withConnection(differ, Zone.change);
        try pool.withConnection({}, Zone.check);
    }
    try t.expectEqual(0, pool.stats().reconnects);
}

fn insert(db: orm.MySql, id: i64) !void {
    _ = try db.run(Items.insert(.mysql), .{ id, "transaction", true, null });
}
fn cancel(db: orm.MySql, id: i64) !void {
    try insert(db, id);
    try std.testing.expectError(error.NestedTransaction, db.transaction(id + 1, insert));
    return error.Cancelled;
}
fn duplicate(db: orm.MySql, id: i64) !void {
    try insert(db, id);
    try insert(db, id);
}
fn abortEarly(db: orm.MySql, id: i64) !void {
    try insert(db, id);
    try db.exec("ROLLBACK");
}

fn checkPoolReset(io: std.Io, config: orm.MySql.PoolConfig) !void {
    const Work = struct {
        fn dirty(db: orm.MySql, switch_db: bool) !void {
            try db.exec("SET @pool_private = 42");
            try db.exec("CREATE TEMPORARY TABLE reset_probe (id INT)");
            try db.exec("SET NAMES latin1");
            if (switch_db) try db.exec("USE information_schema");
        }
        collation: [128]u8 = undefined,
        len: usize = 0,

        fn verify(db: orm.MySql, expected: *@This()) !void {
            const State = struct {
                pub const dialect = orm.Dialect.mysql;
                pub const sql = "SELECT DATABASE(), @@character_set_client, @@character_set_connection, @@character_set_results, @@collation_connection, CAST(@pool_private AS CHAR)";
                pub const Args = struct {};
                pub const Row = struct { name: []const u8, client: []const u8, connection: []const u8, results: []const u8, collation: []const u8, private: ?[]const u8 };
            };
            var rows = try db.query(State, .{});
            defer rows.close();
            const state = try rows.next() orelse return error.MissingState;
            try std.testing.expectEqualStrings("fixture", state.name);
            for ([_][]const u8{ state.client, state.connection, state.results }) |charset| try std.testing.expectEqualStrings("utf8mb4", charset);
            try std.testing.expect(state.private == null);
            if (expected.len == 0) {
                try std.testing.expect(state.collation.len > 0 and state.collation.len <= expected.collation.len);
                expected.len = state.collation.len;
                @memcpy(expected.collation[0..expected.len], state.collation);
            }
            try std.testing.expectEqualStrings(expected.collation[0..expected.len], state.collation);
        }
    };
    var pool = try orm.Pool(orm.MySql, 1).initManaged(io, config, 1000);
    defer pool.deinit();
    var expected: Work = .{};
    try pool.withConnection(&expected, Work.verify);
    for ([_]bool{ false, true, false }) |change| {
        try pool.withConnection(change, Work.dirty);
        try pool.withConnection(&expected, Work.verify);
    }
    try std.testing.expectEqual(0, pool.stats().reconnects);
}
