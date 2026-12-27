const std = @import("std");
const orm = @import("orm");
const Users = orm.Model("orm_users", struct { id: i64, name: []const u8, active: bool, score: ?f64 });
const Create = struct {
    pub const dialect = orm.Dialect.postgres;
    pub const Args = @Tuple(&.{});
    pub const sql: [:0]const u8 = "CREATE TEMP TABLE orm_users(id BIGINT PRIMARY KEY,name TEXT NOT NULL UNIQUE DEFERRABLE INITIALLY DEFERRED,active BOOLEAN NOT NULL,score DOUBLE PRECISION)";
};
pub fn main(init: std.process.Init) !void {
    const config: orm.Postgres.PoolConfig = "hostaddr=127.0.0.1 dbname=postgres user=postgres connect_timeout=3";
    // Recreating the same temp table on one physical connection requires DISCARD ALL.
    {
        const Work = struct {
            fn create(db: orm.Postgres, _: void) !void {
                _ = try db.run(Create, .{});
            }
        };
        var pool = try orm.Pool(orm.Postgres, 1).initManaged(init.io, config, 1000);
        defer pool.deinit();
        try pool.withConnection({}, Work.create);
        try pool.withConnection({}, Work.create);
        const Change = struct {
            pub const dialect = orm.Dialect.postgres;
            pub const Args = @Tuple(&.{[]const u8});
            pub const Row = struct { value: []const u8 };
            pub const sql = "SELECT set_config('application_name', $1, false)";
        };
        const Check = struct {
            pub const dialect = orm.Dialect.postgres;
            pub const Args = struct {};
            pub const Row = Change.Row;
            pub const sql = "SELECT current_setting('application_name')";
        };
        const Bad = struct {
            pub const dialect = orm.Dialect.postgres;
            pub const Args = struct {};
            pub const Row = Change.Row;
            pub const sql = "SELECT 1/0";
        };
        const allocator = std.heap.page_allocator;
        var before = try pool.fetchAll(allocator, Check, .{});
        defer before.deinit();
        var changed = try pool.fetchAll(allocator, Change, .{"private-lease"});
        defer changed.deinit();
        var after = try pool.fetchAll(allocator, Check, .{});
        defer after.deinit();
        try std.testing.expectEqualStrings("private-lease", changed.rows[0].value);
        try std.testing.expect(!std.mem.eql(u8, changed.rows[0].value, before.rows[0].value));
        try std.testing.expectEqualStrings(before.rows[0].value, after.rows[0].value);
        try std.testing.expectError(error.ExecutionFailed, pool.fetchAll(allocator, Bad, .{}));
        try pool.withConnection({}, Work.create);
        try std.testing.expectEqual(1, pool.stats().failures);
        const Single = struct {
            fn change(db: *orm.Pool(orm.Postgres, 1).SingleRead, _: void) !void {
                var result = try db.fetchAll(allocator, Change, .{"callback-only"});
                defer result.deinit();
                try std.testing.expectEqualStrings("callback-only", result.rows[0].value);
                try std.testing.expectError(error.ReadAlreadyUsed, db.fetchAll(allocator, Check, .{}));
                return error.CallbackFailed;
            }
            fn fail(db: *orm.Pool(orm.Postgres, 1).SingleRead, _: void) !void {
                var result = try db.fetchAll(allocator, Bad, .{});
                defer result.deinit();
            }
        };
        try std.testing.expectError(error.CallbackFailed, pool.withConnection({}, Single.change));
        var restored = try pool.fetchAll(allocator, Check, .{});
        defer restored.deinit();
        try std.testing.expectEqualStrings(before.rows[0].value, restored.rows[0].value);
        try std.testing.expectError(error.ExecutionFailed, pool.withConnection({}, Single.fail));
        try pool.withConnection({}, Work.create);
        try std.testing.expectEqual(3, pool.stats().failures);
        try std.testing.expectEqual(0, pool.stats().reconnects);
    }
    try @import("server.zig").recovery(orm.Postgres, config);
    var db = try orm.Postgres.open(config);
    defer db.close();
    try @import("plan_text.zig").verify(db, .postgres);
    var diagnostic: orm.Diagnostic = .{};
    db.diagnostic = &diagnostic;
    try @import("joins.zig").verify(db, init.gpa, .postgres);
    try @import("types.zig").verify(db, init.gpa, .postgres);
    try legacy(db);
    try mismatched(db);
    try @import("server.zig").bench(init.io, db, .postgres);
    if (init.environ_map.get("ORM_ITERATIONS") != null) try @import("load.zig").run(init, orm.Postgres, config, .postgres);
    try std.testing.expectError(error.NoVisibleColumns, db.checkColumns(Users));
    _ = try db.run(Create, .{});
    try db.checkColumns(Users);
    const WrongType = orm.Model("orm_users", struct { id: i64, name: []const u8, active: bool, score: ?i64 });
    try std.testing.expectError(error.DeclaredTypeMismatch, db.checkColumns(WrongType));
    const Required = orm.Model("orm_users", struct { id: i64, name: []const u8, active: bool, score: f64 });
    try std.testing.expectError(error.NullabilityMismatch, db.checkColumns(Required));
    const name = "별'); DROP TABLE orm_users;--";
    try std.testing.expectEqual(1, try db.run(Users.insert(.postgres), .{ -1, "original", false, null }));
    try std.testing.expectEqual(0, try db.run(Users.onConflict(.postgres, &.{.id}, &.{}), .{ -1, "skip", false, 0 }));
    try std.testing.expectEqual(1, try db.run(Users.onConflict(.postgres, &.{.id}, &.{ .name, .active }), .{ -1, name, true, 123 }));
    try @import("totals.zig").verify(db, .postgres, Users);
    const Find = Users.select(.postgres, &.{ .id, .name, .active, .score }, .id);
    {
        try @import("buffers.zig").verify(db, Find, .{-1}, name);
        var rows = try db.query(Find, .{-1});
        defer rows.close();
        const row = (try rows.next()).?;
        try std.testing.expectEqualStrings(name, row.name);
        try std.testing.expect(row.active and row.id == -1 and row.score == null);
        try std.testing.expect(try rows.next() == null);
    }
    try std.testing.expectEqual(1, try db.run(Users.update(.postgres, .score, .id), .{ 3.25, -1 }));
    {
        var rows = try db.query(Find, .{-1});
        defer rows.close();
        try std.testing.expectEqual(@as(?f64, 3.25), (try rows.next()).?.score);
    }
    try std.testing.expectEqual(1, try db.run(Users.delete(.postgres, .id), .{-1}));
    try std.testing.expectEqual(0, try db.run(Users.delete(.postgres, .id), .{-1}));
    try std.testing.expectError(error.InvalidText, db.run(Users.insert(.postgres), .{ 2, "bad\x00text", false, null }));
    _ = try db.run(Users.insert(.postgres), .{ 2, "", false, -0.5 });
    var all = try db.query(Users.find(.postgres, &.{ .active, .name, .score }, .{}), .{});
    defer all.close();
    const only = (try all.next()).?;
    try std.testing.expect(!only.active and only.name.len == 0 and only.score.? == -0.5);
    try std.testing.expect(try all.next() == null);
    try std.testing.expectError(error.Cancelled, db.transaction({}, cancel));
    try std.testing.expectError(error.TransactionAborted, db.transaction({}, caughtFailure));
    try std.testing.expectError(error.UniqueViolation, db.transaction("", add));
    try std.testing.expect(diagnostic.message().len != 0);
    try std.testing.expectEqualStrings("23505", &diagnostic.code.?.postgres);
    try db.transaction("committed", add);
    try std.testing.expectEqual(1, try db.run(Users.delete(.postgres, .id), .{3}));
    try @import("retry.zig").verify(db, "DO $$ BEGIN RAISE EXCEPTION 'serialization fixture' USING ERRCODE = '40001'; END $$");
    std.debug.print("PostgreSQL CRUD and transactions passed\n", .{});
}

/// A table the ORM did not create, read and written without casts.
/// Untyped parameters must never be reinterpreted by a column of another type.
fn mismatched(db: orm.Postgres) !void {
    const t = std.testing;
    _ = try db.run(Statement("CREATE TEMP TABLE mismatched(id bigint, big bigint, ratio float8, small int, doc jsonb, at timestamptz, local_at timestamp)", void), .{});
    const Big = orm.Model("mismatched", struct { id: i64, big: orm.Timestamp });
    const Ratio = orm.Model("mismatched", struct { id: i64, ratio: orm.Timestamp });
    const Small = orm.Model("mismatched", struct { id: i64, small: enum { user } });
    const at: orm.Timestamp = .{ .unix_micros = 1_750_000_000_000_000 };
    try t.expectError(error.ExecutionFailed, db.run(Big.insert(.postgres), .{ 1, at }));
    try t.expectError(error.ExecutionFailed, db.run(Ratio.insert(.postgres), .{ 1, at }));
    try t.expectError(error.ExecutionFailed, db.run(Small.insert(.postgres), .{ 1, .user }));
    // A document may be part of a larger buffer with no terminator.
    const Doc = orm.Model("mismatched", struct { id: i64, doc: orm.Json });
    const buffer: []const u8 = "{\"a\": 1}, trailing";
    try t.expectEqual(1, try db.run(Doc.insert(.postgres), .{ 2, .{ .text = buffer[0..8] } }));
    // Ancient, far future and pre-epoch instants under unusual session settings.
    const Times = orm.Model("mismatched", struct { id: i64, at: orm.Timestamp, local_at: orm.Timestamp });
    _ = try db.run(Statement("SET DateStyle = 'SQL, DMY'", void), .{});
    _ = try db.run(Statement("SET TIME ZONE 'Asia/Seoul'", void), .{});
    const Epochs = Statement("SELECT (extract(epoch from at) * 1000000)::bigint AS a, (extract(epoch from local_at) * 1000000)::bigint AS b FROM mismatched WHERE id = 3", struct { a: i64, b: i64 });
    for ([_]i64{ 0, -1, -1_500_000, 946_684_799_999_999, -62_135_596_800_000_001, -62_167_219_200_000_001, -210_866_803_200_000_000, 253_402_300_800_000_000, 8_999_999_999_999_999_999 }) |n| {
        const value: orm.Timestamp = .{ .unix_micros = n };
        _ = try db.run(Times.insert(.postgres), .{ 3, value, value });
        var rows = try db.query(Epochs, .{});
        defer rows.close();
        const row = (try rows.next()).?;
        try t.expectEqual(n, row.a);
        try t.expectEqual(n, row.b);
        var found = try db.query(Times.select(.postgres, &.{ .at, .local_at }, .at), .{value});
        defer found.close();
        const back = (try found.next()).?;
        try t.expect(back.at.unix_micros == n and back.local_at.unix_micros == n);
        _ = try db.run(Times.delete(.postgres, .id), .{3});
    }
    try t.expectError(error.InvalidTimestamp, db.run(Times.insert(.postgres), .{ 3, .{ .unix_micros = -210_866_803_200_000_001 }, at }));
    _ = try db.run(Statement("RESET DateStyle", void), .{});
    _ = try db.run(Statement("SET TIME ZONE DEFAULT", void), .{});
}
fn legacy(db: orm.Postgres) !void {
    const t = std.testing;
    inline for (.{
        "SET TIME ZONE 'Asia/Seoul'",
        "CREATE TYPE pg_temp.mood AS ENUM ('happy', 'sad', 'later')",
        "CREATE TEMP TABLE legacy(id serial PRIMARY KEY, at timestamptz(6) NOT NULL, local_at timestamp NOT NULL, uid uuid NOT NULL, amount numeric(10,2) NOT NULL, meta json NOT NULL, mood pg_temp.mood NOT NULL)",
    }) |text| _ = try db.run(Statement(text, void), .{});
    const Mood = enum { happy, sad };
    const Legacy = orm.Model("legacy", struct { id: i64, at: orm.Timestamp, local_at: orm.Timestamp, uid: orm.Uuid, amount: orm.Decimal(10, 2), meta: orm.Json, mood: Mood });
    try db.checkColumns(Legacy);
    const at: orm.Timestamp = .{ .unix_micros = 1_750_000_000_123_456 };
    const uid: orm.Uuid = "0123456789abcdef".*;
    _ = try db.run(Legacy.insert(.postgres), .{ 1, at, at, uid, .{ .unscaled = -1234 }, .{ .text = "{ \"a\":1}" }, .sad });
    {
        const Get = Legacy.find(.postgres, std.enums.values(Legacy.Field), .{ .filters = &.{ .{ .field = .mood }, .{ .field = .local_at }, .{ .field = .at } } });
        var rows = try db.query(Get, .{ .sad, at, at });
        defer rows.close();
        const row = (try rows.next()).?;
        try t.expectEqual(at, row.at);
        try t.expectEqual(at, row.local_at);
        try t.expectEqual(uid, row.uid);
        try t.expectEqual(-1234, row.amount.unscaled);
        try t.expectEqualStrings("{ \"a\":1}", row.meta.text);
        try t.expectEqual(Mood.sad, row.mood);
    }
    // Both columns must hold the same UTC instant despite the session time zone.
    const Epochs = Statement("SELECT (extract(epoch from at) * 1000000)::bigint AS a, (extract(epoch from local_at) * 1000000)::bigint AS b FROM legacy", struct { a: i64, b: i64 });
    {
        var rows = try db.query(Epochs, .{});
        defer rows.close();
        const row = (try rows.next()).?;
        try t.expectEqual(at.unix_micros, row.a);
        try t.expectEqual(at.unix_micros, row.b);
    }
    _ = try db.run(Statement("UPDATE legacy SET mood = 'later'", void), .{});
    {
        var rows = try db.query(Legacy.select(.postgres, &.{.mood}, .id), .{1});
        defer rows.close();
        try t.expectError(error.InvalidEnum, rows.next());
    }
    // An unknown label ends only its cursor.
    try t.expect(db.healthy());
    _ = try db.run(Statement("SET TIME ZONE DEFAULT", void), .{});
}
fn Statement(comptime text: [:0]const u8, comptime Result: type) type {
    return struct {
        pub const dialect = orm.Dialect.postgres;
        pub const Args = @Tuple(&.{});
        pub const Row = Result;
        pub const sql = text;
    };
}

fn add(db: orm.Postgres, name: []const u8) !void {
    _ = try db.run(Users.insert(.postgres), .{ 3, name, true, null });
}
fn cancel(db: orm.Postgres, _: void) !void {
    try add(db, "cancelled");
    return error.Cancelled;
}
fn caughtFailure(db: orm.Postgres, _: void) !void {
    try std.testing.expectError(error.NestedTransaction, db.transaction("nested", add));
    try add(db, "first");
    try std.testing.expectError(error.UniqueViolation, add(db, "duplicate id"));
}
