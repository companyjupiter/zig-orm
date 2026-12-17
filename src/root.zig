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
            @setEvalBranchQuota(4000 + 1500 * std.meta.fieldNames(T).len);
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
        /// Empty updates mean DO NOTHING for the specified unique constraint.
        pub fn onConflict(comptime d: Dialect, comptime keys: []const Field, comptime updates: []const Field) type {
            if (d != .sqlite and d != .postgres) @compileError("onConflict requires SQLite or PostgreSQL");
            if (keys.len == 0) @compileError("missing conflict target");
            const base = insert(d);
            var sql: []const u8 = base.sql ++ " ON CONFLICT (";
            for (keys, 0..) |key, i| {
                for (keys[0..i]) |prev| if (prev == key) @compileError("duplicate conflict target");
                sql = sql ++ (if (i == 0) "" else ", ") ++ d.quote(@tagName(key));
            }
            sql = sql ++ (if (updates.len == 0) ") DO NOTHING" else ") DO UPDATE SET ");
            for (updates, 0..) |col, i| {
                for (keys) |key| if (key == col) @compileError("cannot update a conflict key");
                for (updates[0..i]) |prev| if (prev == col) @compileError("duplicate conflict update");
                const name = d.quote(@tagName(col));
                sql = sql ++ (if (i == 0) "" else ", ") ++ name ++ " = excluded." ++ name;
            }
            return Plan(sql ++ "", base.Args, void, d);
        }
        /// Any unique-key collision updates the chosen field with the final argument.
        pub fn onDuplicateUpdate(comptime d: Dialect, comptime col: Field) type {
            if (d != .mysql and d != .mariadb) @compileError("onDuplicateUpdate requires MySQL or MariaDB");
            const fields = std.meta.fieldNames(T);
            var types: [fields.len + 1]type = undefined;
            for (fields, 0..) |name, i| types[i] = @FieldType(T, name);
            types[fields.len] = @FieldType(T, @tagName(col));
            return Plan(insert(d).sql ++ " ON DUPLICATE KEY UPDATE " ++ d.quote(@tagName(col)) ++ " = ?", @Tuple(&types), void, d);
        }
        pub fn select(comptime d: Dialect, comptime cols: []const Field, comptime key: Field) type {
            _ = Key(key);
            return find(d, cols, .{ .filters = &.{.{ .field = key }} });
        }
        pub const Filter = struct {
            field: Field,
            op: enum { eq, ne, lt, lte, gt, gte, is_null, is_not_null } = .eq,
        };
        pub const Options = struct {
            filters: []const Filter = &.{},
            combine: enum { all, any } = .all,
            order_by: ?Field = null,
            direction: enum { asc, desc } = .asc,
            tie_breaker: ?Field = null,
            limit: ?u32 = null,
            offset: u32 = 0,
        };
        pub fn find(comptime d: Dialect, comptime cols: []const Field, comptime options: Options) type {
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
            return readPlan(d, names, R, options);
        }
        /// Count all matching rows without applying the page's ordering or limit.
        pub fn count(comptime d: Dialect, comptime options: Options) type {
            return readPlan(d, "COUNT(*) AS " ++ d.quote("total"), struct { total: i64 }, .{ .filters = options.filters, .combine = options.combine });
        }
        fn readPlan(comptime d: Dialect, comptime names: []const u8, comptime R: type, comptime options: Options) type {
            var sql: []const u8 = "SELECT " ++ names ++ " FROM " ++ d.quote(table);
            var args: [options.filters.len]type = undefined;
            var bound: usize = 0;
            for (options.filters, 0..) |filter, i| {
                const field = @tagName(filter.field);
                const F = @FieldType(T, field);
                const join = if (i == 0) " WHERE " else if (options.combine == .all) " AND " else " OR ";
                const operator = switch (filter.op) {
                    .eq => " = ",
                    .ne => " <> ",
                    .lt => " < ",
                    .lte => " <= ",
                    .gt => " > ",
                    .gte => " >= ",
                    .is_null => " IS NULL",
                    .is_not_null => " IS NOT NULL",
                };
                sql = sql ++ join ++ d.quote(field) ++ operator;
                if (filter.op == .is_null or filter.op == .is_not_null) continue;
                args[bound] = if (@typeInfo(F) == .optional) @typeInfo(F).optional.child else F;
                bound += 1;
                sql = sql ++ d.param(bound);
            }
            if (options.offset != 0 and (options.limit == null or options.order_by == null)) @compileError("offset requires limit and order_by");
            const direction = if (options.direction == .asc) " ASC" else " DESC";
            if (options.order_by) |col| sql = sql ++ " ORDER BY " ++ d.quote(@tagName(col)) ++ direction;
            if (options.tie_breaker) |key| {
                if (options.order_by == null or options.order_by.? == key) @compileError("tie_breaker requires a different order_by field");
                sql = sql ++ ", " ++ d.quote(@tagName(key)) ++ direction;
            }
            if (options.limit) |limit| sql = sql ++ std.fmt.comptimePrint(" LIMIT {d}", .{limit});
            if (options.offset != 0) sql = sql ++ std.fmt.comptimePrint(" OFFSET {d}", .{options.offset});
            return Plan(sql ++ "", @Tuple(args[0..bound]), R, d);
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
pub const Postgres = @import("postgres.zig");
pub const MySql = @import("mysql.zig");
