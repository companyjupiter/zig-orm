const std = @import("std");
const orm = @import("orm");

const Users = orm.Model("users", struct { id: i64, name: []const u8 });
const List = Users.find(.sqlite, &.{ .id, .name }, .{ .order_by = .id, .limit = 2 });

pub fn main() !void {
    var rows: [2]List.Row = undefined;
    var text: [32]u8 = undefined;
    const users = blk: {
        const db = try orm.Db.open(":memory:");
        defer db.close();
        try db.exec("CREATE TABLE users(id INTEGER PRIMARY KEY, name TEXT); INSERT INTO users VALUES(1,'Ada'),(2,'Grace')");
        break :blk try db.fetchInto(List, .{}, &rows, &text);
    };
    for (users) |user| std.debug.print("{d} {s}\n", .{ user.id, user.name });
}
