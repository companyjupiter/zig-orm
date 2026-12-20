const std = @import("std");
const orm = @import("orm");
const Users = orm.Model("users", struct { id: i64, name: []const u8 });

pub fn main(init: std.process.Init) !void {
    // One connection keeps the in-memory SQLite database alive.
    var pool = try orm.Pool(orm.Db, 1).initManaged(init.io, ":memory:", 1000);
    defer pool.deinit();

    var lease = try pool.acquire();
    defer lease.release();

    var diagnostic: orm.Diagnostic = .{};
    lease.diagnose(&diagnostic);
    _ = try lease.db.run(Users.createTable(.sqlite, .{}), .{});
    _ = try lease.db.run(Users.insert(.sqlite), .{ 1, "Ada" });
    const Find = Users.select(.sqlite, &.{.name}, .id);
    var rows = lease.db.query(Find, .{1}) catch |err| {
        std.log.err("lookup failed ({s}) {s}", .{ @errorName(err), diagnostic.message() });
        return err;
    };
    defer rows.close();
    const user = try rows.next() orelse return error.UserNotFound;
    std.debug.print("{s}\n", .{user.name});
}
