//! Run via check-restart.py against its isolated PostgreSQL container.
const std = @import("std");
const orm = @import("orm");
const Item = orm.Model("restart_items", struct { id: i64, value: i64 });
const Probe = struct {
    calls: usize = 0,
    id: i64 = 1,
    fn read(db: orm.Postgres, state: *Probe) !void {
        state.calls += 1;
        var rows = try db.query(Item.select(.postgres, &.{.value}, .id), .{state.id});
        defer rows.close();
        const item = try rows.next() orelse return error.MissingRow;
        if (item.value != state.id * 2 or try rows.next() != null) return error.BadRow;
    }
};
fn barrier(io: std.Io, token: u8) !void {
    try std.Io.File.stdout().writeStreamingAll(io, &.{ token, '\n' });
    var buf: [1]u8 = undefined;
    if (try std.Io.File.stdin().readStreaming(io, &.{&buf}) != 1 or buf[0] != token) return error.WrongBarrier;
    try std.Io.sleep(io, .fromMilliseconds(200), .awake);
}
pub fn main(init: std.process.Init) !void {
    var pool = try orm.Pool(orm.Postgres, 1).initManaged(init.io, "hostaddr=127.0.0.1 dbname=postgres user=postgres connect_timeout=2", 2000);
    defer pool.deinit();
    var probe = Probe{};
    try pool.withConnection(&probe, Probe.read);
    try barrier(init.io, 'D');
    try std.testing.expectError(error.ConnectionUnavailable, pool.withConnection(&probe, Probe.read));
    try std.testing.expectEqual(1, probe.calls);
    try barrier(init.io, 'U');
    probe.id = 1_000_000;
    try pool.withConnection(&probe, Probe.read);
    try std.testing.expectEqual(2, probe.calls);
    try std.testing.expectEqual(1, pool.stats().reconnects);
    for (1..101) |i| {
        probe.id = @intCast(i * 9973);
        try pool.withConnection(&probe, Probe.read);
    }
    try std.testing.expectEqual(102, probe.calls);
    std.debug.print("102 verified reads, no callback during downtime, 1 reconnect\n", .{});
}
