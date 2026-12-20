// A bounded-memory leak check independent of the latency sample arrays.
const std = @import("std");
const orm = @import("orm");
extern fn sqlite3_next_stmt(*anyopaque, ?*anyopaque) ?*anyopaque;
const Users = orm.Model("users", struct { id: i64, name: []const u8 });
const Find = Users.select(.sqlite, &.{.name}, .id);

fn cycle(db: orm.Db, a: std.mem.Allocator) !void {
    var result = try db.fetchAll(a, Find, .{1});
    defer result.deinit();
    var stmt = try db.prepareRead(Find);
    defer stmt.close();
    var rows = try stmt.query(.{1});
    defer rows.close();
    const row = try rows.next() orelse return error.MissingRow;
    if (result.rows.len != 1 or !std.mem.eql(u8, result.rows[0].name, row.name)) return error.BadResult;
}
pub fn main(init: std.process.Init) !void {
    const count = try std.fmt.parseInt(u32, init.environ_map.get("ORM_SOAK_CYCLES") orelse "10000", 10);
    if (count == 0) return error.InvalidIterations;
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(Users.createTable(.sqlite, .{}), .{});
    _ = try db.run(Users.insert(.sqlite), .{ 1, "soak" });
    var gpa: std.heap.DebugAllocator(.{ .enable_memory_limit = true, .stack_trace_frames = 0 }) = .init;
    defer if (gpa.deinit() != .ok) @panic("allocator leak");
    for (0..count) |_| {
        try cycle(db, gpa.allocator());
        if (gpa.total_requested_bytes != 0) return error.ResultLeak;
        if (sqlite3_next_stmt(db.handle, null) != null) return error.StatementLeak;
    }
    std.debug.print("{d} cycles, no outstanding result allocations or SQLite statements\n", .{count});
}
