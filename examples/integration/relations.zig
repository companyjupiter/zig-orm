const std = @import("std");
const orm = @import("orm");
const P = orm.Model("teams", struct { id: i64, label: []const u8 });
const C = orm.Model("members", struct { id: i64, team: i64, name: ?[]const u8 });
const Link = orm.Model("links", struct { team: i64, member: i64 });

pub fn verify(db: anytype, a: std.mem.Allocator, comptime d: orm.Dialect) !void {
    inline for (.{ P, C, Link }) |M| _ = try db.run(M.createTable(d, .{ .temporary = true }), .{});
    _ = try db.run(P.insertMany(d, 2), .{ 1, "red", 2, "blue" });
    _ = try db.run(C.insert(d), .{ 10, 1, "A" });
    const One = orm.Relation(P, .id, C, .team, .one);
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
    try filtered(db, a, d);
    try queries(db, d);
}

/// Teams 1 red, 2 blue. Members 10 A and 11 null, both in team 1. Links 1-10, 2-10, 2-11.
fn filtered(db: anytype, a: std.mem.Allocator, comptime d: orm.Dialect) !void {
    const t = std.testing;
    _ = try db.run(P.insertMany(d, 3), .{ 3, "red", 4, "green", 5, "red" });
    _ = try db.run(C.insertMany(d, 4), .{ 12, 3, "B", 13, 3, "C", 14, 5, "D", 15, 1, "E" });
    const Many = orm.Relation(P, .id, C, .team, .many);
    {
        // Parents sharing a sort value stay separate, and the limit counts parents.
        const page: Many.Options = .{
            .parents = .{ .filters = &.{.{ .field = .label }}, .order_by = .label, .tie_breaker = .id, .bind_limit = true },
            .children = .{ .filters = &.{.{ .field = .name, .op = .is_not_null }}, .order_by = &.{.{ .field = .id, .direction = .desc }} },
        };
        var teams = try Many.loadWhere(db, a, d, page, .{ "red", 2 });
        defer teams.deinit();
        try t.expectEqual(2, teams.rows.len);
        for (teams.rows, [_]i64{ 1, 3 }, [_][2]i64{ .{ 15, 10 }, .{ 13, 12 } }) |entry, id, children| {
            try t.expectEqual(id, entry.parent.id);
            try t.expectEqual(2, entry.children.len);
            for (entry.children, children) |child, want| try t.expectEqual(want, child.id);
        }
    }
    {
        // Continue after the last parent of the page above.
        const next: Many.Options = .{ .parents = .{ .order_by = .label, .tie_breaker = .id, .bind_after = true, .limit = 9 }, .children = .{ .filters = &.{.{ .field = .name, .op = .like }} } };
        var teams = try Many.loadWhere(db, a, d, next, .{ "red", 3, "X%" });
        defer teams.deinit();
        try t.expect(teams.rows.len == 1 and teams.rows[0].parent.id == 5 and teams.rows[0].children.len == 0);
    }
    {
        // Equal labels with no tie-breaker must not split a parent's children.
        var teams = try Many.loadWhere(db, a, d, .{ .parents = .{ .order_by = .label } }, .{});
        defer teams.deinit();
        try t.expectEqual(5, teams.rows.len);
        var children: usize = 0;
        for (teams.rows) |entry| children += entry.children.len;
        try t.expectEqual(6, children);
    }
    {
        // Pages over repeated labels return every parent once, in key order.
        for ([_]i64{ 2, 4, 1, 3, 5 }, 0..) |id, offset| {
            var page = try Many.loadWhere(db, a, d, .{ .parents = .{ .order_by = .label, .limit = 1, .bind_offset = true } }, .{@as(u32, @intCast(offset))});
            defer page.deinit();
            try t.expect(page.rows.len == 1 and page.rows[0].parent.id == id);
        }
    }
    {
        var none = try Many.loadWhere(db, a, d, .{ .parents = .{ .filters = &.{.{ .field = .id }} } }, .{99});
        defer none.deinit();
        try t.expectEqual(0, none.rows.len);
    }
    {
        // Only children that pass the filter count towards the cardinality.
        const One = orm.Relation(P, .id, C, .team, .one);
        var one = try One.loadWhere(db, a, d, .{ .parents = .{ .filters = &.{.{ .field = .id }} }, .children = .{ .filters = &.{.{ .field = .name }} } }, .{ 1, "E" });
        defer one.deinit();
        try t.expectEqual(15, one.rows[0].children[0].id);
        try t.expectError(error.CardinalityViolation, One.loadWhere(db, a, d, .{ .parents = .{ .filters = &.{.{ .field = .id }} } }, .{1}));
    }
    {
        const Shared = orm.ManyToMany(P, .id, Link, .team, .member, C, .id);
        var shared = try Shared.loadWhere(db, a, d, .{ .parents = .{ .limit = 2 }, .children = .{ .filters = &.{.{ .field = .name, .op = .is_null }} } }, .{});
        defer shared.deinit();
        try t.expectEqual(2, shared.rows.len);
        try t.expect(shared.rows[0].parent.id == 1 and shared.rows[0].children.len == 0);
        try t.expect(shared.rows[1].children.len == 1 and shared.rows[1].children[0].id == 11);
    }
    {
        // ON keeps teams without a match. WHERE drops them.
        const Keep = P.joinWhere(d, C, .left, .id, .team, &.{.id}, &.{.id}, .{ .on = &.{.{ .field = .name }}, .order_by = &.{.{ .left = .{ .field = .id } }} });
        var kept = try db.fetchAll(a, Keep, .{"B"});
        defer kept.deinit();
        try t.expectEqual(5, kept.rows.len);
        try t.expect(kept.rows[0].right_id == null and kept.rows[2].right_id == 12);
        const Drop = P.joinWhere(d, C, .left, .id, .team, &.{.id}, &.{ .id, .name }, .{
            .filters = &.{ .{ .left = .{ .field = .label } }, .{ .right = .{ .field = .id, .op = .in_list, .list_size = 3 } } },
            .order_by = &.{ .{ .left = .{ .field = .id, .direction = .desc } }, .{ .right = .{ .field = .id } } },
            .bind_limit = true,
            .bind_offset = true,
        });
        var dropped = try db.fetchAll(a, Drop, .{ "red", 12, 13, 15, 2, 1 });
        defer dropped.deinit();
        try t.expectEqual(2, dropped.rows.len);
        try t.expect(dropped.rows[0].left_id == 3 and dropped.rows[0].right_id == 13);
        try t.expect(dropped.rows[1].left_id == 1 and dropped.rows[1].right_id == 15);
        try t.expectEqualStrings("E", dropped.rows[1].right_name.?);
    }
    _ = try db.run(P.deleteBy(d, &.{.id}), .{3});
    _ = try db.run(P.deleteBy(d, &.{.id}), .{4});
    _ = try db.run(P.deleteBy(d, &.{.id}), .{5});
    for ([_]i64{ 12, 13, 14, 15 }) |id| _ = try db.run(C.deleteBy(d, &.{.id}), .{id});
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
