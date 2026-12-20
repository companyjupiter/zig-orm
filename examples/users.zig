const std = @import("std");
const orm = @import("orm");

const Users = orm.Model("users", struct {
    id: i64,
    name: []const u8,
    age: ?i64,
});

pub fn main() !void {
    const db = try orm.Db.open(":memory:");
    defer db.close();

    const Create = Users.createTable(.sqlite, .{ .primary_key = &.{.id} });
    _ = try db.run(Create, .{});
    _ = try db.run(Users.insert(.sqlite), .{ 1, "Ada", null });
    _ = try db.run(Users.update(.sqlite, .age, .id), .{ 36, 1 });

    // The ID is a parameter, not a field of Find.Row.
    const Find = Users.select(.sqlite, &.{ .name, .age }, .id);
    {
        var rows = try db.query(Find, .{1});
        defer rows.close();
        const user = try rows.next() orelse return error.UserNotFound;
        // The name borrows memory from the current row.
        std.debug.print("{s} age {?d}\n", .{ user.name, user.age });
    }

    _ = try db.run(Users.delete(.sqlite, .id), .{1});
}
