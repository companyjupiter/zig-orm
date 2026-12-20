//! Measure first-row and complete-cursor reads separately. Amortize clock granularity.
const std = @import("std");
const orm = @import("orm");
const sqlite = @import("sqlite");
const Plan = struct {
    pub const sql: [:0]const u8 = "SELECT ? AS id";
    pub const Args = @Tuple(&.{i64});
    pub const Row = struct { id: i64 };
};
const Mode = enum { peer, cursor, first, one, peer_prepared, orm_prepared };

fn run(io: std.Io, comptime mode: Mode, db: anytype) !void {
    const batch = 100;
    var samples: [1000]i64 = undefined;
    for (0..samples.len + 50) |i| {
        const start = std.Io.Timestamp.now(io, .awake);
        for (0..batch) |j| {
            const n: i64 = @intCast(i * batch + j);
            const value = switch (mode) {
                .peer => try db.one(i64, Plan.sql, .{}, .{n}) orelse return error.Empty,
                .peer_prepared => blk: {
                    defer db.reset();
                    break :blk try db.one(i64, .{}, .{n}) orelse return error.Empty;
                },
                .one => (try db.one(Plan, .{n}) orelse return error.Empty).id,
                .orm_prepared => (try db.one(.{n}) orelse return error.Empty).id,
                .first, .cursor => blk: {
                    var rows = try db.query(Plan, .{n});
                    defer rows.close();
                    const row = try rows.next() orelse return error.Empty;
                    if (mode == .cursor and try rows.next() != null) return error.Extra;
                    break :blk row.id;
                },
            };
            if (value != n) return error.Mismatch;
        }
        if (i >= 50) samples[i - 50] = @intCast(start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds());
    }
    std.mem.sort(i64, &samples, {}, std.sort.asc(i64));
    std.debug.print("{s} {d} {d}\n", .{ @tagName(mode), samples[499], samples[989] });
}
pub fn main(init: std.process.Init) !void {
    var peer = try sqlite.Db.init(.{});
    defer peer.deinit();
    const db = try orm.Db.open(":memory:");
    defer db.close();
    var ps = try peer.prepare(Plan.sql);
    defer ps.deinit();
    var stmt = try db.prepareRead(Plan);
    defer stmt.close();
    for (0..10) |i| {
        for (0..std.meta.tags(Mode).len) |j| {
            const modes = comptime std.meta.tags(Mode);
            inline for (modes, 0..) |mode, k| {
                if (k == (if (i % 2 == 0) j else modes.len - 1 - j)) {
                    switch (mode) {
                        .peer => try run(init.io, mode, &peer),
                        .peer_prepared => try run(init.io, mode, &ps),
                        .orm_prepared => if (@hasDecl(@TypeOf(stmt), "one")) try run(init.io, mode, &stmt),
                        .one => if (@hasDecl(orm.Db, "one")) try run(init.io, mode, db),
                        else => try run(init.io, mode, db),
                    }
                }
            }
        }
    }
}
