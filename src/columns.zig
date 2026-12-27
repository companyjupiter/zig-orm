const std = @import("std");
const types = @import("types.zig");
const Dialect = @import("sql.zig").Dialect;

/// Whether the declared column can hold every value of T unchanged.
/// A narrower integer or text column fails the write instead of changing it.
pub fn compatible(comptime d: Dialect, comptime T: type, decl: []const u8) bool {
    if (std.ascii.eqlIgnoreCase(comptime types.column(d, T), decl)) return true;
    var buf: [64]u8 = undefined;
    const c = Declared.parse(&buf, decl) orelse return false;
    const F = types.scalar(T);
    if (d == .sqlite) return switch (comptime types.family(F)) {
        // SQLite converts stored values by column affinity, not by name.
        .int, .date, .timestamp => c.contains("int"),
        .text, .tag, .decimal, .json => !c.contains("int") and (c.contains("char") or c.contains("clob") or c.contains("text")),
        .float => !c.contains("int") and (c.contains("real") or c.contains("floa") or c.contains("doub")),
        .boolean, .uuid, .blob => false,
    };
    const mysql = d == .mysql or d == .mariadb;
    return switch (comptime types.family(F)) {
        .int => c.oneOf(&.{ "smallint", "integer", "int", "bigint", "mediumint", "tinyint" }) or (mysql and c.is("boolean")),
        .float, .boolean, .uuid => false,
        .text => c.isText(mysql),
        .tag => c.is("enum") or ((c.isText(mysql) or (mysql and c.is("char"))) and (c.first == null or c.first.? >= longest(F))),
        .blob => mysql and c.oneOf(&.{ "tinyblob", "blob", "mediumblob", "varbinary" }),
        .date => false,
        .timestamp => switch (d) {
            .postgres => c.oneOf(&.{ "timestamp with time zone", "timestamp without time zone" }) and (c.first orelse 6) == 6,
            .mysql, .mariadb => c.oneOf(&.{ "datetime", "timestamp" }) and c.first == 6,
            else => false,
        },
        .decimal => blk: {
            const D = types.Encoded(F);
            if (!c.oneOf(&.{ "numeric", "decimal" })) break :blk false;
            // An unconstrained PostgreSQL numeric keeps every digit.
            const p = c.first orelse break :blk d == .postgres;
            const s = c.second orelse 0;
            break :blk s == D.scale and p >= s and p - s >= D.precision - D.scale;
        },
        .json => (d == .postgres and c.is("json")) or (d == .mariadb and c.is("longtext")),
    };
}

fn longest(comptime T: type) usize {
    const E = if (comptime types.isCustom(T)) T.Sql else T;
    comptime var n: usize = 0;
    inline for (comptime std.meta.fieldNames(E)) |name| n = @max(n, name.len);
    return n;
}

/// "timestamp(6) without time zone" becomes a name and up to two numbers.
const Declared = struct {
    name: []const u8,
    first: ?usize = null,
    second: ?usize = null,

    fn parse(buf: *[64]u8, decl: []const u8) ?Declared {
        const open = std.mem.findScalar(u8, decl, '(') orelse decl.len;
        const close = std.mem.findScalarLast(u8, decl, ')') orelse decl.len;
        if (open < decl.len and (close == decl.len or close < open)) return null;
        const head = std.mem.trim(u8, decl[0..open], " ");
        if (std.ascii.eqlIgnoreCase(head, "enum")) return .{ .name = "enum" };
        const tail = if (close < decl.len) std.mem.trimEnd(u8, decl[close + 1 ..], " ") else "";
        if (head.len + tail.len > buf.len) return null;
        @memcpy(buf[0..head.len], head);
        @memcpy(buf[head.len..][0..tail.len], tail);
        var name: []const u8 = std.ascii.lowerString(buf, buf[0 .. head.len + tail.len]);
        // The sign only limits which writes succeed.
        for ([_][]const u8{ " zerofill", " unsigned" }) |suffix| {
            if (std.mem.endsWith(u8, name, suffix)) name = name[0 .. name.len - suffix.len];
        }
        var out: Declared = .{ .name = name };
        if (open == decl.len) return out;
        var numbers = std.mem.splitScalar(u8, decl[open + 1 .. close], ',');
        out.first = std.fmt.parseInt(usize, std.mem.trim(u8, numbers.first(), " "), 10) catch return null;
        if (numbers.next()) |n| out.second = std.fmt.parseInt(usize, std.mem.trim(u8, n, " "), 10) catch return null;
        return if (numbers.next() == null) out else null;
    }
    fn is(self: Declared, name: []const u8) bool {
        return std.mem.eql(u8, self.name, name);
    }
    fn oneOf(self: Declared, names: []const []const u8) bool {
        for (names) |name| if (self.is(name)) return true;
        return false;
    }
    fn contains(self: Declared, part: []const u8) bool {
        return std.mem.find(u8, self.name, part) != null;
    }
    fn isText(self: Declared, mysql: bool) bool {
        // Fixed-width CHAR changes trailing spaces.
        return self.oneOf(&.{ "text", "varchar", "character varying" }) or (mysql and self.oneOf(&.{ "tinytext", "mediumtext", "longtext" }));
    }
};

pub fn compare(comptime Model: type, comptime dialect: Dialect, rows: anytype) !void {
    @setEvalBranchQuota(types.branches(Model.Row));
    const names = comptime std.meta.fieldNames(Model.Row);
    var seen: [names.len]bool = @splat(false);
    var any = false;
    while (try rows.next()) |col| {
        any = true;
        inline for (names, 0..) |name, i| {
            if (std.mem.eql(u8, name, col.name)) {
                if (!compatible(dialect, @FieldType(Model.Row, name), col.decl)) return error.DeclaredTypeMismatch;
                if ((col.required != 0) != (@typeInfo(@FieldType(Model.Row, name)) != .optional)) return error.NullabilityMismatch;
                seen[i] = true;
                break;
            }
        } else return error.UnexpectedColumn;
    }
    if (!any) return error.NoVisibleColumns;
    for (seen) |present| if (!present) return error.MissingColumn;
}
