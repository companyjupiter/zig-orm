const std = @import("std");
const orm = @import("orm");
fn Resource(comptime table: []const u8) type {
    return orm.Model(table, struct { id: i64, value: []const u8 });
}
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 5 or args.len > 6) return error.InvalidArguments;
    const id = try std.fmt.parseInt(i64, args[4], 10);
    const db = try orm.Db.open(args[1]);
    defer db.close();
    inline for (.{ "users", "posts" }) |table| {
        if (std.mem.eql(u8, args[2], table)) {
            const Model = Resource(table);
            try db.exec("CREATE TABLE IF NOT EXISTS " ++ table ++ "(id INTEGER PRIMARY KEY, value TEXT NOT NULL)");
            if (std.mem.eql(u8, args[3], "PUT") and args.len == 6) {
                _ = try db.run(Model.onConflict(.sqlite, &.{.id}, &.{.value}), .{ id, args[5] });
            } else if (std.mem.eql(u8, args[3], "DELETE")) {
                if (try db.run(Model.delete(.sqlite, .id), .{id}) == 0) return error.NotFound;
                return;
            } else if (!std.mem.eql(u8, args[3], "GET")) return error.InvalidArguments;
            var rows = try db.query(Model.select(.sqlite, &.{.value}, .id), .{id});
            defer rows.close();
            const row = try rows.next() orelse return error.NotFound;
            try std.Io.File.stdout().writeStreamingAll(init.io, row.value);
            return;
        }
    }
    return error.InvalidResource;
}
