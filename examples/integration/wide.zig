//! Compile-only checks that wide models stay within the compiler's branch quota.
const std = @import("std");
const orm = @import("orm");
const columns = 80;

fn Row() type {
    @setEvalBranchQuota(100_000);
    const kinds = [_]type{ i64, []const u8, ?i64, bool, ?[]const u8 };
    var names: [columns][:0]const u8 = undefined;
    var types: [columns]type = undefined;
    for (0..columns) |i| {
        names[i] = std.fmt.comptimePrint("customer_field_{d:0>3}", .{i});
        types[i] = kinds[i % kinds.len];
    }
    return @Struct(.auto, null, &names, &types, &@splat(.{}));
}
const Wide = orm.Model("wide", Row());
const Copy = orm.Model("wide_copy", Row());
const all = std.enums.values(Wide.Field);
const copied = std.enums.values(Copy.Field);
const id = all[0];
const Narrow = orm.Model("narrow", struct { id: i64, at: ?i64, score: ?f64, active: bool });

// Six filters build 64 plans in one call.
fn search(db: anytype, comptime d: orm.Dialect, comptime n: usize, gpa: std.mem.Allocator) !void {
    const Search = orm.Model("search_table", blk: {
        var names: [n][:0]const u8 = undefined;
        for (&names, 0..) |*name, i| name.* = std.fmt.comptimePrint("search_field{d:0>2}", .{i});
        break :blk @Struct(.auto, null, &names, &@as([n]type, @splat(i64)), &@splat(.{}));
    });
    const fields = std.enums.values(Search.Field);
    const filters = comptime blk: {
        var out: [6]Search.Filter = undefined;
        for (&out, 0..) |*f, i| f.* = .{ .field = fields[i] };
        break :blk out;
    };
    const value: ?i64 = null;
    var found = try Search.search(db, gpa, d, fields[0..2], .{ .filters = &filters }, .{ value, value, value, value, value, value });
    defer found.deinit();
}

fn use(comptime Driver: type, comptime d: orm.Dialect) type {
    return struct {
        fn reads(db: Driver, gpa: std.mem.Allocator) !void {
            var owned = try db.fetchAll(gpa, Wide.find(d, all, .{}), .{});
            defer owned.deinit();
            inline for (.{ Wide.find(d, all, .{}), Wide.findDistinct(d, all, .{}), Wide.join(d, Copy, .left, id, copied[0], all, copied) }) |P| {
                var rows = try db.query(P, .{});
                defer rows.close();
                _ = try rows.next();
            }
            const Get = Wide.select(d, all, id);
            var stmt = try db.prepareRead(Get);
            defer stmt.close();
            _ = Wide.whereIn(all, id, Narrow.select(d, &.{.id}, .id), .subquery);
            _ = Wide.summarize(d, id, all[1], true);
            _ = Wide.joinWhere(d, Copy, .left, id, copied[0], all, copied, .{ .on = &.{.{ .field = copied[1] }}, .filters = &.{.{ .left = .{ .field = id } }}, .limit = 1 });
            _ = orm.Relation(Wide, id, Copy, copied[0], .many).planWhere(d, .{ .parents = .{ .filters = &.{.{ .field = id }}, .limit = 1 }, .children = .{ .filters = &.{.{ .field = copied[1] }} } });
            _ = Wide.countDistinct(d, all, .{});
        }
        fn writes(db: Driver) !void {
            _ = try db.run(Wide.createTable(d, .{ .primary_key = &.{id} }), .{});
            _ = try db.run(Wide.insert(d), undefined);
            _ = try db.run(Wide.insertGenerated(d, id), undefined);
            _ = try db.run(Wide.updateFields(d, all[1..], &.{id}), undefined);
            _ = try db.run(Narrow.insertMany(d, 250), undefined);
            if (d == .mysql or d == .mariadb) {
                _ = Wide.onDuplicateMany(d, 1, all[1..]);
                _ = Wide.onDuplicateUpdate(d, all[1]);
            } else {
                _ = Wide.onConflict(d, &.{id}, all[1..]);
                _ = Wide.returning(Wide.insert(d), all);
                const Index = Wide.IndexColumn;
                const cols = comptime blk: {
                    var out: [all.len]Index = undefined;
                    for (all, &out) |field, *col| col.* = .{ .field = field };
                    break :blk out;
                };
                _ = Wide.createIndex(d, "wide_index", &cols, .{});
            }
            try db.checkColumns(Wide);
        }
    };
}
fn native(comptime d: orm.Dialect, c: orm.Native.Config) !void {
    const db = try orm.Native.Client(d).open(c);
    defer db.close();
    _ = try db.run(Wide.insert(d), undefined);
    _ = try db.run(Narrow.insertMany(d, 250), undefined);
    const P = Wide.select(d, all, id);
    var rows: [1]P.Row = undefined;
    _ = try db.fetchInto(P, .{1}, &rows, &.{});
    var owned = try db.fetchAll(c.allocator, P, .{1});
    defer owned.deinit();
}

pub fn main(init: std.process.Init) !void {
    // Never run. Reaching each call is enough to compile it.
    if (init.environ_map.get("ORM_WIDE") == null) return;
    inline for (.{ .{ orm.Postgres, .postgres }, .{ orm.MySql, .mysql }, .{ orm.MySql, .mariadb }, .{ orm.DuckDb, .duckdb }, .{ orm.Db, .sqlite } }) |pair| {
        const db: pair[0] = undefined;
        try use(pair[0], pair[1]).reads(db, init.gpa);
        inline for (.{ 10, 16 }) |n| try search(db, pair[1], n, init.gpa);
        if (pair[1] != .duckdb) try use(pair[0], pair[1]).writes(db);
    }
    inline for (.{ .postgres, .mysql, .mariadb }) |d| try native(d, undefined);
}
