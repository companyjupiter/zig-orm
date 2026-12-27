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
pub const Combine = enum { all, any };
pub const Direction = enum { asc, desc };
pub const Op = enum { eq, ne, lt, lte, gt, gte, is_null, is_not_null, like, between, in_list };

/// One filter with its source table resolved.
pub const Term = struct {
    Source: type,
    alias: []const u8,
    field: [:0]const u8,
    connector: ?Combine,
    open_groups: usize,
    close_groups: usize,
    op: Op,
    list_size: usize,
    negate: bool,
};
pub fn term(comptime Source: type, comptime alias: []const u8, comptime f: anytype) Term {
    return .{ .Source = Source, .alias = alias, .field = @tagName(f.field), .connector = f.connector, .open_groups = f.open_groups, .close_groups = f.close_groups, .op = f.op, .list_size = f.list_size, .negate = f.negate };
}
pub fn terms(comptime Source: type, comptime alias: []const u8, comptime filters: anytype) []const Term {
    var out: [filters.len]Term = undefined;
    for (filters, &out) |f, *t| t.* = term(Source, alias, f);
    const result = out;
    return &result;
}
/// SQL text with the types it binds, in order.
pub const Fragment = struct { sql: []const u8 = "", args: []const type = &.{} };

/// Boolean expression without its keyword. bound counts earlier parameters.
pub fn conditions(comptime d: Dialect, comptime list: []const Term, comptime combine: Combine, comptime bound: usize) Fragment {
    var sql: []const u8 = "";
    var args: []const type = &.{};
    var depth: usize = 0;
    for (list, 0..) |filter, i| {
        const F = @FieldType(filter.Source, filter.field);
        if ((filter.op == .in_list) != (filter.list_size != 0)) @compileError("IN requires a positive list_size only");
        types_sql.requireFilter(d, F, filter.op);
        if (i == 0 and filter.connector != null) @compileError("first filter cannot have a connector");
        depth += filter.open_groups;
        if (filter.close_groups > depth) @compileError("unexpected closing parenthesis");
        depth -= filter.close_groups;
        if (i != 0) sql = sql ++ if ((filter.connector orelse combine) == .all) " AND " else " OR ";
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
        for (0..filter.open_groups) |_| sql = sql ++ "(";
        sql = sql ++ filter.alias ++ d.quote(filter.field) ++ (if (filter.negate) " NOT" else "") ++ operator;
        if (filter.op != .is_null and filter.op != .is_not_null) {
            const count_args = switch (filter.op) {
                .between => 2,
                .in_list => filter.list_size,
                else => 1,
            };
            for (0..count_args) |k| {
                args = args ++ &[_]type{scalar(F)};
                sql = sql ++ (if (k == 0) "" else if (filter.op == .between) " AND " else ", ") ++ d.param(bound + args.len);
            }
            if (filter.op == .in_list) sql = sql ++ ")";
        }
        for (0..filter.close_groups) |_| sql = sql ++ ")";
    }
    if (depth != 0) @compileError("unclosed filter group");
    return .{ .sql = sql, .args = args };
}
pub fn requirePage(comptime options: anytype, comptime ordered: bool) void {
    if (options.bind_limit and options.limit != null) @compileError("limit cannot be both bound and constant");
    if (options.bind_offset and options.offset != 0) @compileError("offset cannot be both bound and constant");
    if ((options.offset != 0 or options.bind_offset) and ((options.limit == null and !options.bind_limit) or !ordered)) @compileError("offset requires limit and order_by");
}
pub fn page(comptime d: Dialect, comptime options: anytype, comptime bound: usize) Fragment {
    var sql: []const u8 = "";
    var args: []const type = &.{};
    if (options.limit) |limit| sql = sql ++ std.fmt.comptimePrint(" LIMIT {d}", .{limit});
    if (options.bind_limit) {
        args = args ++ &[_]type{u32};
        sql = sql ++ " LIMIT " ++ d.param(bound + args.len);
    }
    if (options.bind_offset) {
        args = args ++ &[_]type{u32};
        sql = sql ++ " OFFSET " ++ d.param(bound + args.len);
    }
    if (options.offset != 0) sql = sql ++ std.fmt.comptimePrint(" OFFSET {d}", .{options.offset});
    return .{ .sql = sql, .args = args };
}
pub fn orderBy(comptime d: Dialect, comptime Source: type, comptime alias: []const u8, comptime field: []const u8, comptime direction: Direction) []const u8 {
    types_sql.requireOrder(d, @FieldType(Source, field));
    return alias ++ d.quote(field) ++ if (direction == .asc) " ASC" else " DESC";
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
            return keyedPlan(d, names, R, options, null);
        }
        /// last_key ends the ORDER BY unless the options already sort by it.
        pub fn keyedPlan(comptime d: Dialect, comptime names: []const u8, comptime R: type, comptime options: Options, comptime last_key: ?Field) type {
            var capacity: usize = 3;
            for (options.filters) |f| capacity += @max(2, f.list_size);
            @setEvalBranchQuota(20_000 + capacity * 1000);
            const where = conditions(d, terms(T, "", options.filters), options.combine, 0);
            var args = where.args;
            var sql: []const u8 = "SELECT " ++ names ++ " FROM " ++ d.quote(table);
            if (options.filters.len != 0) sql = sql ++ (if (options.bind_after) " WHERE (" else " WHERE ") ++ where.sql;
            requirePage(options, options.order_by != null);
            if (options.bind_after) {
                const field = options.order_by orelse @compileError("cursor requires order_by");
                if (options.offset != 0 or options.bind_offset) @compileError("cursor cannot be combined with offset");
                if (options.limit == null and !options.bind_limit) @compileError("cursor requires limit");
                const comparison = if (options.direction == .asc) " > " else " < ";
                sql = sql ++ (if (options.filters.len == 0) " WHERE " else ") AND ");
                const name = d.quote(@tagName(field));
                args = args ++ &[_]type{cursorType(field)};
                if (options.tie_breaker) |key| {
                    args = args ++ &[_]type{cursorType(key)};
                    sql = sql ++ "(" ++ name ++ ", " ++ d.quote(@tagName(key)) ++ ")" ++ comparison ++ "(" ++ d.param(args.len - 1) ++ ", " ++ d.param(args.len) ++ ")";
                } else sql = sql ++ name ++ comparison ++ d.param(args.len);
            }
            if (options.order_by) |col| sql = sql ++ " ORDER BY " ++ orderBy(d, T, "", @tagName(col), options.direction);
            if (options.tie_breaker) |key| {
                if (options.order_by == null or options.order_by.? == key) @compileError("tie_breaker requires a different order_by field");
                sql = sql ++ ", " ++ orderBy(d, T, "", @tagName(key), options.direction);
            }
            if (last_key) |key| if (options.order_by != key and options.tie_breaker != key) {
                sql = sql ++ (if (options.order_by == null) " ORDER BY " else ", ") ++ orderBy(d, T, "", @tagName(key), options.direction);
            };
            const tail = page(d, options, args.len);
            return Plan(.select, sql ++ tail.sql ++ "", @Tuple(args ++ tail.args), R, d);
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
