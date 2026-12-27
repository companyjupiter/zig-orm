const std = @import("std");
const orm = @import("orm");
const Users = orm.Model("users", struct { id: i64, name: []const u8, age: ?i64 });
test "SQLite integration and custom statement boundaries" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try @import("joins.zig").verify(db, std.testing.allocator, .sqlite);
    try db.exec("CREATE TABLE users(id INTEGER PRIMARY KEY, name TEXT NOT NULL, age INTEGER)");
    // Custom plans accept one statement. A trailing command rejects the entire plan.
    const InvalidBatch = struct {
        pub const Args = @Tuple(&.{});
        pub const sql = "INSERT INTO users VALUES(1,'first',NULL); DELETE FROM users";
    };
    try std.testing.expectError(error.MultipleStatements, db.run(InvalidBatch, .{}));
    try std.testing.expectEqual(1, try db.run(Users.insert(.sqlite), .{ 1, "Ada", null }));
    const ByName = Users.createIndex(.sqlite, "users_by_name", &.{.{ .field = .name }}, .{});
    try std.testing.expectEqual(0, try db.run(ByName, .{}));
    try @import("totals.zig").verify(db, .sqlite, Users);
    _ = try db.run(Users.onConflict(.sqlite, &.{.id}, &.{.age}), .{ 1, "ignored", 36 });
    {
        const Find = Users.select(.sqlite, &.{ .name, .age }, .id);
        var rows = try db.query(Find, .{1});
        defer rows.close();
        const user = try rows.next() orelse return error.UserNotFound;
        try std.testing.expectEqualStrings("Ada", user.name);
        try std.testing.expectEqual(@as(?i64, 36), user.age);
        try std.testing.expect(try rows.next() == null);
    }
    _ = try db.run(Users.delete(.sqlite, .id), .{1});
}

test "SQLite driver contract" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try @import("contract.zig").verify(db, .sqlite);
}

test "SQLite round trips every field type" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try @import("types.zig").verify(db, std.testing.allocator, .sqlite);
}

const types = @import("types.zig");
fn Read(comptime T: type, comptime text: [:0]const u8) type {
    return struct {
        pub const sql: [:0]const u8 = text;
        pub const Args = @Tuple(&.{});
        pub const Row = struct { v: T };
    };
}

test "SQLite rejects stored values that do not fit the field" {
    const t = std.testing;
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try t.expectError(error.IntegerOutOfRange, db.one(Read(i16, "SELECT 40000"), .{}));
    try t.expectError(error.InvalidEnum, db.one(Read(types.Role, "SELECT 'owner'"), .{}));
    try t.expectError(error.DecimalInexact, db.one(Read(types.Money, "SELECT '1.005'"), .{}));
    try t.expectError(error.ColumnType, db.one(Read(types.Money, "SELECT 1.5"), .{}));
    try t.expectEqual(types.Role.member, (try db.one(Read(types.Role, "SELECT 'member'"), .{})).?.v);
    try t.expectEqual(150, (try db.one(Read(types.Money, "SELECT '1.5'"), .{})).?.v.unscaled);
    try t.expectEqual(7, (try db.one(Read(?types.Code, "SELECT 'C00007'"), .{})).?.v.?.n);
}

test "SQLite refuses to store a decimal beyond its precision" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    const T = orm.Model("t", struct { v: types.Money });
    _ = try db.run(T.createTable(.sqlite, .{}), .{});
    try std.testing.expectError(error.DecimalOverflow, db.run(T.insert(.sqlite), .{types.Money{ .unscaled = 10_000_000_000 }}));
}

test "owned custom types survive every allocation failure" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    const Work = struct {
        fn fetch(gpa: std.mem.Allocator, conn: orm.Db) !void {
            var got = try conn.fetchAll(gpa, Read(?types.Email, "SELECT 'a@b' UNION ALL SELECT NULL"), .{});
            defer got.deinit();
            try std.testing.expectEqualStrings("a@b", got.rows[0].v.?.text);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Work.fetch, .{db});
}
