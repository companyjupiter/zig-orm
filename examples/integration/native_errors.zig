//! Errors, large values and owned reads on one reused native session.
const std = @import("std");
const orm = @import("orm");
const t = std.testing;

const Items = orm.Model("native_items", struct { id: i64, name: []const u8 });
const Big = orm.Model("orm_big", struct { id: i64, body: []const u8, note: ?[]const u8 });

pub fn table(comptime d: orm.Dialect) [:0]const u8 {
    return "; CREATE TABLE orm_big(id BIGINT PRIMARY KEY, body " ++ (if (d == .postgres) "TEXT" else "LONGTEXT") ++ " NOT NULL, note VARCHAR(8))";
}

fn Statement(comptime d: orm.Dialect, comptime text: [:0]const u8, comptime Result: type) type {
    return struct {
        pub const dialect = d;
        pub const Args = @Tuple(&.{});
        pub const Row = Result;
        pub const sql = text;
    };
}

pub fn verify(comptime d: orm.Dialect, c: orm.Native.Config) !void {
    const Client = orm.Native.Client(d);
    var db = try Client.open(c);
    defer db.close();
    try rejected(d, &db);
    try local(d, db);
    try transactions(d, db);
    try sizes(d, c.allocator, db);
    try reads(d, c.allocator, db);
    if (d == .postgres) try returning(c.allocator, db);
    try t.expect(db.healthy());
    try drained(d, c);
    if (d != .postgres) try exhausted(d, c);
    _ = try db.run(Big.deleteBy(d, &.{.id}), .{1});
}

fn rejected(comptime d: orm.Dialect, db: anytype) !void {
    var detail: orm.Diagnostic = .{};
    db.diagnostic = &detail;
    defer db.diagnostic = null;
    try t.expectError(error.UniqueViolation, db.run(Items.insert(d), .{ 42, "duplicate" }));
    if (d == .postgres) try t.expectEqualStrings("23505", &detail.code.?.postgres) else try t.expectEqual(1062, detail.code.?.mysql);
    try t.expect(std.mem.find(u8, detail.message(), "uplicate") != null);
    // The link outlives the caller's diagnostic, so it must not keep the pointer.
    try t.expectEqual(null, db.link.session.diagnostic);
    try t.expect(db.healthy());
    const Missing = orm.Model("orm_missing", struct { id: i64 });
    const Get = Missing.select(d, &.{.id}, .id);
    var ids: [1]Get.Row = undefined;
    // Repeated, because a failed prepare must not leave a cached statement.
    for (0..2) |_| try t.expectError(error.SchemaMismatch, db.fetchInto(Get, .{1}, &ids, &.{}));
    const Null = Statement(d, "INSERT INTO orm_big(id, body) VALUES (1, NULL)", void);
    try t.expectError(error.NotNullViolation, db.run(Null, .{}));
    const Bad = Statement(d, "SELECT FROM WHERE", struct { id: i64 });
    var bad: [1]Bad.Row = undefined;
    try t.expectError(error.InvalidSql, db.fetchInto(Bad, .{}, &bad, &.{}));
    // Unknown codes keep the generic error.
    const Odd = Statement(d, if (d == .postgres) "SELECT 1/0::bigint" else "SELECT orm_no_such_function()", struct { id: i64 });
    var odd: [1]Odd.Row = undefined;
    try t.expectError(error.ServerError, db.fetchInto(Odd, .{}, &odd, &.{}));
    // The failure can also arrive after the first rows.
    if (d == .postgres) {
        const Late = Statement(d, "SELECT 10 / (3 - n)::bigint AS id FROM generate_series(1, 5) AS n", struct { id: i64 });
        var late: [5]Late.Row = undefined;
        try t.expectError(error.ServerError, db.fetchInto(Late, .{}, &late, &.{}));
    }
    try t.expect(db.healthy());
}

/// The server rejects every command once the account's query limit is used up.
/// An unfinished transaction must end with its connection, because the next
/// BEGIN would commit it.
fn exhausted(comptime d: orm.Dialect, c: orm.Native.Config) !void {
    const Client = orm.Native.Client(d);
    const Work = struct {
        fn fail(tx: Client, _: void) !void {
            _ = try tx.run(Items.insert(d), .{ 70, "rolled back" });
            return error.Business;
        }
        fn succeed(tx: Client, _: void) !void {
            _ = try tx.run(Items.deleteBy(d, &.{.id}), .{-1});
        }
    };
    var limited = c;
    limited.user = "limited_rollback";
    {
        const db = try Client.open(limited);
        defer db.close();
        for (0..20) |_| {
            db.transaction({}, Work.fail) catch |err| if (err == error.Business) continue else {
                try t.expectEqual(error.RollbackFailed, err);
                break;
            };
        } else return error.LimitNotReached;
        try t.expect(db.link.broken);
        try t.expectError(error.ConnectionLost, db.transaction({}, Work.succeed));
    }
    limited.user = "limited_commit";
    {
        const db = try Client.open(limited);
        defer db.close();
        for (0..20) |_| {
            db.transaction({}, Work.succeed) catch |err| {
                try t.expectEqual(error.CommitOutcomeUnknown, err);
                break;
            };
        } else return error.LimitNotReached;
        try t.expect(db.link.broken);
    }
    // MariaDB does not count resets towards the limit.
    if (d == .mariadb) return;
    // A rejected reset leaves the previous caller's session state behind.
    limited.user = "limited_reset";
    {
        const Get = Items.select(d, &.{.id}, .id);
        var rows: [1]Get.Row = undefined;
        const db = try Client.open(limited);
        defer db.close();
        for (0..30) |_| {
            db.resetSession(limited) catch break;
        } else return error.LimitNotReached;
        try t.expect(db.link.broken);
        try t.expectError(error.ConnectionLost, db.fetchInto(Get, .{42}, &rows, &.{}));
    }
}

/// Errors found by the client before or after the exchange.
fn local(comptime d: orm.Dialect, db: anytype) !void {
    const Get = Items.select(d, &.{ .id, .name }, .id);
    var rows: [1]Get.Row = undefined;
    var text: [16]u8 = undefined;
    try t.expectError(error.TextBufferTooSmall, db.fetchInto(Get, .{42}, &rows, text[0..1]));
    try t.expectEqualStrings("hello", (try db.fetchInto(Get, .{42}, &rows, &text))[0].name);
    try t.expectError(error.RowBufferTooSmall, db.fetchInto(Get, .{42}, rows[0..0], &text));
    const Wrong = orm.Model("native_items", struct { id: i64, name: i64 }).select(d, &.{ .id, .name }, .id);
    var wrong: [1]Wrong.Row = undefined;
    try t.expectError(error.ColumnType, db.fetchInto(Wrong, .{42}, &wrong, &.{}));
    const Tag = orm.Model("native_items", struct { id: i64, name: enum { other } }).select(d, &.{.name}, .id);
    var tags: [1]Tag.Row = undefined;
    try t.expectError(error.InvalidEnum, db.fetchInto(Tag, .{42}, &tags, &.{}));
    try t.expectEqual(1, (try db.fetchInto(Get, .{42}, &rows, &text)).len);
}

fn transactions(comptime d: orm.Dialect, db: anytype) !void {
    const Client = @TypeOf(db);
    const Price = orm.Model("native_items", struct { id: i64, name: orm.Decimal(4, 2) });
    const Work = struct {
        fn invalid(tx: Client, _: void) !void {
            _ = try tx.run(Items.insert(d), .{ 60, "kept" });
            // Rejected before sending, so the transaction is unaffected.
            try t.expectError(error.DecimalOverflow, tx.run(Price.insert(d), .{ 61, .{ .unscaled = 10_000 } }));
        }
        fn swallowed(tx: Client, _: void) !void {
            _ = try tx.run(Items.insert(d), .{ 62, "rolled back" });
            try t.expectError(error.UniqueViolation, tx.run(Items.insert(d), .{ 42, "duplicate" }));
            try t.expectError(error.TransactionAborted, tx.run(Items.insert(d), .{ 63, "never sent" }));
            var rows: [1]Items.select(d, &.{.id}, .id).Row = undefined;
            try t.expectError(error.TransactionAborted, tx.fetchInto(Items.select(d, &.{.id}, .id), .{42}, &rows, &.{}));
        }
        fn propagated(tx: Client, _: void) !void {
            _ = try tx.run(Items.insert(d), .{ 64, "rolled back" });
            _ = try tx.run(Items.insert(d), .{ 42, "duplicate" });
        }
    };
    try db.transaction({}, Work.invalid);
    try t.expectError(error.TransactionAborted, db.transaction({}, Work.swallowed));
    try t.expectError(error.UniqueViolation, db.transaction({}, Work.propagated));
    const Id = Items.select(d, &.{.id}, .id);
    var ids: [1]Id.Row = undefined;
    for ([_]i64{ 60, 61, 62, 63, 64 }, [_]usize{ 1, 0, 0, 0, 0 }) |id, want|
        try t.expectEqual(want, (try db.fetchInto(Id, .{id}, &ids, &.{})).len);
    try t.expectEqual(1, try db.run(Items.delete(d, .id), .{60}));
}

fn sizes(comptime d: orm.Dialect, gpa: std.mem.Allocator, db: anytype) !void {
    const Get = Big.select(d, &.{ .body, .note }, .id);
    const body = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(body);
    const out = try gpa.alloc(u8, body.len + 8);
    defer gpa.free(out);
    for (body, 0..) |*byte, i| byte.* = 'a' + @as(u8, @intCast(i * 7 % 26));
    _ = try db.run(Big.insert(d), .{ 1, "", "tail" });
    // Around the buffer sizes, the length-prefix sizes and one large body.
    for ([_]usize{ 0, 250, 251, 4090, 16384, 32700, 32768, 40_000, 65_535, 65_536, 70_000, 1 << 20 }) |n| {
        try t.expectEqual(@as(usize, if (n == 0 and d != .postgres) 0 else 1), try db.run(Big.update(d, .body, .id), .{ body[0..n], 1 }));
        var rows: [1]Get.Row = undefined;
        const row = (try db.fetchInto(Get, .{1}, &rows, out))[0];
        try t.expectEqualStrings(body[0..n], row.body);
        try t.expectEqualStrings("tail", row.note.?);
        if (n > 0) try t.expectError(error.TextBufferTooSmall, db.fetchInto(Get, .{1}, &rows, out[0 .. n - 1]));
        try t.expect(db.healthy());
    }
    // Longer statement text than any driver buffer.
    const Long = Statement(d, "SELECT 7 AS id" ++ @as([40_000]u8, @splat(' ')), struct { id: i64 });
    var ids: [1]Long.Row = undefined;
    try t.expectEqual(7, (try db.fetchInto(Long, .{}, &ids, &.{}))[0].id);
}

fn reads(comptime d: orm.Dialect, gpa: std.mem.Allocator, db: anytype) !void {
    const Add = Items.insertMany(d, 3);
    try t.expectEqual(3, try db.run(Add, .{ 70, "a", 71, "", 72, "Zig's 한글" }));
    const Page = Items.find(d, &.{ .id, .name }, .{ .filters = &.{.{ .field = .id, .op = .gte }}, .order_by = .id, .bind_limit = true });
    {
        var all = try db.fetchAll(gpa, Page, .{ 70, 10 });
        defer all.deinit();
        try t.expectEqual(3, all.rows.len);
        try t.expectEqualStrings("Zig's 한글", all.rows[2].name);
        try t.expectEqual(71, all.rows[1].id);
    }
    {
        // More rows than one, but only the first is kept.
        var one = try db.fetchOne(gpa, Page, .{ 70, 10 });
        defer one.deinit();
        try t.expectEqual(1, one.rows.len);
        try t.expectEqualStrings("a", one.first().?.name);
        var none = try db.fetchOne(gpa, Page, .{ 1000, 10 });
        defer none.deinit();
        try t.expect(none.first() == null);
    }
    const filter: Items.Options = .{ .filters = &.{.{ .field = .id, .op = .eq }} };
    try t.expect(try Items.exists(db, d, filter, .{72}));
    try t.expect(!try Items.exists(db, d, filter, .{73}));
    const Links = orm.Relation(Items, .id, orm.Model("orm_big", struct { id: i64 }), .id, .many);
    var related = try Links.load(db, gpa, d);
    defer related.deinit();
    try t.expectEqual(4, related.rows.len);
    var some = try Links.loadWhere(db, gpa, d, .{ .parents = .{ .filters = &.{.{ .field = .id, .op = .gte }}, .bind_limit = true }, .children = .{ .filters = &.{.{ .field = .id, .op = .lt }} } }, .{ 70, 2, 1000 });
    defer some.deinit();
    try t.expect(some.rows.len == 2 and some.rows[0].parent.id == 70);
    for (0..4) |fail_index| {
        var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = fail_index });
        if (db.fetchAll(failing.allocator(), Page, .{ 70, 10 })) |ok| {
            var result = ok;
            result.deinit();
        } else |err| try t.expectEqual(error.OutOfMemory, err);
        try t.expect(db.healthy());
    }
    try t.expectEqual(3, try db.run(Statement(d, "DELETE FROM native_items WHERE id >= 70", void), .{}));
}

fn returning(gpa: std.mem.Allocator, db: anytype) !void {
    const Add = Items.returning(Items.insertMany(.postgres, 2), &.{ .id, .name });
    var added = try db.fetchAll(gpa, Add, .{ 80, "x", 81, "y" });
    defer added.deinit();
    try t.expectEqual(2, added.rows.len);
    try t.expectEqualStrings("y", added.rows[1].name);
    const Rename = Items.returning(Items.update(.postgres, .name, .id), &.{.name});
    var changed = try db.fetchOne(gpa, Rename, .{ "z", 80 });
    defer changed.deinit();
    try t.expectEqualStrings("z", changed.first().?.name);
    try t.expectError(error.UniqueViolation, db.fetchAll(gpa, Add, .{ 82, "x", 81, "y" }));
    const Remove = Items.returning(Items.delete(.postgres, .id), &.{.id});
    var rows: [1]Remove.Row = undefined;
    for ([_]i64{ 80, 81 }) |id| try t.expectEqual(id, (try db.fetchInto(Remove, .{id}, &rows, &.{}))[0].id);
    try t.expectEqual(0, (try db.fetchInto(Remove, .{80}, &rows, &.{})).len);
}

/// A result too long to skip closes the session instead of reading it all.
fn drained(comptime d: orm.Dialect, c: orm.Native.Config) !void {
    const db = try orm.Native.Client(d).open(c);
    defer db.close();
    const Many = Statement(d, if (d == .postgres)
        "SELECT repeat('x', 1000) AS v FROM generate_series(1, 5000)"
    else
        "SELECT REPEAT('x', 1000) AS v FROM information_schema.columns a CROSS JOIN information_schema.columns b LIMIT 5000", struct { v: []const u8 });
    var rows: [1]Many.Row = undefined;
    var text: [1000]u8 = undefined;
    try t.expectError(error.RowBufferTooSmall, db.fetchInto(Many, .{}, &rows, &text));
    try t.expect(!db.healthy());
    try t.expectError(error.ConnectionLost, db.fetchInto(Many, .{}, &rows, &text));
}
