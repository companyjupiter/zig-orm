const std = @import("std");
pub const Db = @import("sqlite.zig");
pub const Dialect = enum {
    sqlite,
    postgres,
    mysql,
    mariadb,
    fn quote(d: Dialect, name: []const u8) []const u8 {
        if (name.len == 0 or std.ascii.isDigit(name[0])) @compileError("invalid SQL identifier");
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') @compileError("invalid SQL identifier");
        const q = if (d == .mysql or d == .mariadb) "`" else "\"";
        return q ++ name ++ q;
    }
    fn param(d: Dialect, n: usize) []const u8 {
        return if (d == .postgres) std.fmt.comptimePrint("${d}", .{n}) else "?";
    }
};
fn Plan(comptime statement: [:0]const u8, comptime A: type, comptime R: type, comptime d: Dialect) type {
    return struct {
        pub const sql = statement;
        pub const Args = A;
        pub const Row = R;
        pub const dialect = d;
    };
}
pub fn Model(comptime table: []const u8, comptime T: type) type {
    return struct {
        const Field = std.meta.FieldEnum(T);
        fn Key(comptime key: Field) type {
            const K = @FieldType(T, @tagName(key));
            if (@typeInfo(K) == .optional) @compileError("equality requires a non-nullable field");
            return K;
        }
        fn predicate(d: Dialect, key: Field, n: usize) []const u8 {
            return " WHERE " ++ d.quote(@tagName(key)) ++ " = " ++ d.param(n);
        }
        pub fn insert(comptime d: Dialect) type {
            var names: []const u8 = "";
            var values: []const u8 = "";
            const fields = std.meta.fieldNames(T);
            var types: [fields.len]type = undefined;
            for (fields, 0..) |f, i| {
                const sep = if (i == 0) "" else ", ";
                names = names ++ sep ++ d.quote(f);
                values = values ++ sep ++ d.param(i + 1);
                types[i] = @FieldType(T, f);
            }
            return Plan("INSERT INTO " ++ d.quote(table) ++ " (" ++ names ++ ") VALUES (" ++ values ++ ")", @Tuple(&types), void, d);
        }
        pub fn select(comptime d: Dialect, comptime cols: []const Field, comptime key: Field) type {
            if (cols.len == 0) @compileError("empty projection");
            var field_names: [cols.len][:0]const u8 = undefined;
            var types: [cols.len]type = undefined;
            var names: []const u8 = "";
            for (cols, 0..) |col, i| {
                const name = @tagName(col);
                const F = @FieldType(T, name);
                field_names[i] = name;
                types[i] = F;
                names = names ++ (if (i == 0) "" else ", ") ++ d.quote(name);
            }
            const R = @Struct(.auto, null, &field_names, &types, &@splat(.{}));
            return Plan("SELECT " ++ names ++ " FROM " ++ d.quote(table) ++ predicate(d, key, 1), @Tuple(&.{Key(key)}), R, d);
        }
        pub fn update(comptime d: Dialect, comptime col: Field, comptime key: Field) type {
            return Plan("UPDATE " ++ d.quote(table) ++ " SET " ++ d.quote(@tagName(col)) ++ " = " ++ d.param(1) ++ predicate(d, key, 2), @Tuple(&.{ @FieldType(T, @tagName(col)), Key(key) }), void, d);
        }
        pub fn delete(comptime d: Dialect, comptime key: Field) type {
            return Plan("DELETE FROM " ++ d.quote(table) ++ predicate(d, key, 1), @Tuple(&.{Key(key)}), void, d);
        }
    };
}
test {
    _ = @import("tests.zig");
}
