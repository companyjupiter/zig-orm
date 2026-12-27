const std = @import("std");
const types_sql = @import("types.zig");
const scalar = types_sql.scalar;
pub const Dialect = enum {
    sqlite,
    duckdb,
    postgres,
    mysql,
    mariadb,
    pub fn quote(d: Dialect, name: []const u8) []const u8 {
        if (name.len == 0 or std.ascii.isDigit(name[0])) @compileError("invalid SQL identifier");
        for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') @compileError("invalid SQL identifier");
        const q = if (d == .mysql or d == .mariadb) "`" else "\"";
        return q ++ name ++ q;
    }
    pub fn param(d: Dialect, n: usize) []const u8 {
        return if (d == .postgres) std.fmt.comptimePrint("${d}", .{n}) else "?";
    }
};
pub const StatementKind = enum { select, insert, update, delete, ddl, other };
/// Raw plans predate kind metadata. Preserve their SQL prefix checks.
pub fn statementKind(comptime P: type) StatementKind {
    if (@hasDecl(P, "kind") and @TypeOf(P.kind) == StatementKind) return P.kind;
    inline for (.{ .{ "SELECT ", .select }, .{ "INSERT ", .insert }, .{ "UPDATE ", .update }, .{ "DELETE ", .delete } }) |pair| {
        if (std.mem.startsWith(u8, P.sql, pair[0])) return pair[1];
    }
    return .other;
}
pub fn Plan(comptime operation: StatementKind, comptime statement: [:0]const u8, comptime A: type, comptime R: type, comptime d: Dialect) type {
    return struct {
        pub const kind = operation;
        pub const sql = statement;
        pub const Args = A;
        pub const Row = R;
        pub const dialect = d;
    };
}
pub fn Builder(comptime table: []const u8, comptime T: type, comptime Options: type) type {
    return struct {
        const Field = std.meta.FieldEnum(T);
        pub fn Key(comptime key: Field) type {
            const K = @FieldType(T, @tagName(key));
            if (@typeInfo(K) == .optional) @compileError("equality requires a non-nullable field");
            return K;
        }
        fn cursorType(comptime field: Field) type {
            const F = @FieldType(T, @tagName(field));
            if (@typeInfo(F) == .optional) @compileError("cursor fields must be non-nullable");
            return F;
        }
        pub fn readPlan(comptime d: Dialect, comptime names: []const u8, comptime R: type, comptime options: Options) type {
            var sql: []const u8 = "SELECT " ++ names ++ " FROM " ++ d.quote(table);
            var capacity: usize = if (options.bind_after) 3 else 2;
            for (options.filters) |f| {
                if ((f.op == .in_list) != (f.list_size != 0)) @compileError("IN requires a positive list_size only");
                capacity += switch (f.op) {
                    .between => 2,
                    .in_list => f.list_size,
                    else => 1,
                };
            }
            @setEvalBranchQuota(4000 + capacity * 1000);
            var args: [capacity]type = undefined;
            var depth: usize = 0;
            var bound: usize = 0;
            for (options.filters, 0..) |filter, i| {
                const field = @tagName(filter.field);
                const F = @FieldType(T, field);
                types_sql.requireFilter(d, F, filter.op);
                if (i == 0 and filter.connector != null) @compileError("first filter cannot have a connector");
                depth += filter.open_groups;
                if (filter.close_groups > depth) @compileError("unexpected closing parenthesis");
                depth -= filter.close_groups;
                const separator = if (i == 0) (if (options.bind_after) " WHERE (" else " WHERE ") else if ((filter.connector orelse options.combine) == .all) " AND " else " OR ";
                if (filter.negate and filter.op != .between and filter.op != .in_list and filter.op != .like) @compileError("negate requires IN, BETWEEN or LIKE");
                const operator = switch (filter.op) {
                    .between => " BETWEEN ",
                    .in_list => " IN (",
                    .like => if (types_sql.family(scalar(F)) == .text) " LIKE " else @compileError("LIKE requires text"),
                    .eq => " = ",
                    .ne => " <> ",
                    .lt => " < ",
                    .lte => " <= ",
                    .gt => " > ",
                    .gte => " >= ",
                    .is_null => " IS NULL",
                    .is_not_null => " IS NOT NULL",
                };
                sql = sql ++ separator;
                for (0..filter.open_groups) |_| sql = sql ++ "(";
                sql = sql ++ d.quote(field) ++ (if (filter.negate) " NOT" else "") ++ operator;
                if (filter.op != .is_null and filter.op != .is_not_null) {
                    const count_args = switch (filter.op) {
                        .between => 2,
                        .in_list => filter.list_size,
                        else => 1,
                    };
                    for (0..count_args) |k| {
                        args[bound] = scalar(F);
                        bound += 1;
                        sql = sql ++ (if (k == 0) "" else if (filter.op == .between) " AND " else ", ") ++ d.param(bound);
                    }
                    if (filter.op == .in_list) sql = sql ++ ")";
                }
                for (0..filter.close_groups) |_| sql = sql ++ ")";
            }
            if (depth != 0) @compileError("unclosed filter group");
            if (options.bind_limit and options.limit != null) @compileError("limit cannot be both bound and constant");
            if (options.bind_offset and options.offset != 0) @compileError("offset cannot be both bound and constant");
            if ((options.offset != 0 or options.bind_offset) and ((options.limit == null and !options.bind_limit) or options.order_by == null)) @compileError("offset requires limit and order_by");
            if (options.bind_after) {
                const field = options.order_by orelse @compileError("cursor requires order_by");
                if (options.offset != 0 or options.bind_offset) @compileError("cursor cannot be combined with offset");
                if (options.limit == null and !options.bind_limit) @compileError("cursor requires limit");
                const comparison = if (options.direction == .asc) " > " else " < ";
                sql = sql ++ (if (options.filters.len == 0) " WHERE " else ") AND ");
                const name = d.quote(@tagName(field));
                args[bound] = cursorType(field);
                bound += 1;
                if (options.tie_breaker) |key| {
                    args[bound] = cursorType(key);
                    sql = sql ++ "(" ++ name ++ ", " ++ d.quote(@tagName(key)) ++ ")" ++ comparison ++ "(" ++ d.param(bound) ++ ", " ++ d.param(bound + 1) ++ ")";
                    bound += 1;
                } else sql = sql ++ name ++ comparison ++ d.param(bound);
            }
            for ([_]?Field{ options.order_by, options.tie_breaker }) |maybe| if (maybe) |key| types_sql.requireOrder(d, @FieldType(T, @tagName(key)));
            const direction = if (options.direction == .asc) " ASC" else " DESC";
            if (options.order_by) |col| sql = sql ++ " ORDER BY " ++ d.quote(@tagName(col)) ++ direction;
            if (options.tie_breaker) |key| {
                if (options.order_by == null or options.order_by.? == key) @compileError("tie_breaker requires a different order_by field");
                sql = sql ++ ", " ++ d.quote(@tagName(key)) ++ direction;
            }
            if (options.limit) |limit| sql = sql ++ std.fmt.comptimePrint(" LIMIT {d}", .{limit});
            if (options.bind_limit) {
                args[bound] = u32;
                bound += 1;
                sql = sql ++ " LIMIT " ++ d.param(bound);
            }
            if (options.bind_offset) {
                args[bound] = u32;
                bound += 1;
                sql = sql ++ " OFFSET " ++ d.param(bound);
            }
            if (options.offset != 0) sql = sql ++ std.fmt.comptimePrint(" OFFSET {d}", .{options.offset});
            return Plan(.select, sql ++ "", @Tuple(args[0..bound]), R, d);
        }
        pub fn writePlan(comptime d: Dialect, comptime cols: []const Field, comptime keys: []const Field, comptime revision: ?Field) type {
            if (keys.len == 0) @compileError("write requires at least one condition");
            @setEvalBranchQuota(4000 + 1500 * (cols.len + keys.len));
            var types: [cols.len + keys.len + @as(usize, @intFromBool(revision != null))]type = undefined;
            var sql: []const u8 = (if (cols.len == 0) "DELETE FROM " else "UPDATE ") ++ d.quote(table);
            for (cols, 0..) |col, i| {
                for (cols[0..i]) |prev| if (prev == col) @compileError("duplicate update field");
                types[i] = @FieldType(T, @tagName(col));
                types_sql.requireSupported(d, types[i]);
                sql = sql ++ (if (i == 0) " SET " else ", ") ++ d.quote(@tagName(col)) ++ " = " ++ d.param(i + 1);
            }
            if (revision) |field| {
                const name = d.quote(@tagName(field));
                sql = sql ++ ", " ++ name ++ " = " ++ name ++ " + 1";
            }
            for (keys, 0..) |key, i| {
                for (keys[0..i]) |prev| if (prev == key) @compileError("duplicate write condition");
                types[cols.len + i] = Key(key);
                types_sql.requireFilter(d, Key(key), .eq);
                sql = sql ++ (if (i == 0) " WHERE " else " AND ") ++ d.quote(@tagName(key)) ++ " = " ++ d.param(cols.len + i + 1);
            }
            if (revision) |field| {
                const name = d.quote(@tagName(field));
                types[types.len - 1] = i64;
                sql = sql ++ " AND " ++ name ++ " = " ++ d.param(types.len) ++ " AND " ++ name ++ " < 9223372036854775807";
            }
            return Plan(if (cols.len == 0) .delete else .update, sql ++ "", @Tuple(&types), void, d);
        }
    };
}
