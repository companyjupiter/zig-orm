const std = @import("std");
const orm = @import("orm");
const Original = orm.Model("authors", struct { id: i64 });
const Authors = orm.Model("authors", struct { id: i64, bio: ?[]const u8 });
const Books = orm.Model("books", struct { id: i64, author_id: i64, title: ?[]const u8 });

pub fn verify(db: anytype, comptime d: orm.Dialect) !void {
    _ = try db.run(Original.createTable(d, .{ .temporary = true, .primary_key = &.{.id} }), .{});
    _ = try db.run(Books.createTable(d, .{ .temporary = true, .primary_key = &.{.id} }), .{});
    _ = try db.run(Original.insert(d), .{1});
    if (d == .sqlite or d == .postgres) {
        try db.checkColumns(Original);
        try std.testing.expectError(error.MissingColumn, db.checkColumns(Authors));
    }
    _ = try db.run(Authors.addColumnFrom(d, Original), .{});
    if (d == .sqlite or d == .postgres) {
        try db.checkColumns(Authors);
        try std.testing.expectError(error.UnexpectedColumn, db.checkColumns(Original));
    }
    _ = try db.run(Authors.insert(d), .{ 2, "new" });
    _ = try db.run(Books.insert(d), .{ 10, 1, "Zig" });
    const List = Authors.join(d, Books, .left, .id, .author_id, &.{ .id, .bio }, &.{ .id, .title });
    var rows = try db.query(List, .{});
    defer rows.close();
    var matched = false;
    var missing = false;
    while (try rows.next()) |row| {
        if (row.left_id == 1) {
            try std.testing.expect(!matched and row.left_bio == null and row.right_id == 10);
            try std.testing.expectEqualStrings("Zig", row.right_title.?);
            matched = true;
        } else {
            try std.testing.expect(!missing and row.left_id == 2 and row.right_id == null and row.right_title == null);
            try std.testing.expectEqualStrings("new", row.left_bio.?);
            missing = true;
        }
    }
    try std.testing.expect(matched and missing);
}
