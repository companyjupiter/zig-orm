const std = @import("std");
const orm = @import("orm");
const Users = orm.Model("users", struct { id: i64, name: []const u8 });
const json = [_]std.http.Header{.{ .name = "content-type", .value = "application/json" }};

fn serve(io: std.Io, stream: std.Io.net.Stream, db: orm.Db) !void {
    defer stream.close(io);
    var input: [4096]u8 = undefined;
    var output: [4096]u8 = undefined;
    var r = stream.reader(io, &input);
    var w = stream.writer(io, &output);
    var http = std.http.Server.init(&r.interface, &w.interface);
    var req = try http.receiveHead();
    if (req.head.method != .GET) return req.respond("", .{ .status = .method_not_allowed, .keep_alive = false });
    const path = req.head.target;
    const id: ?i64 = if (std.mem.eql(u8, path, "/users")) null else if (std.mem.startsWith(u8, path, "/users/")) std.fmt.parseInt(i64, path[7..], 10) catch return req.respond("", .{ .status = .bad_request, .keep_alive = false }) else return req.respond("", .{ .status = .not_found, .keep_alive = false });
    var users = try Users.search(db, std.heap.page_allocator, .sqlite, &.{ .id, .name }, .{ .filters = &.{.{ .field = .id }}, .order_by = .id, .limit = 50 }, .{id});
    defer users.deinit();
    if (id != null and users.rows.len == 0) return req.respond("", .{ .status = .not_found, .keep_alive = false });
    const a = std.heap.page_allocator;
    const body = if (id != null) try std.json.Stringify.valueAlloc(a, users.rows[0], .{}) else try std.json.Stringify.valueAlloc(a, users.rows, .{});
    defer a.free(body);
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
    while (true) serve(init.io, try server.accept(init.io), db) catch |err| std.log.err("request failed: {s}", .{@errorName(err)});
}
