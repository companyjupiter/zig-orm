const std = @import("std");
const orm = @import("orm");
const Items = orm.Model("items", struct { id: i64, name: []const u8, active: bool, score: ?f64 });
pub fn main(init: std.process.Init) !void {
    const port = try std.fmt.parseInt(u16, init.environ_map.get("ORM_PORT") orelse return error.MissingPort, 10);
    const password = try init.arena.allocator().dupeSentinel(u8, init.environ_map.get("ORM_PASSWORD") orelse return error.MissingPassword, 0);
    const db = try orm.MySql.open(.{ .host = "127.0.0.1", .port = port, .user = "fixture", .database = "fixture", .password = password });
    defer db.close();
    try db.exec("CREATE TEMPORARY TABLE items(id BIGINT PRIMARY KEY,name VARBINARY(128),active BOOLEAN,score DOUBLE)");
    const name = "별'\x00; DROP TABLE items";
    try std.testing.expectEqual(1, try db.run(Items.insert(.mysql), .{ -7, name, true, null }));
    try std.testing.expectEqual(1, try db.run(Items.update(.mysql, .score, .id), .{ -3.25, -7 }));
    try std.testing.expectEqual(2, try db.run(Items.onDuplicateUpdate(.mysql, .active), .{ -7, "", true, null, false }));
    try std.testing.expectEqual(1, try db.run(Items.delete(.mysql, .name), .{name}));
    try std.testing.expectEqual(0, try db.run(Items.delete(.mysql, .id), .{-7}));
    std.debug.print("Connector/C prepared writes passed\n", .{});
}
