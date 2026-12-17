const std = @import("std");
const orm = @import("orm");
const Authors = orm.Model("authors", struct { id: i64 });
const Books = orm.Model("books", struct { id: i64, author_id: i64, title: ?[]const u8 });

fn create(db: anytype, comptime d: orm.Dialect, comptime ddl: [:0]const u8) !void {
    if (d == .postgres) {
        _ = try db.run(struct {
            pub const dialect = d;
            pub const Args = @Tuple(&.{});
            pub const sql = ddl;
        }, .{});
    } else try db.exec(ddl);
}

pub fn verify(db: anytype, comptime d: orm.Dialect) !void {
    try create(db, d, "CREATE TEMPORARY TABLE authors(id BIGINT PRIMARY KEY)");
    try create(db, d, "CREATE TEMPORARY TABLE books(id BIGINT PRIMARY KEY,author_id BIGINT,title TEXT)");
    _ = try db.run(Authors.insert(d), .{1});
    _ = try db.run(Authors.insert(d), .{2});
    _ = try db.run(Books.insert(d), .{ 10, 1, "Zig" });
    const List = Authors.join(d, Books, .left, .id, .author_id, &.{.id}, &.{ .id, .title });
    var rows = try db.query(List, .{});
    defer rows.close();
    var matched = false;
    var missing = false;
    while (try rows.next()) |row| {
        if (row.left_id == 1) {
            try std.testing.expect(!matched and row.right_id == 10);
            try std.testing.expectEqualStrings("Zig", row.right_title.?);
            matched = true;
        } else {
            try std.testing.expect(!missing and row.left_id == 2 and row.right_id == null and row.right_title == null);
            missing = true;
        }
    }
    try std.testing.expect(matched and missing);
}
