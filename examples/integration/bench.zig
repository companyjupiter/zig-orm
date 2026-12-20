const std = @import("std");
const orm = @import("orm");
const M = orm.Model("items", struct { id: i64, value: i64 });
const Add = M.insert(.sqlite);
const n = 100_000;
const S = opaque {};
extern fn sqlite3_prepare_v2(*anyopaque, [*:0]const u8, c_int, *?*S, ?*anyopaque) c_int;
extern fn sqlite3_bind_int64(*S, c_int, i64) c_int;
extern fn sqlite3_step(*S) c_int;
extern fn sqlite3_reset(*S) c_int;
extern fn sqlite3_clear_bindings(*S) c_int;
extern fn sqlite3_finalize(*S) c_int;
extern fn sqlite3_changes(*anyopaque) c_int;
const Mode = enum { raw, cached, uncached };
fn measure(io: std.Io, comptime mode: Mode) !void {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(M.createTable(.sqlite, .{ .primary_key = &.{.id} }), .{});
    try db.exec("BEGIN");
    const start = std.Io.Timestamp.now(io, .awake);
    switch (mode) {
        .raw => {
            var ptr: ?*S = null;
            if (sqlite3_prepare_v2(db.handle, Add.sql, -1, &ptr, null) != 0) return error.RawPrepare;
            const stmt = ptr.?;
            defer _ = sqlite3_finalize(stmt);
            for (0..n) |i| {
                const id: i64 = @intCast(i);
                if (sqlite3_bind_int64(stmt, 1, id) != 0 or sqlite3_bind_int64(stmt, 2, id * 2) != 0 or sqlite3_step(stmt) != 101 or sqlite3_changes(db.handle) != 1 or sqlite3_reset(stmt) != 0 or sqlite3_clear_bindings(stmt) != 0) return error.RawWrite;
            }
        },
        .cached, .uncached => {
            const stmt = if (mode == .cached) try db.prepareWrite(Add) else {};
            defer if (mode == .cached) stmt.close();
            for (0..n) |i| {
                const id: i64 = @intCast(i);
                const count = if (mode == .cached) try stmt.run(.{ id, id * 2 }) else try db.run(Add, .{ id, id * 2 });
                if (count != 1) return error.WriteCount;
            }
        },
    }
    try db.exec("COMMIT");
    const elapsed = start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds();
    var cursor = try db.query(M.find(.sqlite, &.{ .id, .value }, .{}), .{});
    defer cursor.close();
    var count: usize = 0;
    var sum: i64 = 0;
    while (try cursor.next()) |row| {
        if (row.value != row.id * 2) return error.BadRow;
        sum += row.value;
        count += 1;
    }
    if (count != n or sum != n * (n - 1)) return error.BadTotal;
    std.debug.print("{s} {d} ns/insert\n", .{ @tagName(mode), @divTrunc(elapsed, n) });
}
pub fn main(init: std.process.Init) !void {
    for (0..3) |_| {
        try measure(init.io, .raw);
        try measure(init.io, .cached);
        try measure(init.io, .uncached);
    }
}
