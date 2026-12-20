// External consumer contract for the 3.x API.
const std = @import("std");
const orm = @import("orm");
const t = std.testing;
const Users = orm.Model("users", struct { id: i64, name: []const u8, age: ?i64 });

test "3.x projection types and positional binding" {
    try t.expect(std.mem.startsWith(u8, orm.version, "3."));
    const Find = Users.select(.postgres, &.{ .name, .age }, .id);
    try t.expect(Find.Args == @Tuple(&.{i64}));
    try t.expect(@FieldType(Find.Row, "name") == []const u8 and @FieldType(Find.Row, "age") == ?i64);
    try t.expect(!@hasField(Find.Row, "id"));
    try t.expectEqualStrings("SELECT \"name\", \"age\" FROM \"users\" WHERE \"id\" = $1", Find.sql);
    try t.expect(Users.update(.sqlite, .age, .id).Args == @Tuple(&.{ ?i64, i64 }));
}
test "3.x owned and prepared reads" {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(Users.createTable(.sqlite, .{ .primary_key = &.{.id} }), .{});
    _ = try db.run(Users.insert(.sqlite), .{ 1, "Ada", null });
    try t.expectError(error.UniqueViolation, db.run(Users.insert(.sqlite), .{ 1, "duplicate", null }));
    const Plan = Users.select(.sqlite, &.{.name}, .id);
    var owned: orm.OwnedResult(Plan.Row) = try db.fetchOne(t.allocator, Plan, .{1});
    defer owned.deinit();
    var missing = try db.fetchOne(t.allocator, Plan, .{2});
    defer missing.deinit();
    try t.expect(missing.first() == null);
    var cached = try db.prepareRead(Plan);
    defer cached.close();
    var cursor = try cached.query(.{1});
    defer cursor.close();
    const user = owned.first() orelse return error.ExpectedRow;
    const row = try cursor.next() orelse return error.ExpectedRow;
    try t.expectEqualStrings(user.name, row.name);
}

test "3.x IAM defaults to native credentials with explicit CLI opt-in" {
    const implicit: orm.Native.Iam = .{ .region = "us-east-1" };
    const profile: orm.Native.Iam = .{ .region = "us-east-1", .source = .aws_cli };
    try t.expect(implicit.source == .automatic);
    try t.expect(profile.source == .aws_cli);
    const config: orm.Rds.Config = .{
        .allocator = t.allocator,
        .io = t.io,
        .region = implicit.region,
        .host = "db.example.org",
        .port = 5432,
        .database = "app",
        .user = "app",
        .ca = "/ca.pem",
    };
    try t.expect(config.source == .automatic);
}

test "3.2 manual leases share the pool and keep diagnostics local" {
    const P = orm.Pool(orm.Db, 1);
    var pool = try P.init(":memory:");
    defer pool.deinit();
    const Find = Users.select(.sqlite, &.{.name}, .id);
    try t.expectEqual(orm.StatementKind.select, Find.kind);
    var diagnostic: orm.Diagnostic = .{};
    {
        var lease = try pool.acquire();
        defer lease.release();
        lease.diagnose(&diagnostic);
        try t.expectError(error.PoolExhausted, pool.acquire());
        _ = try lease.db.run(Users.createTable(.sqlite, .{}), .{});
    }
    var other = try pool.acquire();
    try t.expect(other.db.diagnostic == null);
    try other.finish();
    try t.expectEqual(0, pool.stats().active);
}
