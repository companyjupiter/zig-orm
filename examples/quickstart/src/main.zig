const std = @import("std");
const orm = @import("orm");

const Users = orm.Model("users", struct { id: i64, name: []const u8 });

pub fn main() !void {
    const db = try orm.Db.open(":memory:");
    defer db.close();

    const Create = Users.createTable(.sqlite, .{ .primary_key = &.{.id} });
    _ = try db.run(Create, .{});
    _ = try db.run(Users.insert(.sqlite), .{ 1, "Ada" });

    const Find = Users.select(.sqlite, &.{.name}, .id);
    var rows = try db.query(Find, .{1});
    defer rows.close();
    const user = (try rows.next()) orelse return error.UserNotFound;
    std.debug.print("Hello, {s}!\n", .{user.name});
}
