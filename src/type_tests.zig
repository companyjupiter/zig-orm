const std = @import("std");
const orm = @import("root.zig");
const types = @import("types.zig");
const calendar = @import("calendar.zig");
const t = std.testing;

pub const Role = enum { admin, member };
/// Borrows the slice it was read from.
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
/// Renders text on demand, so it needs a binding buffer.
pub const HexId = struct {
    bytes: [16]u8,
    pub const Sql = []const u8;
    pub const sql_buffer_len = 36;
    pub fn toSql(self: HexId, buf: *[36]u8) Sql {
        const hex = std.fmt.bytesToHex(self.bytes, .lower);
        return std.fmt.bufPrint(buf, "{s}-{s}-{s}-{s}-{s}", .{ hex[0..8], hex[8..12], hex[12..16], hex[16..20], hex[20..] }) catch unreachable;
    }
    pub fn fromSql(value: Sql) !HexId {
        if (value.len != 36) return error.InvalidId;
        var hex: [32]u8 = undefined;
        var n: usize = 0;
        for (value, 0..) |ch, i| {
            if (i == 8 or i == 13 or i == 18 or i == 23) {
                if (ch != '-') return error.InvalidId;
                continue;
            }
            hex[n] = ch;
            n += 1;
        }
        var out: HexId = undefined;
        _ = std.fmt.hexToBytes(&out.bytes, &hex) catch return error.InvalidId;
        return out;
    }
};

test "integers are range checked" {
    try t.expectEqual(@as(i16, -32768), try types.decode(i16, -32768));
    try t.expectError(error.IntegerOutOfRange, types.decode(i16, 32768));
    try t.expectError(error.IntegerOutOfRange, types.decode(u32, -1));
    var none: [0]u8 = .{};
    try t.expectEqual(@as(i64, 4294967295), types.encode(u32, 4294967295, &none));
}

test "enum uses names" {
    var none: [0]u8 = .{};
    try t.expectEqualStrings("member", types.encode(Role, .member, &none));
    try t.expectEqual(Role.admin, try types.decode(Role, "admin"));
    try t.expectError(error.InvalidEnum, types.decode(Role, "owner"));
}

test "decimal is exact" {
    const D = orm.Decimal(10, 2);
    try t.expectEqual(@as(i128, -5), (try D.parse("-0.05")).unscaled);
    try t.expectEqual(@as(i128, 150), (try D.parse("1.5000")).unscaled);
    try t.expectEqual(@as(i128, 50), (try D.parse(".5")).unscaled);
    try t.expectError(error.DecimalInexact, D.parse("1.005"));
    try t.expectError(error.DecimalOverflow, D.parse("100000000.00"));
    for ([_][]const u8{ "NaN", "", "-", ".", "1.2.3", "1e3", "Infinity" }) |bad| try t.expectError(error.InvalidDecimal, D.parse(bad));
    var buf: [41]u8 = undefined;
    try t.expectEqualStrings("0.00", (try D.parse("-0")).write(&buf));
    try t.expectEqualStrings("-0.05", (D{ .unscaled = -5 }).write(&buf));
    try t.expectEqualStrings("42", (orm.Decimal(5, 0){ .unscaled = 42 }).write(&buf));
    try t.expectError(error.DecimalOverflow, (D{ .unscaled = 10_000_000_000 }).check());
    const Max = orm.Decimal(38, 38);
    try t.expectEqual(41, (try Max.parse("-0." ++ @as([38]u8, @splat('9')))).write(&buf).len);
    const Whole = orm.Decimal(38, 0);
    try t.expectError(error.DecimalOverflow, Whole.parse(&@as([60]u8, @splat('9'))));
    try t.expectError(error.DecimalOverflow, Max.fromScaled(1, 0));
    try t.expectEqual(@as(i128, 0), (try Max.fromScaled(0, 0)).unscaled);
    var text: [41]u8 = undefined;
    try t.expectEqualStrings("12.30", try std.fmt.bufPrint(&text, "{f}", .{D{ .unscaled = 1230 }}));
}

test "calendar handles leap days and dates before 1970" {
    try t.expectEqual(calendar.Civil{ .year = 1969, .month = 12, .day = 31 }, calendar.fromDays(-1));
    try t.expectEqual(11016, try calendar.toDays(.{ .year = 2000, .month = 2, .day = 29 }));
    for ([_]calendar.Civil{ .{ .year = 1900, .month = 2, .day = 29 }, .{ .year = 0, .month = 0, .day = 0 }, .{ .year = 2001, .month = 13, .day = 1 }, .{ .year = 2001, .month = 4, .day = 31 } }) |bad|
        try t.expectError(error.InvalidDate, calendar.toDays(bad));
    var day: i64 = -800_000;
    while (day < 800_000) : (day += 37) try t.expectEqual(day, try calendar.toDays(calendar.fromDays(day)));
}

test "custom types convert through their SQL type" {
    var none: [0]u8 = .{};
    try t.expectEqualStrings("a@b", types.encode(Email, .{ .text = "a@b" }, &none));
    try t.expectError(error.InvalidEmail, types.decode(Email, "nope"));
    var buf: types.Buffer(HexId) = undefined;
    const id: HexId = .{ .bytes = "0123456789abcdef".* };
    const text = types.encode(HexId, id, &buf);
    try t.expectEqualStrings("30313233-3435-3637-3839-616263646566", text);
    try t.expectEqual(id, try types.decode(HexId, text));
    try t.expect(types.holdsSlice(Email) and !types.holdsSlice(HexId) and !types.holdsSlice(Role));
    try t.expect(types.holdsSlice(orm.Json) and types.holdsSlice(orm.Blob) and !types.holdsSlice(orm.Uuid));
}

test "json parses into a struct" {
    const json: orm.Json = .{ .text = "{\"n\":3}" };
    var parsed = try json.parse(struct { n: i64 }, t.allocator);
    defer parsed.deinit();
    try t.expectEqual(3, parsed.value.n);
}

test "plans report the families they use" {
    const P = struct {
        pub const Args = @Tuple(&.{ i64, ?orm.Timestamp });
        pub const Row = struct { role: Role };
    };
    try t.expect(types.uses(P, .timestamp) and types.uses(P, .tag) and !types.uses(P, .json));
    const Write = struct {
        pub const Args = @Tuple(&.{i64});
        pub const Row = void;
    };
    try t.expect(!types.uses(Write, .timestamp));
}

const Everything = orm.Model("every", struct {
    small: i16,
    byte: u8,
    int: i32,
    word: u16,
    big: i64,
    wide: u32,
    role: Role,
    email: ?Email,
    hex: HexId,
    uid: orm.Uuid,
    data: ?orm.Blob,
    day: orm.Date,
    at: orm.Timestamp,
    price: orm.Decimal(10, 2),
    doc: ?orm.Json,
});

test "every field type maps to a native column" {
    try t.expectEqualStrings("CREATE TABLE \"every\" (\"small\" SMALLINT NOT NULL, \"byte\" SMALLINT NOT NULL, \"int\" INTEGER NOT NULL, \"word\" INTEGER NOT NULL, \"big\" BIGINT NOT NULL, \"wide\" BIGINT NOT NULL, \"role\" TEXT NOT NULL, \"email\" TEXT NULL, \"hex\" TEXT NOT NULL, \"uid\" UUID NOT NULL, \"data\" BYTEA NULL, \"day\" DATE NOT NULL, \"at\" TIMESTAMPTZ NOT NULL, \"price\" NUMERIC(10,2) NOT NULL, \"doc\" JSONB NULL)", Everything.createTable(.postgres, .{}).sql);
    inline for (.{ orm.Dialect.mysql, orm.Dialect.mariadb }) |d|
        try t.expectEqualStrings("CREATE TABLE `every` (`small` SMALLINT NOT NULL, `byte` SMALLINT NOT NULL, `int` INT NOT NULL, `word` INT NOT NULL, `big` BIGINT NOT NULL, `wide` BIGINT NOT NULL, `role` VARCHAR(6) NOT NULL, `email` TEXT NULL, `hex` TEXT NOT NULL, `uid` BINARY(16) NOT NULL, `data` LONGBLOB NULL, `day` DATE NOT NULL, `at` DATETIME(6) NOT NULL, `price` DECIMAL(10,2) NOT NULL, `doc` JSON NULL)", Everything.createTable(d, .{}).sql);
    try t.expectEqualStrings("CREATE TABLE \"every\" (\"small\" SMALLINT NOT NULL, \"byte\" SMALLINT NOT NULL, \"int\" INTEGER NOT NULL, \"word\" INTEGER NOT NULL, \"big\" BIGINT NOT NULL, \"wide\" BIGINT NOT NULL, \"role\" VARCHAR NOT NULL, \"email\" VARCHAR NULL, \"hex\" VARCHAR NOT NULL, \"uid\" UUID NOT NULL, \"data\" BLOB NULL, \"day\" DATE NOT NULL, \"at\" TIMESTAMP NOT NULL, \"price\" DECIMAL(10,2) NOT NULL, \"doc\" JSON NULL)", Everything.createTable(.duckdb, .{}).sql);
    try t.expectEqualStrings("CREATE TABLE \"every\" (\"small\" BIGINT NOT NULL, \"byte\" BIGINT NOT NULL, \"int\" BIGINT NOT NULL, \"word\" BIGINT NOT NULL, \"big\" BIGINT NOT NULL, \"wide\" BIGINT NOT NULL, \"role\" TEXT NOT NULL, \"email\" TEXT NULL, \"hex\" TEXT NOT NULL, \"uid\" BLOB NOT NULL, \"data\" BLOB NULL, \"day\" BIGINT NOT NULL, \"at\" BIGINT NOT NULL, \"price\" TEXT NOT NULL, \"doc\" TEXT NULL)", Everything.createTable(.sqlite, .{}).sql);
}

test "smaller identities and enum keys" {
    const M = orm.Model("m", struct { id: i32, role: Role });
    try t.expectEqualStrings("CREATE TABLE \"m\" (\"id\" INTEGER GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY, \"role\" TEXT NOT NULL)", M.createTable(.postgres, .{ .identity = .id }).sql);
    try t.expectEqualStrings("CREATE TABLE `m` (`id` INT AUTO_INCREMENT PRIMARY KEY, `role` VARCHAR(6) NOT NULL)", M.createTable(.mysql, .{ .identity = .id }).sql);
    try t.expect(M.insertGenerated(.postgres, .id).Args == @Tuple(&.{Role}));
    _ = M.createTable(.mysql, .{ .primary_key = &.{ .id, .role } });
    _ = M.createIndex(.mysql, "m_role", &.{.{ .field = .role }}, .{});
    const S = M.summarize(.postgres, .id, .role, false);
    try t.expect(@FieldType(S.Row, "min") == ?i32 and @FieldType(S.Row, "key") == Role);
}

test "relations accept matching integer and uuid keys" {
    inline for (.{ i32, orm.Uuid }) |Id| {
        const Parent = orm.Model("p", struct { id: Id });
        const Child = orm.Model("c", struct { parent: Id });
        const P = orm.Relation(Parent, .id, Child, .parent, .many).plan(.postgres);
        try t.expect(@FieldType(P.Row, "left_id") == Id and @FieldType(P.Row, "right_parent") == ?Id);
    }
}
