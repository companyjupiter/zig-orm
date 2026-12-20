//! Bounded SQLite mixed workload. Run in a fresh temporary directory.
const std = @import("std");
const orm = @import("orm");
const Item = orm.Model("items", struct { id: i64, revision: i64 });
fn check(db: orm.Db, expected: i64) !void {
    var rows = try db.query(Item.select(.sqlite, &.{.revision}, .id), .{1});
    defer rows.close();
    const row = try rows.next() orelse return error.MissingItem;
    if (row.revision != expected or try rows.next() != null) return error.RevisionMismatch;
}

pub fn main(init: std.process.Init) !void {
    const seconds = try std.fmt.parseInt(u32, init.environ_map.get("ORM_SECONDS") orelse "10", 10);
    if (seconds == 0) return error.InvalidDuration;
    const path = "mixed.sqlite";
    {
        const db = try orm.Db.open(path);
        defer db.close();
        try db.exec("CREATE TABLE items(id INTEGER PRIMARY KEY, revision INTEGER NOT NULL)");
        _ = try db.run(Item.insert(.sqlite), .{ 1, 0 });
    }
    const start = std.Io.Timestamp.now(init.io, .awake);
    var revision: i64 = 0;
    var report: i64 = 0;
    while (true) {
        const db = try orm.Db.open(path);
        defer db.close();
        try check(db, revision);
        for (0..100) |_| {
            try db.exec("BEGIN IMMEDIATE");
            errdefer db.exec("ROLLBACK") catch {};
            for (0..10) |_| {
                revision += 1;
                const Write = Item.onConflict(.sqlite, &.{.id}, &.{.revision});
                _ = try db.run(Write, .{ 1, revision });
                for (0..4) |_| try check(db, revision);
            }
            try db.exec("COMMIT");
            try std.Io.sleep(init.io, .fromMilliseconds(10), .awake);
        }
        const elapsed = start.durationTo(std.Io.Timestamp.now(init.io, .awake)).toMilliseconds();
        if (elapsed >= report or elapsed >= @as(i64, seconds) * 1000) {
            std.debug.print("elapsed_ms={d} writes={d} verified_reads={d}\n", .{ elapsed, revision, revision * 4 });
            report = elapsed + 60000;
        }
        if (elapsed >= @as(i64, seconds) * 1000) break;
    }
    const db = try orm.Db.open(path);
    defer db.close();
    try check(db, revision);
    std.debug.print("final reopen verified\n", .{});
}
