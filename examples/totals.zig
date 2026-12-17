const std = @import("std");
const orm = @import("orm");

// Both examples call this with exactly one user named Ada or starting with 별.
pub fn verify(db: anytype, comptime dialect: orm.Dialect, comptime Users: type) !void {
    const options = Users.Options{ .filters = &.{.{ .field = .id, .op = .gte }}, .limit = 0, .order_by = .id };
    const Count = Users.count(dialect, options);
    var result = try db.query(Count, .{@as(i64, -1)});
    defer result.close();
    const total = (try result.next()).?.total;
    try std.testing.expectEqual(1, total);
    try std.testing.expect(try result.next() == null);
    std.debug.print("Total before pagination: {d}\n", .{total});
}
