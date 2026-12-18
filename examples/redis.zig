const std = @import("std");
const orm = @import("orm");
pub fn main(init: std.process.Init) !void {
    const client = try orm.Redis.init(init.io, init.environ_map.get("ORM_REDIS_SOCKET") orelse return error.MissingSocket);
    const key = "key\r\n\x00별";
    var buf: [4096]u8 = undefined;
    try std.testing.expect(try client.get(key, &buf) == null);
    try client.set(key, "");
    try std.testing.expectEqualStrings("", (try client.get(key, &buf)).?);
    var bytes: [4096]u8 = undefined;
    for (&bytes, 0..) |*b, i| b.* = @truncate(i);
    try client.set(key, &bytes);
    try std.testing.expectError(error.BufferTooSmall, client.get(key, buf[0..8]));
    try std.testing.expectEqualSlices(u8, &bytes, (try client.get(key, &buf)).?);
    try std.testing.expect(try client.delete(key));
    try std.testing.expect(!try client.delete(key));
    std.debug.print("Redis binary SET, GET and DEL passed\n", .{});
}
