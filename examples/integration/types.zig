//! One round trip of every field type, shared by all drivers.
const std = @import("std");
const orm = @import("orm");
const t = std.testing;

pub const Role = enum { admin, member };
/// Borrows the text it was read from.
pub const Email = struct {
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
/// Renders text into the driver's binding buffer.
pub const Code = struct {
    n: u16,
    pub const Sql = []const u8;
    pub const sql_buffer_len = 6;
    pub fn toSql(self: Code, buf: *[6]u8) Sql {
        return std.fmt.bufPrint(buf, "C{d:0>5}", .{self.n}) catch unreachable;
    }
    pub fn fromSql(value: Sql) !Code {
        if (value.len != 6 or value[0] != 'C') return error.InvalidCode;
        return .{ .n = std.fmt.parseInt(u16, value[1..], 10) catch return error.InvalidCode };
    }
};
pub const Money = orm.Decimal(10, 2);

pub const Every = orm.Model("orm_types", struct {
    id: i64,
    role: Role,
    uid: orm.Uuid,
    at: orm.Timestamp,
    price: Money,
    code: Code,
    small: ?i16,
    byte: ?u8,
    int: ?i32,
    word: ?u16,
    wide: ?u32,
    big: ?i64,
    maybe_role: ?Role,
    maybe_uid: ?orm.Uuid,
    maybe_at: ?orm.Timestamp,
    maybe_price: ?Money,
    maybe_code: ?Code,
    email: ?Email,
    data: ?orm.Blob,
    day: ?orm.Date,
    doc: ?orm.Json,
});

pub const rows = [3]Every.Row{
    .{
        .id = 1,
        .role = .admin,
        .uid = @splat(0),
        .at = .{ .unix_micros = -1 }, // 1969-12-31T23:59:59.999999Z
        .price = .{ .unscaled = -9_999_999_999 },
        .code = .{ .n = 0 },
        .small = std.math.minInt(i16),
        .byte = 0,
        .int = std.math.minInt(i32),
        .word = 0,
        .wide = 0,
        .big = std.math.minInt(i64),
        .maybe_role = .member,
        .maybe_uid = @splat(1),
        .maybe_at = .{ .unix_micros = 0 },
        .maybe_price = .{ .unscaled = -5 },
        .maybe_code = .{ .n = 7 },
        .email = .{ .text = "a@b" },
        .data = .{ .bytes = "" },
        .day = .{ .days_since_epoch = -354_285 }, // 1000-01-01
        .doc = .{ .text = "{}" },
    },
    .{
        .id = 2,
        .role = .member,
        .uid = @splat(255),
        .at = .{ .unix_micros = 253_402_300_799_999_999 }, // 9999-12-31T23:59:59.999999Z
        .price = .{ .unscaled = 9_999_999_999 },
        .code = .{ .n = 65535 },
        .small = std.math.maxInt(i16),
        .byte = 255,
        .int = std.math.maxInt(i32),
        .word = 65535,
        .wide = std.math.maxInt(u32),
        .big = std.math.maxInt(i64),
        .maybe_role = .admin,
        .maybe_uid = "0123456789abcdef".*,
        .maybe_at = .{ .unix_micros = 951_868_799_000_001 },
        .maybe_price = .{ .unscaled = 0 },
        .maybe_code = .{ .n = 1 },
        .email = .{ .text = "별@example.com" },
        .data = .{ .bytes = "\x00\xff'\\" },
        .day = .{ .days_since_epoch = 2_932_896 }, // 9999-12-31
        .doc = .{ .text = "{\"n\": 3}" },
    },
    .{
        .id = 3,
        .role = .member,
        .uid = @splat(7),
        .at = .{ .unix_micros = 1 },
        .price = .{ .unscaled = 1 },
        .code = .{ .n = 3 },
        .small = null,
        .byte = null,
        .int = null,
        .word = null,
        .wide = null,
        .big = null,
        .maybe_role = null,
        .maybe_uid = null,
        .maybe_at = null,
        .maybe_price = null,
        .maybe_code = null,
        .email = null,
        .data = null,
        .day = null,
        .doc = null,
    },
};

pub fn values(comptime P: type, row: Every.Row) P.Args {
    var args: P.Args = undefined;
    inline for (comptime std.meta.fieldNames(Every.Row), comptime std.meta.fieldNames(P.Args)) |from, to| @field(args, to) = @field(row, from);
    return args;
}

pub fn verify(db: anytype, gpa: std.mem.Allocator, comptime d: orm.Dialect) !void {
    _ = try db.run(Every.createTable(d, .{ .temporary = true, .primary_key = &.{.id} }), .{});
    try db.checkColumns(Every);
    const Add = Every.insert(d);
    for (rows) |row| try t.expectEqual(1, try db.run(Add, values(Add, row)));

    const cols = comptime std.enums.values(Every.Field);
    {
        var all = try db.fetchAll(gpa, Every.find(d, cols, .{ .order_by = .id }), .{});
        defer all.deinit();
        // The cursor is closed, so these slices must be owned copies.
        try same(&rows, all.rows);
        var doc = try all.rows[1].doc.?.parse(struct { n: i64 }, gpa);
        defer doc.deinit();
        try t.expectEqual(3, doc.value.n);
    }
    try only(db, Every.select(d, &.{.id}, .role), .{Role.admin}, 1);
    try only(db, Every.select(d, &.{.id}, .uid), .{rows[1].uid}, 2);
    try only(db, Every.select(d, &.{.id}, .price), .{rows[0].price}, 1);
    try only(db, Every.select(d, &.{.id}, .code), .{rows[1].code}, 2);
    try only(db, Every.select(d, &.{.id}, .at), .{rows[0].at}, 1);
    const Empty = Every.find(d, &.{.id}, .{ .filters = &.{.{ .field = .doc, .op = .is_null }} });
    try only(db, Empty, .{}, 3);
}

/// Projections have their own row type, so compare field by field.
pub fn same(expected: []const Every.Row, actual: anytype) !void {
    try t.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| {
        inline for (comptime std.meta.fieldNames(Every.Row)) |name| t.expectEqualDeep(@field(want, name), @field(got, name)) catch |err| {
            std.debug.print("row {d} field {s}\n", .{ want.id, name });
            return err;
        };
    }
}

fn only(db: anytype, comptime P: type, args: P.Args, id: i64) !void {
    var found = try db.query(P, args);
    defer found.close();
    try t.expectEqual(id, (try found.next() orelse return error.NoRow).id);
    try t.expect(try found.next() == null);
}
