// Enums, custom types, exact decimals, JSON and timestamps in one model.
const std = @import("std");
const orm = @import("orm");

const Email = struct {
    text: []const u8,
    pub const Sql = []const u8;
    pub fn toSql(self: Email) Sql {
        return self.text;
    }
    pub fn fromSql(value: Sql) !Email {
        if (std.mem.findScalar(u8, value, '@') == null) return error.InvalidEmail;
        return .{ .text = value };
    }
};
const Users = orm.Model("users", struct {
    id: i32,
    role: enum { admin, member },
    email: Email,
    uid: orm.Uuid,
    balance: orm.Decimal(10, 2),
    settings: ?orm.Json,
    created_at: orm.Timestamp,
});

pub fn main(init: std.process.Init) !void {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    _ = try db.run(Users.createTable(.sqlite, .{ .primary_key = &.{.id} }), .{});
    try db.checkColumns(Users);
    _ = try db.run(Users.insert(.sqlite), .{
        1,
        .admin,
        .{ .text = "ada@example.com" },
        "0123456789abcdef".*,
        try .parse("19.90"),
        .{ .text = "{\"theme\": \"dark\"}" },
        .{ .unix_micros = 1_750_000_000_000_000 },
    });

    const Find = Users.select(.sqlite, &.{ .id, .email, .balance, .settings }, .role);
    var found = try db.fetchOne(init.gpa, Find, .{.admin});
    defer found.deinit();
    const user = found.first() orelse return error.UserNotFound;
    // Parsing is the only step that needs an allocator.
    const settings = try user.settings.?.parse(struct { theme: []const u8 }, init.gpa);
    defer settings.deinit();
    std.debug.print("{s} has {f} and a {s} theme\n", .{ user.email.text, user.balance, settings.value.theme });
}
