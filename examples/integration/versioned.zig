const std = @import("std");
const orm = @import("orm");
const Docs = orm.Model("documents", struct { id: i64, title: []const u8, revision: i64 });

pub fn verify(db: anytype, comptime d: orm.Dialect) !void {
    _ = try db.run(Docs.createTable(d, .{ .temporary = true, .primary_key = &.{.id} }), .{});
    _ = try db.run(Docs.insert(d), .{ 7, "Draft", 1 });
    const Save = Docs.updateVersioned(d, &.{.title}, &.{.id}, .revision);
    // Two editors started from revision 1. Only the first save can match.
    try std.testing.expectEqual(1, try db.run(Save, .{ "Published", 7, 1 }));
    try std.testing.expectEqual(0, try db.run(Save, .{ "Stale edit", 7, 1 }));
    const Remove = Docs.deleteVersioned(d, &.{.id}, .revision);
    try std.testing.expectEqual(0, try db.run(Remove, .{ 7, 1 }));
    {
        var rows = try db.query(Docs.select(d, &.{ .title, .revision }, .id), .{7});
        defer rows.close();
        const saved = (try rows.next()).?;
        try std.testing.expectEqualStrings("Published", saved.title);
        try std.testing.expectEqual(2, saved.revision);
    }
    try std.testing.expectEqual(1, try db.run(Remove, .{ 7, 2 }));
    try std.testing.expectEqual(0, try db.run(Remove, .{ 7, 2 }));
}
