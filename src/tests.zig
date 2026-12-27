const std = @import("std");
const orm = @import("root.zig");
const U = orm.Model("users", struct { id: i64, name: []const u8, age: ?i64 });
const t = std.testing;
test "dialect quoting and parameter order" {
    try t.expectEqualStrings("UPDATE \"users\" SET \"name\" = $1 WHERE \"id\" = $2", U.update(.postgres, .name, .id).sql);
    inline for (.{ orm.Dialect.mysql, orm.Dialect.mariadb }) |d| try t.expectEqualStrings("SELECT `name` FROM `users` WHERE `id` = ?", U.select(d, &.{.name}, .id).sql);
}
test "bound text, null projection, update and delete" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE users(id INTEGER PRIMARY KEY,name TEXT NOT NULL,age INTEGER)");
    const hostile = "O'Brien'); DROP TABLE users;--";
    try t.expectEqual(@as(usize, 1), try db.run(U.insert(.sqlite), .{ 1, hostile, null }));
    const Find = U.select(.sqlite, &.{ .age, .name }, .id);
    try t.expect(!@hasField(Find.Row, "id"));
    {
        var rows = try db.query(Find, .{1});
        defer rows.close();
        const row = (try rows.next()).?;
        try t.expectEqualStrings(hostile, row.name);
        try t.expect(row.age == null);
        try t.expect(try rows.next() == null);
    }
    try t.expectEqual(@as(usize, 1), try db.run(U.update(.sqlite, .age, .id), .{ 42, 1 }));
    {
        var rows = try db.query(Find, .{1});
        defer rows.close();
        try t.expectEqual(@as(?i64, 42), (try rows.next()).?.age);
    }
    try t.expectEqual(@as(usize, 1), try db.run(U.delete(.sqlite, .id), .{1}));
    try t.expectEqual(@as(usize, 0), try db.run(U.delete(.sqlite, .id), .{1}));
}

test "null predicates skip slots and OR returns the highest matching id" {
    const options = U.Options{ .filters = &.{ .{ .field = .id, .op = .lt }, .{ .field = .age, .op = .is_null }, .{ .field = .age, .op = .gte } }, .combine = .any, .order_by = .id, .direction = .desc, .limit = 1 };
    try t.expectEqualStrings("SELECT \"id\" FROM \"users\" WHERE \"id\" < $1 OR \"age\" IS NULL OR \"age\" >= $2 ORDER BY \"id\" DESC LIMIT 1", U.find(.postgres, &.{.id}, options).sql);
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE users(id INTEGER,name TEXT,age INTEGER); INSERT INTO users VALUES(1,'a',45),(2,'b',NULL),(3,'c',12)");
    var rows = try db.query(U.find(.sqlite, &.{.id}, options), .{ 2, 40 });
    defer rows.close();
    try t.expectEqual(@as(i64, 2), (try rows.next()).?.id);
    try t.expect(try rows.next() == null);
}

test "fetchInto owns text after close and rejects partial results" {
    const People = orm.Model("people", struct { id: i64, name: []const u8, alias: ?[]const u8 });
    const List = People.find(.sqlite, &.{ .id, .name, .alias }, .{ .order_by = .id });
    var rows: [2]List.Row = undefined;
    var text: [6]u8 = undefined;
    const result = blk: {
        const db = try orm.Db.open(":memory:");
        defer db.close();
        try db.exec("CREATE TABLE people(id INTEGER,name TEXT,alias TEXT)");
        try t.expectEqual(0, (try db.fetchInto(List, .{}, rows[0..0], text[0..0])).len);
        _ = try db.run(People.insert(.sqlite), .{ 1, "a\x00b", null });
        _ = try db.run(People.insert(.sqlite), .{ 2, "", "별" });
        try t.expectError(error.RowBufferTooSmall, db.fetchInto(List, .{}, rows[0..1], &text));
        try t.expectError(error.TextBufferTooSmall, db.fetchInto(List, .{}, &rows, text[0..5]));
        break :blk try db.fetchInto(List, .{}, &rows, &text);
    };
    try t.expectEqual(2, result.len);
    try t.expectEqualStrings("a\x00b", result[0].name);
    try t.expect(result[0].alias == null);
    try t.expectEqualStrings("", result[1].name);
    try t.expectEqualStrings("별", result[1].alias.?);
    try t.expect(result[1].alias.?.ptr == text[3..].ptr);
}

test "count preserves OR and null filters, ignores pagination and returns zero" {
    const options = U.Options{ .filters = &.{ .{ .field = .age, .op = .is_null }, .{ .field = .id, .op = .gt } }, .combine = .any, .order_by = .name, .limit = 1 };
    try t.expectEqualStrings("SELECT COUNT(*) AS \"total\" FROM \"users\" WHERE \"age\" IS NULL OR \"id\" > $1", U.count(.postgres, options).sql);
    inline for (.{ orm.Dialect.mysql, orm.Dialect.mariadb }) |d| try t.expectEqualStrings("SELECT COUNT(*) AS `total` FROM `users`", U.count(d, .{}).sql);
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE users(id INTEGER,name TEXT,age INTEGER)");
    const Count = U.count(.sqlite, options);
    {
        var rows = try db.query(Count, .{2});
        defer rows.close();
        try t.expectEqual(0, (try rows.next()).?.total);
        try t.expect(try rows.next() == null);
    }
    try db.exec("INSERT INTO users VALUES(1,'a',NULL),(2,'b',20),(3,'c',30)");
    var rows = try db.query(Count, .{2});
    defer rows.close();
    try t.expectEqual(2, (try rows.next()).?.total);
}

test "duplicate update takes a separate typed value after insert fields" {
    inline for (.{ orm.Dialect.mysql, orm.Dialect.mariadb }) |d| {
        const P = U.onDuplicateUpdate(d, .age);
        try t.expectEqualStrings("INSERT INTO `users` (`id`, `name`, `age`) VALUES (?, ?, ?) ON DUPLICATE KEY UPDATE `age` = ?", P.sql);
        try t.expect(P.Args == @Tuple(&.{ i64, []const u8, ?i64, ?i64 }));
    }
}

test "composite conflict target preserves other rows and unrelated unique constraints" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE users(id INTEGER,name TEXT,age INTEGER UNIQUE,PRIMARY KEY(id,name))");
    const up = U.onConflict(.sqlite, &.{ .id, .name }, &.{.age});
    const skip = U.onConflict(.sqlite, &.{ .id, .name }, &.{});
    try t.expectEqual(1, try db.run(up, .{ 1, "a", 20 }));
    try t.expectEqual(1, try db.run(up, .{ 1, "b", 30 }));
    try t.expectEqual(0, try db.run(skip, .{ 1, "a", 99 }));
    try t.expectError(error.UniqueViolation, db.run(skip, .{ 2, "c", 20 }));
    try t.expectEqual(1, try db.run(up, .{ 1, "a", null }));
    var rows = try db.query(U.find(.sqlite, &.{.age}, .{ .order_by = .name }), .{});
    defer rows.close();
    try t.expect((try rows.next()).?.age == null);
    try t.expectEqual(@as(?i64, 30), (try rows.next()).?.age);
    try t.expect(try rows.next() == null);
}

test "ordered pages use a second field for ties and keep the full count" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE users(id INTEGER,name TEXT,age INTEGER); INSERT INTO users VALUES(1,'a',10),(3,'a',10),(2,'a',10),(4,'b',10)");
    const options = U.Options{ .order_by = .name, .tie_breaker = .id, .direction = .desc, .limit = 2, .offset = 2 };
    inline for (.{ orm.Dialect.mysql, orm.Dialect.mariadb }) |d| try t.expectEqualStrings("SELECT `id` FROM `users` ORDER BY `name` DESC, `id` DESC LIMIT 2 OFFSET 2", U.find(d, &.{.id}, options).sql);
    var rows = try db.query(U.find(.sqlite, &.{.id}, options), .{});
    defer rows.close();
    try t.expectEqual(2, (try rows.next()).?.id);
    try t.expectEqual(1, (try rows.next()).?.id);
    try t.expect(try rows.next() == null);
    var total = try db.query(U.count(.sqlite, options), .{});
    defer total.close();
    try t.expectEqual(4, (try total.next()).?.total);
}

test "inner self join uses distinct aliases and preserves right nullability" {
    const Staff = orm.Model("staff", struct { id: i64, manager: ?i64 });
    const Query = Staff.join(.sqlite, Staff, .inner, .manager, .id, &.{.id}, &.{ .id, .manager });
    try t.expect(@FieldType(Query.Row, "right_id") == i64);
    try t.expect(@FieldType(Query.Row, "right_manager") == ?i64);
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE staff(id INTEGER,manager INTEGER); INSERT INTO staff VALUES(1,NULL),(2,1),(3,99)");
    var rows = try db.query(Query, .{});
    defer rows.close();
    const row = (try rows.next()).?;
    try t.expect(row.left_id == 2 and row.right_id == 1 and row.right_manager == null);
    try t.expect(try rows.next() == null);
}

test "generated table enforces composite uniqueness and required fields" {
    const M = orm.Model("order", struct { id: i64, part: i64, active: bool, price: ?f64, note: ?[]const u8 });
    const db = try orm.Db.open(":memory:");
    defer db.close();
    const Create = M.createTable(.sqlite, .{ .primary_key = &.{ .id, .part } });
    _ = try db.run(Create, .{});
    try t.expectError(error.PrepareFailed, db.run(Create, .{}));
    _ = try db.run(M.insert(.sqlite), .{ 1, 1, false, null, null });
    _ = try db.run(M.insert(.sqlite), .{ 1, 2, true, 3.5, "ok" });
    try t.expectError(error.UniqueViolation, db.run(M.insert(.sqlite), .{ 1, 1, true, 0, null }));
    try t.expectError(error.NotNullViolation, db.exec("INSERT INTO \"order\" (id,part) VALUES (2,3)"));
    var rows = try db.query(M.find(.sqlite, &.{ .price, .active }, .{ .order_by = .part }), .{});
    defer rows.close();
    try t.expect((try rows.next()).?.price == null);
    const row = (try rows.next()).?;
    try t.expect(row.active and row.price == 3.5);
}

test "nullable migration quotes reserved words and preserves existing rows" {
    const Old = orm.Model("order", struct { id: i64 });
    const New = orm.Model("order", struct { id: i64, select: ?f64 });
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(Old.createTable(.sqlite, .{}), .{});
    _ = try db.run(Old.insert(.sqlite), .{7});
    _ = try db.run(New.addColumnFrom(.sqlite, Old), .{});
    var rows = try db.query(New.select(.sqlite, &.{.select}, .id), .{7});
    defer rows.close();
    try t.expect((try rows.next()).?.select == null);
}

test "SQLite inspects stored columns independent of order and detects drift" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try t.expectError(error.NoVisibleColumns, db.checkColumns(U));
    try db.exec("CREATE TABLE users(age BIGINT, name TEXT NOT NULL, id BIGINT NOT NULL, extra TEXT GENERATED ALWAYS AS (name))");
    try db.checkColumns(U);
    try t.expectError(error.MissingColumn, db.checkColumns(orm.Model("users", struct { id: i64, name: []const u8, age: ?i64, bio: ?[]const u8 })));
    try t.expectError(error.UnexpectedColumn, db.checkColumns(orm.Model("users", struct { id: i64, name: []const u8 })));
    try t.expectError(error.DeclaredTypeMismatch, db.checkColumns(orm.Model("users", struct { id: i64, name: []const u8, age: ?f64 })));
    try t.expectError(error.NullabilityMismatch, db.checkColumns(orm.Model("users", struct { id: i64, name: []const u8, age: i64 })));
}

test "checked SELECT infers fields, parameter ordering and dialect markers" {
    const Find = U.checkedSelect(.postgres, "select name,age\nFROM users WHERE name<>? and age <= ? ");
    try t.expectEqualStrings("SELECT \"name\", \"age\" FROM \"users\" WHERE \"name\" <> $1 AND \"age\" <= $2", Find.sql);
    try t.expect(Find.Args == @Tuple(&.{ []const u8, i64 }));
    try t.expect(!@hasField(Find.Row, "id") and @FieldType(Find.Row, "age") == ?i64);
    const All = U.checkedSelect(.mysql, "SELECT id FROM users");
    try t.expectEqualStrings("SELECT `id` FROM `users`", All.sql);
}

test "checked null predicates preserve placeholder order" {
    const Q = U.checkedSelect(.postgres, "SELECT id FROM users WHERE age is not null AND name=? AND age>=?");
    try t.expectEqualStrings("SELECT \"id\" FROM \"users\" WHERE \"age\" IS NOT NULL AND \"name\" = $1 AND \"age\" >= $2", Q.sql);
    try t.expect(Q.Args == @Tuple(&.{ []const u8, i64 }));
    const NoArgs = U.checkedSelect(.sqlite, "SELECT id FROM users WHERE age is null");
    try t.expect(NoArgs.Args == @Tuple(&.{}));
}

test "nested checked filters preserve precedence and placeholder order" {
    const Grouped = U.checkedSelect(.postgres, "SELECT id FROM users WHERE ((age IS NULL OR name=?) AND id<>?) OR age>?");
    try t.expectEqualStrings("SELECT \"id\" FROM \"users\" WHERE ((\"age\" IS NULL OR \"name\" = $1) AND \"id\" <> $2) OR \"age\" > $3", Grouped.sql);
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE users(id INTEGER,name TEXT,age INTEGER); INSERT INTO users VALUES(1,'a',NULL),(2,'b',21)");
    const Flat = U.checkedSelect(.sqlite, "SELECT id FROM users WHERE age IS NULL OR name=? AND id<>?");
    var rows = try db.query(Flat, .{ "b", 1 });
    defer rows.close();
    try t.expect(try rows.next() != null);
    try t.expect(try rows.next() != null);
    try t.expect(try rows.next() == null);
}

test "checked pagination validates order fields without changing the projection or bindings" {
    const Page = U.checkedSelect(.postgres, "SELECT name FROM users WHERE (age IS NULL OR age >= ?) order by id desc limit 10 offset 5");
    try t.expectEqualStrings("SELECT \"name\" FROM \"users\" WHERE (\"age\" IS NULL OR \"age\" >= $1) ORDER BY \"id\" DESC LIMIT 10 OFFSET 5", Page.sql);
    try t.expect(!@hasField(Page.Row, "id") and Page.Args == @Tuple(&.{i64}));
    const Empty = U.checkedSelect(.sqlite, "SELECT name FROM users ORDER BY name ASC LIMIT 0");
    try t.expectEqualStrings("SELECT \"name\" FROM \"users\" ORDER BY \"name\" ASC LIMIT 0", Empty.sql);
}

test "page parameters follow filter values and do not enter counts" {
    const options = U.Options{ .filters = &.{ .{ .field = .age, .op = .is_null }, .{ .field = .id } }, .order_by = .id, .bind_limit = true, .bind_offset = true };
    const Page = U.find(.postgres, &.{.name}, options);
    try t.expectEqualStrings("SELECT \"name\" FROM \"users\" WHERE \"age\" IS NULL AND \"id\" = $1 ORDER BY \"id\" ASC LIMIT $2 OFFSET $3", Page.sql);
    try t.expect(Page.Args == @Tuple(&.{ i64, u32, u32 }));
    try t.expect(U.count(.postgres, options).Args == @Tuple(&.{i64}));
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE users(id INTEGER); INSERT INTO users VALUES(1),(2)");
    const Q = U.checkedSelect(.sqlite, "SELECT id FROM users ORDER BY id LIMIT 1 OFFSET ?");
    for ([_]u32{ 0, 1, 4294967295 }) |offset| {
        var rows = try db.query(Q, .{offset});
        defer rows.close();
        if (offset < 2) try t.expectEqual(@as(i64, offset) + 1, (try rows.next()).?.id);
        try t.expect(try rows.next() == null);
    }
}

test "multi-row insert numbers parameters across rows and rolls back a duplicate" {
    const Batch = U.insertMany(.postgres, 2);
    try t.expectEqualStrings("INSERT INTO \"users\" (\"id\", \"name\", \"age\") VALUES ($1, $2, $3), ($4, $5, $6)", Batch.sql);
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(U.createTable(.sqlite, .{ .primary_key = &.{.id} }), .{});
    const Add = U.insertMany(.sqlite, 2);
    try t.expectError(error.UniqueViolation, db.run(Add, .{ 1, "Ada", null, 1, "Grace", 42 }));
    try t.expectEqual(2, try db.run(Add, .{ 1, "Ada", null, 2, "Grace", 42 }));
    var rows = try db.query(U.select(.sqlite, &.{ .age, .name }, .id), .{2});
    defer rows.close();
    const row = (try rows.next()).?;
    try t.expectEqualStrings("Grace", row.name);
    try t.expectEqual(@as(?i64, 42), row.age);
}

test "composite writes preserve adjacent records and allow setting NULL" {
    const M = orm.Model("events", struct { tenant: i64, id: i64, label: []const u8, note: ?i64 });
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(M.createTable(.sqlite, .{ .primary_key = &.{ .tenant, .id } }), .{});
    _ = try db.run(M.insertMany(.sqlite, 2), .{ 1, 7, "one", 4, 2, 7, "two", 5 });
    const Set = M.updateFields(.sqlite, &.{ .note, .label }, &.{ .tenant, .id });
    try t.expectEqual(1, try db.run(Set, .{ null, "changed", 1, 7 }));
    try t.expectEqual(1, try db.run(M.deleteBy(.sqlite, &.{ .id, .tenant }), .{ 7, 2 }));
    var rows = try db.query(M.select(.sqlite, &.{ .note, .label }, .id), .{7});
    defer rows.close();
    const row = (try rows.next()).?;
    try t.expect(row.note == null);
    try t.expectEqualStrings("changed", row.label);
    try t.expect(try rows.next() == null);
}

test "unique index enforces the whole pair and quotes reserved identifiers" {
    const M = orm.Model("order", struct { tenant: i64, select: i64 });
    const Unique = M.createIndex(.sqlite, "group", &.{ .{ .field = .tenant }, .{ .field = .select, .direction = .desc } }, .{ .unique = true });
    try t.expectEqualStrings("CREATE UNIQUE INDEX \"group\" ON \"order\" (\"tenant\" ASC, \"select\" DESC)", Unique.sql);
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(M.createTable(.sqlite, .{}), .{});
    _ = try db.run(Unique, .{});
    _ = try db.run(M.insertMany(.sqlite, 2), .{ 1, 7, 2, 7 });
    try t.expectError(error.UniqueViolation, db.run(M.insert(.sqlite), .{ 1, 7 }));
}

test "text prefix belongs to the specified index column before its direction" {
    const Tags = orm.Model("tags", struct { id: i64, label: ?[]const u8 });
    inline for (.{ orm.Dialect.mysql, orm.Dialect.mariadb }) |d| {
        const Index = Tags.createIndex(d, "by_label", &.{ .{ .field = .id }, .{ .field = .label, .prefix = 64, .direction = .desc } }, .{});
        try t.expectEqualStrings("CREATE INDEX `by_label` ON `tags` (`id` ASC, `label`(64) DESC)", Index.sql);
    }
}

test "DuckDB schema generation uses canonical VARCHAR for nullable text" {
    const Notes = orm.Model("notes", struct { id: i64, body: ?[]const u8 });
    try t.expectEqualStrings("CREATE TABLE \"notes\" (\"id\" BIGINT NOT NULL, \"body\" VARCHAR NULL)", Notes.createTable(.duckdb, .{}).sql);
    try t.expectEqualStrings("TEXT", Notes.columnType(.sqlite, "body"));
}

test "batch conflicts keep continuous parameter numbers and reuse insert arguments" {
    const Save = U.onConflictMany(.postgres, 2, &.{.id}, &.{.age});
    try t.expect(Save.Args == U.insertMany(.postgres, 2).Args);
    try t.expectEqualStrings("INSERT INTO \"users\" (\"id\", \"name\", \"age\") VALUES ($1, $2, $3), ($4, $5, $6) ON CONFLICT (\"id\") DO UPDATE SET \"age\" = excluded.\"age\"", Save.sql);
}

test "duplicate batches keep incoming values distinct from a same-named table" {
    const M = orm.Model("incoming", struct { id: i64, name: []const u8, age: ?i64 });
    const Save = M.onDuplicateMany(.mysql, 2, &.{ .name, .age });
    try t.expect(Save.Args == M.insertMany(.mysql, 2).Args);
    try t.expect(std.mem.endsWith(u8, Save.sql, "AS `incoming_row` ON DUPLICATE KEY UPDATE `name` = `incoming_row`.`name`, `age` = `incoming_row`.`age`"));
    try t.expect(std.mem.endsWith(u8, M.onDuplicateMany(.mariadb, 2, &.{.age}).sql, "ON DUPLICATE KEY UPDATE `age` = VALUES(`age`)"));
}

test "SQLite schema drift cannot turn a missing text filter into a mass update or delete" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE users(id BIGINT NOT NULL, age BIGINT); INSERT INTO users VALUES (1,10),(2,20),(3,30)");
    // On DQS-enabled builds the missing identifier "name" can become the literal 'name'.
    try t.expectError(error.SchemaMismatch, db.run(U.delete(.sqlite, .name), .{"name"}));
    try t.expectError(error.SchemaMismatch, db.run(U.update(.sqlite, .age, .name), .{ 99, "name" }));
    try t.expectError(error.SchemaMismatch, db.query(U.select(.sqlite, &.{.name}, .id), .{1}));
    try t.expectError(error.SchemaMismatch, db.exec("CREATE INDEX by_name ON users(\"name\")"));
    var rows = try db.query(U.find(.sqlite, &.{ .id, .age }, .{ .order_by = .id }), .{});
    defer rows.close();
    for (1..4) |i| {
        const row = (try rows.next()).?;
        try t.expectEqual(@as(i64, @intCast(i)), row.id);
        try t.expectEqual(@as(i64, @intCast(i * 10)), row.age.?);
    }
    try t.expect(try rows.next() == null);
}

test "SQLite diagnostics preserve extended codes after statement cleanup" {
    var diagnostic: orm.Diagnostic = .{};
    var db = try orm.Db.open(":memory:");
    defer db.close();
    db.diagnostic = &diagnostic;
    try db.exec("CREATE TABLE users(id BIGINT PRIMARY KEY, name TEXT NOT NULL, age BIGINT CHECK(age > 0))");
    const insert = U.insert(.sqlite);
    _ = try db.run(insert, .{ 1, "Ada", 1 });
    try t.expectError(error.UniqueViolation, db.run(insert, .{ 1, "Bob", 2 }));
    try t.expectEqual(1555, diagnostic.code.?.sqlite);
    try t.expect(std.mem.find(u8, diagnostic.message(), "users.id") != null);
    try t.expectError(error.CheckViolation, db.run(insert, .{ 2, "Bob", -1 }));
    try t.expectEqual(275, diagnostic.code.?.sqlite);
    try t.expectError(error.SchemaMismatch, db.exec("SELECT * FROM missing"));
    const Truncated = struct {
        pub const Args = struct {};
        pub const sql = "DELETE FROM users\x00 WHERE id=0";
    };
    try t.expectError(error.InvalidSql, db.exec(Truncated.sql));
    try t.expectError(error.InvalidSql, db.run(Truncated, .{}));
    var rows = try db.query(U.select(.sqlite, &.{.name}, .id), .{1});
    defer rows.close();
    try t.expectEqualStrings("Ada", (try rows.next()).?.name);
}

test "owned fetch copies nullable text across steps and connection close" {
    const M = orm.Model("people", struct { id: i64, label: ?[]const u8 });
    const List = M.find(.sqlite, &.{ .id, .label }, .{ .order_by = .id });
    var all = blk: {
        const db = try orm.Db.open(":memory:");
        defer db.close();
        try db.exec("CREATE TABLE people(id INTEGER,label TEXT); INSERT INTO people VALUES(1,'one'),(2,NULL),(3,'three')");
        var first = try db.fetchOne(t.allocator, List, .{});
        defer first.deinit();
        try t.expectEqual(1, first.rows.len);
        try t.expectEqualStrings("one", first.rows[0].label.?);
        var missing = try db.fetchOne(t.allocator, M.select(.sqlite, &.{.label}, .id), .{4});
        defer missing.deinit();
        try t.expectEqual(0, missing.rows.len);
        break :blk try db.fetchAll(t.allocator, List, .{});
    };
    defer all.deinit();
    try t.expectEqual(3, all.rows.len);
    try t.expectEqualStrings("one", all.rows[0].label.?);
    try t.expect(all.rows[1].label == null);
    try t.expectEqualStrings("three", all.rows[2].label.?);
}

test "SQLite identity returning and binary and temporal round trip" {
    const M = orm.Model("files", struct { id: i64, uuid: orm.Uuid, data: ?orm.Blob, date: orm.Date, time: orm.Timestamp });
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(M.createTable(.sqlite, .{ .identity = .id }), .{});
    try db.checkColumns(M);
    const Add = M.returning(M.insertGenerated(.sqlite, .id), &.{ .id, .uuid, .data, .date, .time });
    const uuid: orm.Uuid = @splat(127);
    var result = try db.fetchAll(t.allocator, Add, .{ uuid, .{ .bytes = "a\x00b" }, .{ .days_since_epoch = -1 }, .{ .unix_micros = 42 } });
    defer result.deinit();
    const r = result.rows[0];
    try t.expectEqual(1, r.id);
    try t.expectEqualSlices(u8, &uuid, &r.uuid);
    try t.expectEqualStrings("a\x00b", r.data.?.bytes);
    try t.expect(r.date.days_since_epoch == -1 and r.time.unix_micros == 42);
}

test "migration rollback, replay, timeout, trace and reusable writes" {
    const Trace = struct {
        var inserts: usize = 0;
        fn log(sql: []const u8) void {
            if (std.mem.eql(u8, sql, U.insert(.sqlite).sql)) inserts += 1;
        }
    };
    var db = try orm.Db.open(":memory:");
    defer db.close();
    db.trace = Trace.log;
    try db.busyTimeout(500);
    const create = "CREATE TABLE users(id INTEGER PRIMARY KEY,name TEXT,age INTEGER)";
    try t.expectError(error.SchemaMismatch, db.migrate(&.{ create, "INSERT INTO missing VALUES(1)" }));
    try db.migrate(&.{create});
    try db.migrate(&.{create});
    try t.expectError(error.InvalidVersion, db.migrate(&.{}));
    const add = try db.prepareWrite(U.insert(.sqlite));
    defer add.close();
    _ = try add.run(.{ 1, "one", 1 });
    try t.expectError(error.UniqueViolation, add.run(.{ 1, "again", 3 }));
    _ = try add.run(.{ 2, "two", null });
    try t.expectEqual(3, Trace.inserts);
}

test "pool releases on callback failure and rejects exhaustion" {
    const Pool = orm.Pool(orm.Db, 1);
    var pool = try Pool.init(":memory:");
    defer pool.deinit();
    const Work = struct {
        fn ok(db: orm.Db, _: void) !void {
            try db.exec("SELECT 1");
        }
        fn fail(_: orm.Db, p: *Pool) !void {
            try t.expectError(error.PoolExhausted, p.withConnection({}, ok));
            return error.Cancelled;
        }
    };
    try t.expectError(error.Cancelled, pool.withConnection(&pool, Work.fail));
    try pool.withConnection({}, Work.ok);
}

test "concurrent workers share two pooled connections without overlapping use" {
    const Pool = orm.Pool(orm.Db, 2);
    const Work = struct {
        pool: *Pool,
        done: usize = 0,
        fn query(db: orm.Db, _: void) !void {
            try db.exec("BEGIN; SELECT 1; COMMIT");
        }
        fn worker(self: *@This()) void {
            while (self.done < 1000) {
                self.pool.withConnection({}, query) catch |err| {
                    if (err != error.PoolExhausted) return;
                    std.Thread.yield() catch {};
                    continue;
                };
                self.done += 1;
            }
        }
    };
    var pool = try Pool.init(":memory:");
    defer pool.deinit();
    var jobs: [4]Work = undefined;
    var threads: [4]std.Thread = undefined;
    var started: usize = 0;
    {
        defer for (threads[0..started]) |thread| thread.join();
        for (&jobs, &threads) |*job, *thread| {
            job.* = .{ .pool = &pool };
            thread.* = try std.Thread.spawn(.{}, Work.worker, .{job});
            started += 1;
        }
    }
    for (jobs) |job| try t.expectEqual(1000, job.done);
}

test "owned reads release partial results on allocator failure" {
    const Work = struct {
        fn read(a: std.mem.Allocator, db: orm.Db) !void {
            var result = try db.fetchAll(a, U.find(.sqlite, &.{.name}, .{}), .{});
            defer result.deinit();
            try t.expectEqual(100, result.rows.len);
        }
    };
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE users(name TEXT); WITH RECURSIVE n(i) AS (VALUES(1) UNION ALL SELECT i+1 FROM n WHERE i<100) INSERT INTO users SELECT printf('%0100d',i) FROM n");
    try t.checkAllAllocationFailures(t.allocator, Work.read, .{db});
}

test "cached SQLite reads reset after early close, empty results and decode failures" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE users(id INTEGER,name,age INTEGER); INSERT INTO users VALUES(1,'Ada',0),(2,42,0)");
    var stmt = try db.prepareRead(U.select(.sqlite, &.{.name}, .id));
    defer stmt.close();
    for ([_]i64{ 1, 2, 3, 1 }) |id| {
        var rows = try stmt.query(.{id});
        defer rows.close();
        try t.expectError(error.CursorActive, stmt.query(.{1}));
        switch (id) {
            1 => try t.expectEqualStrings("Ada", (try rows.next()).?.name),
            2 => try t.expectError(error.ColumnType, rows.next()),
            else => try t.expect(try rows.next() == null),
        }
    }
    try t.expectError(error.ExpectedRead, db.prepareRead(U.returning(U.delete(.sqlite, .id), &.{.id})));
}

test "failed reconnect releases the slot and never calls user code on a broken session" {
    const Fake = struct {
        const Self = @This();
        pub const PoolConfig = *State;
        const State = struct { online: bool = true, opens: u32 = 0, closes: u32 = 0, calls: u32 = 0 };
        state: *State,
        pub fn open(s: *State) !Self {
            // Simulate a server whose connection limit equals the pool size.
            if (s.opens != s.closes) return error.ConnectionLimit;
            if (!s.online) return error.ConnectionFailed;
            s.opens += 1;
            return .{ .state = s };
        }
        pub fn close(db: Self) void {
            db.state.closes += 1;
        }
        pub fn healthy(_: Self) bool {
            return false;
        }
        fn work(db: Self, _: void) !void {
            db.state.calls += 1;
        }
    };
    var state: Fake.State = .{};
    {
        var pool = try orm.Pool(Fake, 1).init(&state);
        defer pool.deinit();
        state.online = false;
        try t.expectError(error.ConnectionUnavailable, pool.withConnection({}, Fake.work));
        try t.expectEqual(0, state.calls);
        try t.expectEqual(1, state.closes);
        state.online = true;
        try pool.withConnection({}, Fake.work);
    }
    try t.expectEqual(1, state.calls);
    try t.expectEqual(2, state.opens);
    try t.expectEqual(state.opens, state.closes);
}

test "pool skips a failed slot and closes only live sessions on teardown" {
    const Fake = struct {
        const Self = @This();
        pub const PoolConfig = *State;
        const State = struct { opens: usize = 0, closes: usize = 0, calls: usize = 0 };
        state: *State,
        id: usize,
        pub fn open(s: *State) !Self {
            if (s.opens == 2) return error.Offline;
            s.opens += 1;
            return .{ .state = s, .id = s.opens };
        }
        pub fn close(db: Self) void {
            db.state.closes += 1;
        }
        pub fn healthy(db: Self) bool {
            return db.id == 2;
        }
        fn work(db: Self, _: void) !void {
            try t.expectEqual(2, db.id);
            db.state.calls += 1;
        }
    };
    var state: Fake.State = .{};
    {
        var pool = try orm.Pool(Fake, 2).init(&state);
        defer pool.deinit();
        try pool.withConnection({}, Fake.work);
        try pool.withConnection({}, Fake.work);
        try t.expectEqual(1, state.closes);
    }
    try t.expectEqual(2, state.calls);
    try t.expectEqual(2, state.closes);
}

test "bounded queue times out and SQLite pool rolls back leaked transactions" {
    const Pool = orm.Pool(orm.Db, 1);
    var pool = try Pool.initManaged(t.io, ":memory:", 5);
    defer pool.deinit();
    const Work = struct {
        fn first(db: orm.Db, p: *Pool) !void {
            try db.exec("CREATE TABLE x(id INTEGER UNIQUE); BEGIN; INSERT INTO x VALUES(1)");
            try t.expectError(error.Timeout, p.withConnection({}, second));
        }
        fn second(db: orm.Db, _: void) !void {
            try db.exec("INSERT INTO x VALUES(1)");
        }
    };
    try pool.withConnection(&pool, Work.first);
    try t.expectEqual(0, pool.stats().waiting);
    try t.expectEqual(1, pool.stats().rejected);
    try pool.withConnection({}, Work.second);
    try t.expectEqual(2, pool.stats().acquired);
}

test "batch respects the live limit and rolls back earlier chunks" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(U.createTable(.sqlite, .{ .primary_key = &.{.id} }), .{});
    const C = struct {
        extern fn sqlite3_limit(*@import("c.zig").sqlite3, c_int, c_int) c_int;
    };
    _ = C.sqlite3_limit(db.handle, 9, 6);
    var items = [_]U.Row{ .{ .id = 1, .name = "a", .age = null }, .{ .id = 2, .name = "b", .age = null }, .{ .id = 1, .name = "c", .age = null } };
    try t.expectError(error.UniqueViolation, U.insertBatched(db, .sqlite, &items));
    items[2].id = 3;
    try U.insertBatched(db, .sqlite, &items);
}

test "IN BETWEEN LIKE number parameters continuously" {
    const P = U.find(.postgres, &.{.id}, .{ .filters = &.{ .{ .field = .id, .op = .in_list, .list_size = 2 }, .{ .field = .age, .op = .between }, .{ .field = .name, .op = .like } } });
    try t.expectEqualStrings("SELECT \"id\" FROM \"users\" WHERE \"id\" IN ($1, $2) AND \"age\" BETWEEN $3 AND $4 AND \"name\" LIKE $5", P.sql);
}

test "relation loading runs exactly one query and retains empty parents" {
    const Trace = struct {
        var reads: usize = 0;
        fn count(sql: []const u8) void {
            if (std.mem.startsWith(u8, sql, "SELECT ")) reads += 1;
        }
    };
    var db = try orm.Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE users(id INTEGER PRIMARY KEY,name TEXT, age INTEGER); CREATE TABLE messages(id INTEGER,owner INTEGER,body TEXT); INSERT INTO users VALUES(1,'Ada',NULL),(2,'Ben',NULL); INSERT INTO messages VALUES(1,1,'first'),(2,1,'second')");
    db.trace = Trace.count;
    const Messages = orm.Model("messages", struct { id: i64, owner: i64, body: []const u8 });
    var result = try orm.Relation(U, .id, Messages, .owner, .many).load(db, t.allocator, .sqlite);
    defer result.deinit();
    try t.expectEqual(1, Trace.reads);
    try t.expectEqual(2, result.rows[0].children.len);
    try t.expectEqual(0, result.rows[1].children.len);
    try t.expectEqualStrings("Ada", result.rows[0].parent.name);
}

test "dynamic filters skip absent values and keep parameters bound" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(U.createTable(.sqlite, .{}), .{});
    _ = try db.run(U.insertMany(.sqlite, 2), .{ 1, "Ada", 10, 2, "Grace", 20 });
    const Case = struct { min: ?i64, pattern: ?[]const u8, n: usize };
    for ([_]Case{ .{ .min = null, .pattern = null, .n = 2 }, .{ .min = 15, .pattern = null, .n = 1 }, .{ .min = null, .pattern = "A%", .n = 1 }, .{ .min = 15, .pattern = "A%", .n = 0 }, .{ .min = null, .pattern = "' OR 1=1 --", .n = 0 } }) |c| {
        var result = try U.search(db, t.allocator, .sqlite, &.{.name}, .{ .filters = &.{ .{ .field = .age, .op = .gte }, .{ .field = .name, .op = .like } }, .limit = 10 }, .{ c.min, c.pattern });
        defer result.deinit();
        try t.expectEqual(c.n, result.rows.len);
    }
}

test "OTLP observes cursor lifetime and errors without SQL or bind values" {
    const Capture = struct {
        var event: orm.Observer.Event = undefined;
        var calls: usize = 0;
        fn record(_: ?*anyopaque, e: orm.Observer.Event) void {
            event = e;
            calls += 1;
        }
    };
    const observer = orm.Observer{ .io = t.io, .emit = Capture.record };
    var db = try orm.Db.open(":memory:");
    defer db.close();
    db.observer = &observer;
    try db.exec("CREATE TABLE users(id INTEGER PRIMARY KEY,name TEXT,age INTEGER)");
    _ = try db.run(U.insert(.sqlite), .{ 1, "secret", null });
    try t.expectError(error.UniqueViolation, db.run(U.insert(.sqlite), .{ 1, "secret", null }));
    try t.expect(Capture.event.failed);
    var cached = try db.prepareRead(U.select(.sqlite, &.{.name}, .id));
    defer cached.close();
    var rows = try cached.query(.{1});
    _ = try rows.next();
    try t.expectEqual(2, Capture.calls);
    rows.close();
    try t.expectEqual(3, Capture.calls);
    const json = try Capture.event.otlp(t.io, t.allocator);
    defer t.allocator.free(json);
    try t.expect(std.mem.find(u8, json, "secret") == null and std.mem.find(u8, json, "SELECT") != null);
    try t.expect(std.mem.find(u8, json, "users") == null);
    const parsed = try std.json.parseFromSlice(std.json.Value, t.allocator, json, .{});
    defer parsed.deinit();
}

test "fuzz SQLite text binding round trips arbitrary bytes" {
    const Work = struct {
        fn check(_: void, smith: *std.testing.Smith) !void {
            var buf: [512]u8 = undefined;
            const input = buf[0..smith.slice(&buf)];
            const db = try orm.Db.open(":memory:");
            defer db.close();
            const Q = struct {
                pub const sql = "SELECT ?";
                pub const Args = @Tuple(&.{[]const u8});
                pub const Row = struct { data: []const u8 };
            };
            var rows = try db.query(Q, .{input});
            defer rows.close();
            try t.expectEqualStrings(input, (try rows.next()).?.data);
        }
    };
    try t.fuzz({}, Work.check, .{ .corpus = &.{ "", "\x00a\xff", "' OR 1=1 --", "한글" } });
}

test "managed pool hands a released slot to queued workers before a repeat borrower" {
    const Pool = orm.Pool(orm.Db, 1);
    const Race = struct {
        const Self = @This();
        pool: *Pool,
        threads: [3]std.Thread = undefined,
        started: usize = 0,
        order: [4]usize = @splat(99),
        next: std.atomic.Value(usize) = .init(0),

        const Request = struct { race: *Self, id: usize };
        fn record(_: orm.Db, req: Request) !void {
            const i = req.race.next.fetchAdd(1, .monotonic);
            req.race.order[i] = req.id;
        }
        fn worker(req: Request) void {
            req.race.pool.withConnection(req, record) catch return;
        }
        fn hold(_: orm.Db, self: *Self) !void {
            for (&self.threads, 0..) |*thread, i| {
                thread.* = try std.Thread.spawn(.{}, worker, .{Request{ .race = self, .id = i }});
                self.started += 1;
                const start = std.Io.Timestamp.now(t.io, .awake);
                while (self.pool.stats().waiting != self.started) {
                    if (start.durationTo(std.Io.Timestamp.now(t.io, .awake)).toMilliseconds() > 3000) return error.QueueStalled;
                    std.Thread.yield() catch {};
                }
            }
        }
    };
    var pool = try Pool.initManaged(t.io, ":memory:", 5000);
    defer pool.deinit();
    var race: Race = .{ .pool = &pool };
    {
        defer for (race.threads[0..race.started]) |thread| thread.join();
        try pool.withConnection(&race, Race.hold);
        try pool.withConnection(Race.Request{ .race = &race, .id = 3 }, Race.record);
    }
    try t.expectEqualSlices(usize, &.{ 0, 1, 2, 3 }, &race.order);
    try t.expectEqual(0, pool.stats().waiting);
    try t.expectEqual(0, pool.stats().rejected);
    try t.expectEqual(5, pool.stats().acquired);
}

test "SQLite rejects a second statement before stepping a custom plan" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE logs(id INTEGER PRIMARY KEY); INSERT INTO logs VALUES(1)");
    const Write = struct {
        pub const Args = @Tuple(&.{});
        pub const sql = "DELETE FROM logs; /* another command */ INSERT INTO logs VALUES(2)";
    };
    try t.expectError(error.MultipleStatements, db.run(Write, .{}));
    try t.expectError(error.MultipleStatements, db.prepareWrite(Write));
    const Read = struct {
        pub const Args = @Tuple(&.{});
        pub const Row = struct { id: i64 };
        pub const sql = "SELECT id FROM logs; -- note\n SELECT 2";
    };
    try t.expectError(error.MultipleStatements, db.query(Read, .{}));
    try t.expectError(error.MultipleStatements, db.prepareRead(Read));
    const Single = struct {
        pub const Args = @Tuple(&.{});
        pub const Row = struct { id: i64 };
        pub const sql = "SELECT id FROM logs WHERE ';' = ';'; ; /* ; */ -- end\n";
    };
    var rows = try db.query(Single, .{});
    defer rows.close();
    try t.expectEqual(1, (try rows.next()).?.id);
    try t.expect(try rows.next() == null);
}

test "exists uses only filter arguments and propagates missing table errors" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    const options = U.Options{ .filters = &.{ .{ .field = .name }, .{ .field = .age, .op = .between } }, .combine = .any, .order_by = .id, .bind_limit = true, .bind_offset = true };
    try t.expectError(error.SchemaMismatch, U.exists(db, .sqlite, options, .{ "Ada", 18, 24 }));
    _ = try db.run(U.createTable(.sqlite, .{}), .{});
    try t.expect(!try U.exists(db, .sqlite, .{}, .{}));
    _ = try db.run(U.insert(.sqlite), .{ 1, "Ada", null });
    try t.expect(try U.exists(db, .sqlite, options, .{ "Ada", 18, 24 }));
    try t.expect(!try U.exists(db, .sqlite, options, .{ "Grace", 18, 24 }));
    try t.expect(try U.exists(db, .sqlite, .{ .limit = 0 }, .{}));
}

test "checked list parentheses and BETWEEN do not consume logical grouping" {
    const P = U.checkedSelect(.postgres, "SELECT id FROM users WHERE (id in (?,?) OR age BETWEEN ? AND ?) AND name LIKE ? LIMIT ?");
    try t.expectEqualStrings("SELECT \"id\" FROM \"users\" WHERE (\"id\" IN ($1, $2) OR \"age\" BETWEEN $3 AND $4) AND \"name\" LIKE $5 LIMIT $6", P.sql);
    try t.expect(P.Args == @Tuple(&.{ i64, i64, i64, i64, []const u8, u32 }));
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(U.createTable(.sqlite, .{}), .{});
    _ = try db.run(U.insertMany(.sqlite, 3), .{ 1, "Ada", null, 2, "Amy", 30, 3, "Bob", 20 });
    const Q = U.checkedSelect(.sqlite, "SELECT id FROM users WHERE (age BETWEEN ? AND ? OR id IN (?)) AND name LIKE ? ORDER BY id");
    var rows = try db.query(Q, .{ 20, 30, 1, "A%" });
    defer rows.close();
    try t.expectEqual(1, (try rows.next()).?.id);
    try t.expectEqual(2, (try rows.next()).?.id);
    try t.expect(try rows.next() == null);
}

test "negated filters preserve parameter order and SQL null semantics" {
    const P = U.checkedSelect(.postgres, "SELECT id FROM users WHERE (id NOT IN (?,?) AND age not between ? AND ?) OR name NOT LIKE ?");
    try t.expectEqualStrings("SELECT \"id\" FROM \"users\" WHERE (\"id\" NOT IN ($1, $2) AND \"age\" NOT BETWEEN $3 AND $4) OR \"name\" NOT LIKE $5", P.sql);
    try t.expect(P.Args == @Tuple(&.{ i64, i64, i64, i64, []const u8 }));
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(U.createTable(.sqlite, .{}), .{});
    _ = try db.run(U.insertMany(.sqlite, 4), .{ 1, "Ada", null, 2, "Bob", 18, 3, "Cal", 25, 4, "Dan", 31 });
    const Q = U.find(.sqlite, &.{.id}, .{ .filters = &.{.{ .field = .age, .op = .between, .negate = true }} });
    var rows = try db.query(Q, .{ 18, 25 });
    defer rows.close();
    try t.expectEqual(4, (try rows.next()).?.id);
    try t.expect(try rows.next() == null);
    try t.expect(!try U.exists(db, .sqlite, .{ .filters = &.{.{ .field = .id, .op = .in_list, .list_size = 4, .negate = true }} }, .{ 1, 2, 3, 4 }));
    try t.expect(!try U.exists(db, .sqlite, .{ .filters = &.{.{ .field = .name, .op = .like, .negate = true }} }, .{"%"}));
}

test "cursor applies to the entire OR group and resumes inside duplicate sort keys" {
    const options = U.Options{ .filters = &.{ .{ .field = .age, .op = .is_null }, .{ .field = .name } }, .combine = .any, .order_by = .name, .tie_breaker = .id, .direction = .desc, .bind_after = true, .bind_limit = true };
    const Plan = U.find(.postgres, &.{.id}, options);
    try t.expectEqualStrings("SELECT \"id\" FROM \"users\" WHERE (\"age\" IS NULL OR \"name\" = $1) AND (\"name\", \"id\") < ($2, $3) ORDER BY \"name\" DESC, \"id\" DESC LIMIT $4", Plan.sql);
    try t.expect(Plan.Args == @Tuple(&.{ []const u8, []const u8, i64, u32 }));
    try t.expect(U.count(.postgres, options).Args == @Tuple(&.{[]const u8}));
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(U.createTable(.sqlite, .{}), .{});
    _ = try db.run(U.insertMany(.sqlite, 4), .{ 1, "a", null, 2, "b", 20, 3, "b", 20, 4, "c", null });
    var page = try db.query(U.find(.sqlite, &.{.id}, options), .{ "b", "b", 3, 2 });
    defer page.close();
    try t.expectEqual(2, (try page.next()).?.id);
    try t.expectEqual(1, (try page.next()).?.id);
    try t.expect(try page.next() == null);
    var last = try db.query(U.find(.sqlite, &.{.id}, .{ .order_by = .id, .limit = 1, .bind_after = true }), .{4});
    defer last.close();
    try t.expect(try last.next() == null);
}

test "SQLite DDL never inherits affected rows and triggers stay excluded" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(U.createTable(.sqlite, .{}), .{});
    try db.exec("CREATE TABLE audit(id INTEGER); CREATE TRIGGER log_user AFTER INSERT ON users BEGIN INSERT INTO audit VALUES(new.id); END;");
    try t.expectEqual(2, try db.run(U.insertMany(.sqlite, 2), .{ 1, "one", null, 2, "two", 20 }));
    const Index = U.createIndex(.sqlite, "by_name", &.{.{ .field = .name }}, .{});
    try t.expectEqual(0, try db.run(Index, .{}));
    var write = try db.prepareWrite(U.update(.sqlite, .age, .id));
    defer write.close();
    try t.expectEqual(1, try write.run(.{ 21, 2 }));
    const Other = U.createIndex(.sqlite, "by_age", &.{.{ .field = .age }}, .{});
    var ddl = try db.prepareWrite(Other);
    defer ddl.close();
    try t.expectEqual(0, try ddl.run(.{}));
    try t.expectEqual(0, try write.run(.{ 22, 99 }));
}

test "versioned updates guard composite keys and never overflow the revision" {
    const Docs = orm.Model("docs", struct { tenant: i64, id: i64, label: []const u8, note: ?i64, rev: i64 });
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(Docs.createTable(.sqlite, .{ .primary_key = &.{ .tenant, .id } }), .{});
    const max = std.math.maxInt(i64);
    _ = try db.run(Docs.insertMany(.sqlite, 2), .{ 1, 7, "first", 10, max - 1, 2, 7, "second", 20, max - 1 });
    const Save = Docs.updateVersioned(.sqlite, &.{ .label, .note }, &.{ .tenant, .id }, .rev);
    try t.expectEqual(1, try db.run(Save, .{ "new", null, 1, 7, max - 1 }));
    try t.expectEqual(0, try db.run(Save, .{ "overflow", 42, 1, 7, max }));
    try t.expectEqual(0, try db.run(Save, .{ "missing", 42, 3, 7, max - 1 }));
    var rows = try db.query(Docs.find(.sqlite, &.{ .label, .note, .rev }, .{ .order_by = .tenant }), .{});
    defer rows.close();
    const first = (try rows.next()).?;
    try t.expect(first.rev == max and first.note == null);
    try t.expectEqualStrings("new", first.label);
    const second = (try rows.next()).?;
    try t.expect(second.rev == max - 1 and second.note == 20);
    try t.expectEqualStrings("second", second.label);
}

test "versioned delete scopes composite keys and accepts the last possible revision" {
    const Docs = orm.Model("docs", struct { tenant: []const u8, id: i64, rev: i64 });
    const P = Docs.deleteVersioned(.postgres, &.{ .tenant, .id }, .rev);
    try t.expectEqualStrings("DELETE FROM \"docs\" WHERE \"tenant\" = $1 AND \"id\" = $2 AND \"rev\" = $3", P.sql);
    try t.expect(P.Args == @Tuple(&.{ []const u8, i64, i64 }));
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(Docs.createTable(.sqlite, .{ .primary_key = &.{ .tenant, .id } }), .{});
    const max = std.math.maxInt(i64);
    _ = try db.run(Docs.insertMany(.sqlite, 2), .{ "a", 7, max, "b", 7, max });
    const Remove = Docs.deleteVersioned(.sqlite, &.{ .tenant, .id }, .rev);
    try t.expectEqual(0, try db.run(Remove, .{ "a", 7, max - 1 }));
    try t.expectEqual(1, try db.run(Remove, .{ "a", 7, max }));
    try t.expect(try Docs.exists(db, .sqlite, .{ .filters = &.{.{ .field = .tenant }} }, .{"b"}));
}

test "outer rollback undoes released SQLite savepoints" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(U.createTable(.sqlite, .{}), .{});
    const Work = struct {
        fn inner(tx: orm.Db, _: void) !void {
            _ = try tx.run(U.insert(.sqlite), .{ 1, "Ada", null });
        }
        fn outer(tx: orm.Db, _: void) !void {
            try tx.savepoint("select", {}, inner);
            try t.expect(try U.exists(tx, .sqlite, .{}, .{}));
            return error.Cancelled;
        }
    };
    try t.expectError(error.Cancelled, db.transaction({}, Work.outer));
    try t.expect(!try U.exists(db, .sqlite, .{}, .{}));
}

test "runtime filters keep cursor and limit bindings after any omitted predicate" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(U.createTable(.sqlite, .{}), .{});
    _ = try db.run(U.insertMany(.sqlite, 3), .{ 1, "Ada", 12, 2, "Ada", 21, 3, "Bob", 30 });
    const options = U.Options{ .filters = &.{ .{ .field = .age, .op = .gte }, .{ .field = .name, .op = .like } }, .order_by = .name, .tie_breaker = .id, .bind_after = true, .bind_limit = true };
    const Case = struct { age: ?i64, pattern: ?[]const u8, expected: i64 };
    for ([_]Case{ .{ .age = null, .pattern = null, .expected = 2 }, .{ .age = 22, .pattern = null, .expected = 3 }, .{ .age = null, .pattern = "B%", .expected = 3 }, .{ .age = 20, .pattern = "A%", .expected = 2 } }) |c| {
        var page = try U.search(db, t.allocator, .sqlite, &.{.id}, options, .{ c.age, c.pattern, "Ada", 1, 1 });
        defer page.deinit();
        try t.expectEqual(1, page.rows.len);
        try t.expectEqual(c.expected, page.rows[0].id);
    }
}

test "distinct tuples include NULL once and count ignores pagination" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(U.createTable(.sqlite, .{}), .{});
    _ = try db.run(U.insertMany(.sqlite, 5), .{ 1, "A", null, 2, "A", null, 3, "A", 20, 4, "B", 20, 5, "C", 30 });
    const options = U.Options{ .filters = &.{.{ .field = .id, .op = .lt }}, .order_by = .name, .bind_limit = true };
    var totals = try db.query(U.countDistinct(.sqlite, &.{ .name, .age }, options), .{5});
    defer totals.close();
    try t.expectEqual(3, (try totals.next()).?.total);
    const Page = U.findDistinct(.sqlite, &.{.name}, options);
    var page = try db.query(Page, .{ 5, 2 });
    defer page.close();
    try t.expectEqualStrings("A", (try page.next()).?.name);
    try t.expectEqualStrings("B", (try page.next()).?.name);
    try t.expect(try page.next() == null);
    const P = U.checkedSelect(.postgres, "select distinct age from users where id >= ? order by age limit ?");
    try t.expect(P.Args == @Tuple(&.{ i64, u32 }));
    try t.expect(@FieldType(P.Row, "age") == ?i64);
}

test "distinct remains selectable as a model field" {
    const Flags = orm.Model("flags", struct { distinct: bool });
    const Q = Flags.checkedSelect(.sqlite, "SELECT distinct FROM flags");
    try t.expectEqualStrings("SELECT \"distinct\" FROM \"flags\"", Q.sql);
}

test "fetchInto packs nullable blobs and text into the same caller buffer" {
    const Files = orm.Model("files", struct { id: i64, data: ?orm.Blob, label: ?[]const u8 });
    const List = Files.find(.sqlite, &.{ .data, .label }, .{ .order_by = .id });
    var rows: [2]List.Row = undefined;
    var bytes: [4]u8 = undefined;
    {
        const db = try orm.Db.open(":memory:");
        defer db.close();
        try db.exec("CREATE TABLE files(id INTEGER, data BLOB, label TEXT); INSERT INTO files VALUES(1,X'00FF','a'),(2,NULL,'b')");
        try t.expectError(error.TextBufferTooSmall, db.fetchInto(List, .{}, &rows, bytes[0..3]));
        try t.expectEqual(2, (try db.fetchInto(List, .{}, &rows, &bytes)).len);
    }
    const data = rows[0].data orelse return error.MissingBlob;
    try t.expectEqualSlices(u8, &.{ 0, 255 }, data.bytes);
    try t.expectEqualStrings("a", rows[0].label orelse return error.MissingLabel);
    try t.expect(rows[1].data == null);
    try t.expectEqualStrings("b", rows[1].label orelse return error.MissingLabel);
}

test "single and multiple results clean up optional text and blobs on allocation failure" {
    const Data = orm.Model("payloads", struct { id: i64, label: ?[]const u8, bytes: ?orm.Blob });
    const Work = struct {
        fn read(a: std.mem.Allocator, db: orm.Db) !void {
            var first = try db.fetchOne(a, Data.select(.sqlite, &.{ .label, .bytes }, .id), .{1});
            defer first.deinit();
            try t.expectEqual(5000, first.first().?.bytes.?.bytes.len);
            var all = try db.fetchAll(a, Data.find(.sqlite, &.{ .label, .bytes }, .{}), .{});
            defer all.deinit();
            try t.expectEqual(2, all.rows.len);
        }
    };
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE payloads(id INTEGER, label TEXT, bytes BLOB); INSERT INTO payloads VALUES (1,'text',zeroblob(5000)), (2,NULL,NULL)");
    try t.checkAllAllocationFailures(t.allocator, Work.read, .{db});
}

const Authors = orm.Model("authors", struct { id: i64, name: ?[]const u8 });
const Books = orm.Model("books", struct { id: i64, author: i64, title: []const u8 });

test "existing joins and relations keep their SQL" {
    const Join = Authors.join(.postgres, Books, .left, .id, .author, &.{.id}, &.{.title});
    try t.expectEqualStrings("SELECT l.\"id\" AS \"left_id\", r.\"title\" AS \"right_title\" FROM \"authors\" AS l LEFT JOIN \"books\" AS r ON l.\"id\" = r.\"author\"", Join.sql);
    const All = orm.Relation(Authors, .id, Books, .author, .many).plan(.mysql);
    try t.expectEqualStrings("SELECT l.`id` AS `left_id`, l.`name` AS `left_name`, r.`id` AS `right_id`, r.`author` AS `right_author`, r.`title` AS `right_title` FROM `authors` AS l LEFT JOIN `books` AS r ON l.`id` = r.`author` ORDER BY l.`id`", All.sql);
    try t.expectEqual(0, std.meta.fieldNames(All.Args).len);
}

test "join options bind in SQL order" {
    const P = Authors.joinWhere(.postgres, Books, .left, .id, .author, &.{.id}, &.{.title}, .{
        .on = &.{ .{ .field = .title, .op = .like }, .{ .field = .id, .op = .in_list, .list_size = 2, .connector = .any } },
        .filters = &.{ .{ .left = .{ .field = .id, .op = .between, .open_groups = 1 } }, .{ .right = .{ .field = .title, .connector = .any, .close_groups = 1 } }, .{ .left = .{ .field = .name, .op = .is_null } } },
        .order_by = &.{ .{ .left = .{ .field = .name, .direction = .desc } }, .{ .right = .{ .field = .id } } },
        .bind_limit = true,
        .bind_offset = true,
    });
    try t.expectEqualStrings("SELECT l.\"id\" AS \"left_id\", r.\"title\" AS \"right_title\" FROM \"authors\" AS l LEFT JOIN \"books\" AS r ON l.\"id\" = r.\"author\" AND (r.\"title\" LIKE $1 OR r.\"id\" IN ($2, $3)) WHERE (l.\"id\" BETWEEN $4 AND $5 OR r.\"title\" = $6) AND l.\"name\" IS NULL ORDER BY l.\"name\" DESC, r.\"id\" ASC LIMIT $7 OFFSET $8", P.sql);
    try t.expect(P.Args == @Tuple(&.{ []const u8, i64, i64, i64, i64, []const u8, u32, u32 }));
    const Any = Authors.joinWhere(.mysql, Books, .inner, .id, .author, &.{.id}, &.{}, .{ .combine = .any, .filters = &.{ .{ .left = .{ .field = .id } }, .{ .right = .{ .field = .id } } }, .limit = 5 });
    try t.expectEqualStrings("SELECT l.`id` AS `left_id` FROM `authors` AS l INNER JOIN `books` AS r ON l.`id` = r.`author` WHERE l.`id` = ? OR r.`id` = ? LIMIT 5", Any.sql);
}

test "relation options limit parents and filter children" {
    const Shelf = orm.Relation(Authors, .id, Books, .author, .many);
    const P = Shelf.planWhere(.postgres, .{
        .parents = .{ .filters = &.{.{ .field = .name, .op = .like }}, .order_by = .name, .direction = .desc, .bind_limit = true },
        .children = .{ .filters = &.{.{ .field = .title }}, .order_by = &.{.{ .field = .id, .direction = .desc }} },
    });
    try t.expectEqualStrings("SELECT l.\"id\" AS \"left_id\", l.\"name\" AS \"left_name\", r.\"id\" AS \"right_id\", r.\"author\" AS \"right_author\", r.\"title\" AS \"right_title\" FROM (SELECT \"id\", \"name\" FROM \"authors\" WHERE \"name\" LIKE $1 ORDER BY \"name\" DESC, \"id\" DESC LIMIT $2) AS l LEFT JOIN \"books\" AS r ON l.\"id\" = r.\"author\" AND (r.\"title\" = $3) ORDER BY l.\"name\" DESC, l.\"id\" DESC, r.\"id\" DESC", P.sql);
    try t.expect(P.Args == @Tuple(&.{ []const u8, u32, []const u8 }));
    // The key orders pages without becoming a cursor value.
    const Next = Shelf.planWhere(.sqlite, .{ .parents = .{ .order_by = .id, .bind_after = true, .limit = 2 } });
    try t.expect(std.mem.find(u8, Next.sql, "WHERE \"id\" > ? ORDER BY \"id\" ASC LIMIT 2) AS l") != null);
    const Titles = orm.Relation(Books, .id, Books, .id, .many).planWhere(.sqlite, .{ .parents = .{ .order_by = .title, .tie_breaker = .author, .bind_after = true, .limit = 2 } });
    try t.expect(std.mem.find(u8, Titles.sql, "(\"title\", \"author\") > (?, ?) ORDER BY \"title\" ASC, \"author\" ASC, \"id\" ASC LIMIT 2) AS l") != null);
    // A limit alone still selects a fixed set of parents.
    const Limited = Shelf.planWhere(.sqlite, .{ .parents = .{ .limit = 2 } });
    try t.expect(std.mem.find(u8, Limited.sql, "ORDER BY \"id\" ASC LIMIT 2) AS l") != null);
    try t.expect(std.mem.endsWith(u8, Limited.sql, " ORDER BY l.\"id\" ASC"));
}
