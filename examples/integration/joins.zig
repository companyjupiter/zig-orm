const std = @import("std");
const orm = @import("orm");
const Original = orm.Model("authors", struct { id: i64 });
const Authors = orm.Model("authors", struct { id: i64, bio: ?[]const u8 });
const Books = orm.Model("books", struct { id: i64, author_id: i64, title: ?[]const u8 });

pub fn verify(db: anytype, allocator: std.mem.Allocator, comptime d: orm.Dialect) !void {
    try @import("relations.zig").verify(db, allocator, d);
    try @import("versioned.zig").verify(db, d);
    if (d != .duckdb) try @import("savepoints.zig").verify(db, d);
    const Auto = orm.Model("auto_people", struct { id: i64, name: []const u8 });
    if (d != .duckdb) {
        _ = try db.run(Auto.createTable(d, .{ .temporary = true, .identity = .id }), .{});
        try db.checkColumns(Auto);
        const Add = Auto.insertGenerated(d, .id);
        if (d == .sqlite or d == .postgres) {
            var first = try db.fetchOne(allocator, Auto.returning(Add, &.{.id}), .{"Ada"});
            defer first.deinit();
            const inserted = first.first() orelse return error.MissingIdentity;
            try std.testing.expectEqual(1, inserted.id);
        } else _ = try db.run(Add, .{"Ada"});
    }
    _ = try db.run(Original.createTable(d, .{ .temporary = true, .primary_key = &.{.id} }), .{});
    _ = try db.run(Books.createTable(d, .{ .temporary = true, .primary_key = &.{.id} }), .{});
    try @import("upsert.zig").verify(db, d);
    const ByAuthor = Books.createIndex(d, "books_by_author", &.{
        .{ .field = .author_id },
        .{ .field = .id, .direction = .desc },
    }, .{});
    _ = try db.run(ByAuthor, .{});
    try std.testing.expect(!try Original.exists(db, d, .{}, .{}));
    _ = try db.run(Original.insert(d), .{1});
    try db.checkColumns(Original);
    try std.testing.expectError(error.MissingColumn, db.checkColumns(Authors));
    _ = try db.run(Authors.addColumnFrom(d, Original), .{});
    try db.checkColumns(Authors);
    try std.testing.expectError(error.UnexpectedColumn, db.checkColumns(Original));
    _ = try db.run(Authors.insert(d), .{ 2, "new" });
    {
        var cached = try db.prepareRead(Authors.select(d, &.{.bio}, .id));
        defer cached.close();
        for ([_]i64{ 2, 1, 3, 2 }) |id| {
            var rows = try cached.query(.{id});
            defer rows.close();
            const row = try rows.next();
            switch (id) {
                1 => try std.testing.expect(row.?.bio == null),
                2 => try std.testing.expectEqualStrings("new", row.?.bio.?),
                else => try std.testing.expect(row == null),
            }
        }
    }
    var authors = try db.fetchAll(allocator, Authors.find(d, &.{.bio}, .{}), .{});
    defer authors.deinit();
    try std.testing.expectEqual(2, authors.rows.len);
    const missingBio = Authors.Options{ .filters = &.{ .{ .field = .bio, .op = .is_null }, .{ .field = .id } } };
    try std.testing.expect(try Authors.exists(db, d, missingBio, .{1}));
    try std.testing.expect(!try Authors.exists(db, d, missingBio, .{2}));
    {
        const min_id: ?i64 = null;
        var page = try Authors.search(db, allocator, d, &.{ .id, .bio }, .{
            .filters = &.{.{ .field = .id, .op = .gte }},
            .order_by = .id,
            .bind_limit = true,
            .bind_offset = true,
        }, .{ min_id, 1, 1 });
        defer page.deinit();
        try std.testing.expectEqual(1, page.rows.len);
        try std.testing.expectEqualStrings("new", page.rows[0].bio.?);
    }
    const books = [_]Books.Row{
        .{ .id = 10, .author_id = 1, .title = "Zig" },
        .{ .id = 11, .author_id = 2, .title = null },
    };
    try std.testing.expectEqual(2, try db.run(Books.insertMany(d, books.len), Books.batchArgs(books.len, &books)));
    {
        const Next = Books.find(d, &.{.id}, .{ .order_by = .author_id, .tie_breaker = .id, .bind_after = true, .bind_limit = true });
        var page = try db.query(Next, .{ 1, 10, 1 });
        defer page.close();
        try std.testing.expectEqual(11, (try page.next()).?.id);
        try std.testing.expect(try page.next() == null);
    }
    {
        _ = try db.run(Books.insert(d), .{ 12, 1, "Second" });
        const Unique = Books.checkedSelect(d, "SELECT DISTINCT author_id FROM books WHERE id >= ? ORDER BY author_id LIMIT ?");
        var rows = try db.query(Unique, .{ 10, 2 });
        defer rows.close();
        try std.testing.expectEqual(1, (try rows.next()).?.author_id);
        try std.testing.expectEqual(2, (try rows.next()).?.author_id);
        try std.testing.expect(try rows.next() == null);
    }
    {
        var totals = try db.query(Books.countDistinct(d, &.{.author_id}, .{}), .{});
        defer totals.close();
        try std.testing.expectEqual(2, (try totals.next()).?.total);
    }
    _ = try db.run(Books.delete(d, .id), .{12});
    const Move = Books.updateFields(d, &.{ .author_id, .title }, &.{ .id, .author_id });
    try std.testing.expectEqual(1, try db.run(Move, .{ 1, "Moved", 11, 2 }));
    try std.testing.expectEqual(0, try db.run(Move, .{ 2, null, 11, 2 }));
    const Remove = Books.deleteBy(d, &.{ .id, .author_id });
    try std.testing.expectEqual(0, try db.run(Remove, .{ 11, 2 }));
    try std.testing.expectEqual(1, try db.run(Remove, .{ 11, 1 }));
    {
        const Find = Books.checkedSelect(d, "SELECT title, id FROM books WHERE author_id IN (?, ?) AND id BETWEEN ? AND ? AND title LIKE ?");
        var matches = try db.query(Find, .{ 99, 1, 10, 12, "Zi%" });
        defer matches.close();
        const book = (try matches.next()).?;
        try std.testing.expectEqualStrings("Zig", book.title.?);
        try std.testing.expect(book.id == 10 and try matches.next() == null);
    }
    {
        const Find = Authors.checkedSelect(d, "SELECT id FROM authors WHERE (bio IS NULL OR id = ?) AND id <> ?");
        var matches = try db.query(Find, .{ 2, 1 });
        defer matches.close();
        try std.testing.expectEqual(2, (try matches.next()).?.id);
        try std.testing.expect(try matches.next() == null);
    }
    {
        const Page = Authors.checkedSelect(d, "SELECT id FROM authors WHERE id >= ? ORDER BY id DESC LIMIT ? OFFSET ?");
        var rows = try db.query(Page, .{ 1, 1, 1 });
        defer rows.close();
        try std.testing.expectEqual(1, (try rows.next()).?.id);
        try std.testing.expect(try rows.next() == null);
    }
    {
        const Find = Authors.checkedSelect(d, "SELECT id FROM authors WHERE id NOT IN (?, ?) AND id NOT BETWEEN ? AND ? AND bio NOT LIKE ?");
        var matches = try db.query(Find, .{ 3, 4, 5, 6, "old%" });
        defer matches.close();
        try std.testing.expectEqual(2, (try matches.next()).?.id);
        try std.testing.expect(try matches.next() == null);
    }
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
