const std = @import("std");
const orm = @import("orm");
const P = orm.Model("teams", struct { id: i64, label: []const u8 });
const C = orm.Model("members", struct { id: i64, team: i64, name: ?[]const u8 });
const Link = orm.Model("links", struct { team: i64, member: i64 });

pub fn verify(db: anytype, comptime d: orm.Dialect) !void {
    inline for (.{ P, C, Link }) |M| _ = try db.run(M.createTable(d, .{ .temporary = true }), .{});
    _ = try db.run(P.insertMany(d, 2), .{ 1, "red", 2, "blue" });
    _ = try db.run(C.insert(d), .{ 10, 1, "A" });
    const One = orm.Relation(P, .id, C, .team, .one);
    const a = std.heap.page_allocator;
    var one = try One.load(db, a, d);
    defer one.deinit();
    try std.testing.expect(one.rows.len == 2 and one.rows[1].children.len == 0);
    _ = try db.run(C.insert(d), .{ 11, 1, null });
    try std.testing.expectError(error.CardinalityViolation, One.load(db, a, d));
    var many = try orm.Relation(P, .id, C, .team, .many).load(db, a, d);
    defer many.deinit();
    try std.testing.expectEqual(2, many.rows[0].children.len);
    _ = try db.run(Link.insertMany(d, 3), .{ 1, 10, 2, 10, 2, 11 });
    var shared = try orm.ManyToMany(P, .id, Link, .team, .member, C, .id).load(db, a, d);
    defer shared.deinit();
    try std.testing.expect(shared.rows[0].children.len == 1 and shared.rows[1].children.len == 2);
    try std.testing.expectEqualStrings("A", shared.rows[0].children[0].name.?);
    try std.testing.expectEqualStrings("blue", shared.rows[1].parent.label);
    try queries(db, d);
}

fn queries(db: anytype, comptime d: orm.Dialect) !void {
    const Sub = C.find(d, &.{.team}, .{ .filters = &.{
        .{ .field = .id, .op = .in_list, .list_size = 2 },
        .{ .field = .id, .op = .between },
        .{ .field = .name, .op = .like },
    } });
    inline for (.{ .subquery, .cte }) |mode| {
        const Match = P.whereIn(&.{.label}, .id, Sub, mode);
        var rows = try db.query(Match, .{ 10, 11, 9, 11, "A%" });
        defer rows.close();
        try std.testing.expectEqualStrings("red", (try rows.next()).?.label);
        try std.testing.expect(try rows.next() == null);
    }
    {
        var rows = try db.query(C.summarize(d, .id, .team, true), .{2});
        defer rows.close();
        const r = (try rows.next()).?;
        try std.testing.expect(r.key == 1 and r.total == 2 and r.sum.? == 21 and r.avg.? == 10.5 and r.min.? == 10 and r.max.? == 11);
        try std.testing.expect(try rows.next() == null);
    }
    const Entry = orm.Model("notes", struct { id: i64, body: []const u8, created_at: i64, updated_at: i64, deleted_at: ?i64 });
    _ = try db.run(Entry.createTable(d, .{ .temporary = true, .primary_key = &.{.id} }), .{});
    {
        var rows = try db.query(Entry.summarize(d, .id, null, false), .{});
        defer rows.close();
        const r = (try rows.next()).?;
        try std.testing.expect(r.total == 0 and r.sum == null and r.avg == null and r.min == null and r.max == null);
    }
    const Notes = Entry.tracked(d, .id);
    _ = try db.run(Notes.add, .{ 1, "first" });
    _ = try db.run(Notes.change(.body), .{ "second", 1 });
    _ = try db.run(Notes.softDelete, .{1});
    _ = try db.run(Notes.change(.body), .{ "ignored", 1 });
    const Visible = Notes.visible(&.{ .body, .created_at, .updated_at });
    {
        var rows = try db.query(Visible, .{});
        defer rows.close();
        try std.testing.expect(try rows.next() == null);
    }
    _ = try db.run(Notes.restore, .{1});
    var rows = try db.query(Visible, .{});
    defer rows.close();
    const note = (try rows.next()).?;
    try std.testing.expectEqualStrings("second", note.body);
    try std.testing.expect(note.created_at > 0 and note.updated_at >= note.created_at);
}
