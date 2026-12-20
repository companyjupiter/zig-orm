const std = @import("std");
const orm = @import("orm");

const Users = orm.Model("users", struct { id: i64, name: []const u8 });
const json = [_]std.http.Header{.{ .name = "content-type", .value = "application/json" }};

fn userId(path: []const u8) !?i64 {
    if (std.mem.eql(u8, path, "/users")) return null;
    const prefix = "/users/";
    if (!std.mem.startsWith(u8, path, prefix)) return error.UnknownRoute;
    return try std.fmt.parseInt(i64, path[prefix.len..], 10);
}

fn serve(allocator: std.mem.Allocator, io: std.Io, stream: std.Io.net.Stream, db: orm.Db) !void {
    defer stream.close(io);
    var input: [4096]u8 = undefined;
    var output: [4096]u8 = undefined;
    var r = stream.reader(io, &input);
    var w = stream.writer(io, &output);
    var http = std.http.Server.init(&r.interface, &w.interface);
    var req = try http.receiveHead();
    if (req.head.method != .GET) return req.respond("", .{ .status = .method_not_allowed, .keep_alive = false });
    const id = userId(req.head.target) catch |err| {
        const status: std.http.Status = switch (err) {
            error.UnknownRoute => .not_found,
            error.InvalidCharacter, error.Overflow => .bad_request,
        };
        return req.respond("", .{ .status = status, .keep_alive = false });
    };

    var users = try Users.search(db, allocator, .sqlite, &.{ .id, .name }, .{
        .filters = &.{.{ .field = .id }},
        .order_by = .id,
        .limit = 50,
    }, .{id});
    defer users.deinit();

    const body = if (id != null) blk: {
        if (users.rows.len == 0) return req.respond("", .{ .status = .not_found, .keep_alive = false });
        break :blk try std.json.Stringify.valueAlloc(allocator, users.rows[0], .{});
    } else try std.json.Stringify.valueAlloc(allocator, users.rows, .{});
    defer allocator.free(body);
    try req.respond(body, .{ .extra_headers = &json, .keep_alive = false });
}

pub fn main(init: std.process.Init) !void {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(Users.createTable(.sqlite, .{ .primary_key = &.{.id} }), .{});
    _ = try db.run(Users.insertMany(.sqlite, 2), .{ 1, "Ada", 2, "Grace" });
    const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 8080);
    var server = try addr.listen(init.io, .{ .reuse_address = true });
    defer server.deinit(init.io);
    while (true) {
        const stream = try server.accept(init.io);
        serve(init.gpa, init.io, stream, db) catch |err| {
            std.log.err("request failed: {s}", .{@errorName(err)});
        };
    }
}
