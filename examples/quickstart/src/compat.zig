// External consumer contract for the 1.x API.
const std = @import("std");
const orm = @import("orm");
const t = std.testing;
const Users = orm.Model("users", struct { id: i64, name: []const u8, age: ?i64 });

test "1.x projection types and positional binding" {
    try t.expect(std.mem.startsWith(u8, orm.version, "1."));
    const Find = Users.select(.postgres, &.{ .name, .age }, .id);
    try t.expect(Find.Args == @Tuple(&.{i64}));
    try t.expect(@FieldType(Find.Row, "name") == []const u8 and @FieldType(Find.Row, "age") == ?i64);
    try t.expect(!@hasField(Find.Row, "id"));
    try t.expectEqualStrings("SELECT \"name\", \"age\" FROM \"users\" WHERE \"id\" = $1", Find.sql);
    try t.expect(Users.update(.sqlite, .age, .id).Args == @Tuple(&.{ ?i64, i64 }));
}
test "1.x owned and prepared reads" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(Users.createTable(.sqlite, .{ .primary_key = &.{.id} }), .{});
    _ = try db.run(Users.insert(.sqlite), .{ 1, "Ada", null });
    try t.expectError(error.UniqueViolation, db.run(Users.insert(.sqlite), .{ 1, "duplicate", null }));
    const Plan = Users.select(.sqlite, &.{.name}, .id);
    var owned = try db.fetchOne(t.allocator, Plan, .{1});
    defer owned.deinit();
    var cached = try db.prepareRead(Plan);
    defer cached.close();
    var cursor = try cached.query(.{1});
    defer cursor.close();
    try t.expectEqualStrings(owned.rows[0].name, (try cursor.next()).?.name);
}
