const std = @import("std");
pub const Db = @import("sqlite.zig");
pub const Dialect = enum {
    sqlite,
    duckdb,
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
        pub const Field = std.meta.FieldEnum(T);
        pub const Row = T;
        pub const table_name = table;
        pub fn quotedTable(comptime d: Dialect) []const u8 {
            return d.quote(table);
        }

        pub const TableOptions = struct {
            temporary: bool = false,
            primary_key: []const Field = &.{},
        };

        pub fn columnType(comptime d: Dialect, comptime name: []const u8) []const u8 {
            const F = @FieldType(T, name);
            const optional = @typeInfo(F) == .optional;
            const Base = if (optional) @typeInfo(F).optional.child else F;
            return switch (Base) {
                i64 => "BIGINT",
                f64 => if (d == .postgres) "DOUBLE PRECISION" else "DOUBLE",
                bool => "BOOLEAN",
                []const u8 => if (d == .duckdb) "VARCHAR" else "TEXT",
                else => @compileError("unsupported table column type: " ++ name),
            };
        }

        fn definition(comptime d: Dialect, comptime name: []const u8) []const u8 {
            const optional = @typeInfo(@FieldType(T, name)) == .optional;
            return d.quote(name) ++ " " ++ columnType(d, name) ++ (if (optional) " NULL" else " NOT NULL");
        }

        /// Compare model declarations only. The caller must verify the live schema.
        pub fn addColumnFrom(comptime d: Dialect, comptime Old: type) type {
            if (!std.mem.eql(u8, Old.table_name, table)) @compileError("migration table mismatch");
            for (std.meta.fieldNames(Old.Row)) |name| {
                if (!@hasField(T, name)) @compileError("migration removes a field");
                if (@FieldType(Old.Row, name) != @FieldType(T, name)) @compileError("migration changes a field type");
            }
            var added: ?[]const u8 = null;
            for (std.meta.fieldNames(T)) |name| {
                if (@hasField(Old.Row, name)) continue;
                if (added != null) @compileError("add one column at a time");
                if (@typeInfo(@FieldType(T, name)) != .optional) @compileError("added field must be optional");
                added = name;
            }
            const name = added orelse @compileError("no added column");
            return Plan("ALTER TABLE " ++ d.quote(table) ++ " ADD COLUMN " ++ definition(d, name) ++ "", @Tuple(&.{}), void, d);
        }

        pub fn createTable(comptime d: Dialect, comptime options: TableOptions) type {
            const fields = std.meta.fieldNames(T);
            if (fields.len == 0) @compileError("empty table");
            var sql: []const u8 = (if (options.temporary) "CREATE TEMPORARY TABLE " else "CREATE TABLE ") ++ d.quote(table) ++ " (";
            for (fields, 0..) |name, i| {
                sql = sql ++ (if (i == 0) "" else ", ") ++ definition(d, name);
            }
            if (options.primary_key.len != 0) {
                sql = sql ++ ", PRIMARY KEY (";
                for (options.primary_key, 0..) |key, i| {
                    const name = @tagName(key);
                    const F = @FieldType(T, name);
                    if (@typeInfo(F) == .optional) @compileError("nullable primary key");
                    if ((d == .mysql or d == .mariadb) and F == []const u8) @compileError("TEXT primary key requires an explicit MySQL index length");
                    for (options.primary_key[0..i]) |prev| if (prev == key) @compileError("duplicate primary key field");
                    sql = sql ++ (if (i == 0) "" else ", ") ++ d.quote(name);
                }
                sql = sql ++ ")";
            }
            return Plan(sql ++ ")", @Tuple(&.{}), void, d);
        }

        pub const IndexColumn = struct {
            prefix: ?u16 = null,
            field: Field,
            direction: enum { asc, desc } = .asc,
        };
        pub const IndexOptions = struct { unique: bool = false };

        pub fn createIndex(comptime d: Dialect, comptime name: []const u8, comptime cols: []const IndexColumn, comptime options: IndexOptions) type {
            if (cols.len == 0) @compileError("empty index");
            var sql: []const u8 = (if (options.unique) "CREATE UNIQUE INDEX " else "CREATE INDEX ") ++ d.quote(name) ++ " ON " ++ d.quote(table) ++ " (";
            for (cols, 0..) |col, i| {
                for (cols[0..i]) |prev| if (prev.field == col.field) @compileError("duplicate index field");
                const field_name = @tagName(col.field);
                const F = @FieldType(T, field_name);
                const Base = if (@typeInfo(F) == .optional) @typeInfo(F).optional.child else F;
                const mysql = d == .mysql or d == .mariadb;
                sql = sql ++ (if (i == 0) "" else ", ") ++ d.quote(field_name);
                if (col.prefix) |length| {
                    if (!mysql) @compileError("index prefixes require MySQL or MariaDB");
                    if (Base != []const u8) @compileError("index prefixes require a TEXT field");
                    if (length == 0) @compileError("index prefix must be positive");
                    sql = sql ++ std.fmt.comptimePrint("({d})", .{length});
                } else if (mysql and Base == []const u8) @compileError("TEXT index requires an explicit MySQL prefix length");
                sql = sql ++ (if (col.direction == .desc) " DESC" else " ASC");
            }
            return Plan(sql ++ ")", @Tuple(&.{}), void, d);
        }

        pub fn join(comptime d: Dialect, comptime Right: type, comptime kind: enum { inner, left }, comptime lhs: Field, comptime rhs: Right.Field, comptime left_cols: []const Field, comptime right_cols: []const Right.Field) type {
            const L = @FieldType(T, @tagName(lhs));
            const R = @FieldType(Right.Row, @tagName(rhs));
            const left_type = if (@typeInfo(L) == .optional) @typeInfo(L).optional.child else L;
            const right_type = if (@typeInfo(R) == .optional) @typeInfo(R).optional.child else R;
            if (left_type != right_type) @compileError("incompatible join key types");
            const n = left_cols.len + right_cols.len;
            if (n == 0) @compileError("empty join projection");
            @setEvalBranchQuota(4000 + 1000 * n);
            var names: [n][:0]const u8 = undefined;
            var types: [n]type = undefined;
            var sql: []const u8 = "SELECT ";
            var i: usize = 0;
            for (.{ left_cols, right_cols }, 0..) |cols, side| {
                const prefix = if (side == 0) "left_" else "right_";
                const alias = if (side == 0) "l." else "r.";
                const Source = if (side == 0) T else Right.Row;
                for (cols, 0..) |col, j| {
                    for (cols[0..j]) |previous| if (previous == col) @compileError("duplicate join projection");
                    const name = @tagName(col);
                    const F = @FieldType(Source, name);
                    names[i] = prefix ++ name;
                    types[i] = if (side == 1 and kind == .left and @typeInfo(F) != .optional) ?F else F;
                    sql = sql ++ (if (i == 0) "" else ", ") ++ alias ++ d.quote(name) ++ " AS " ++ d.quote(names[i]);
                    i += 1;
                }
            }
            const Result = @Struct(.auto, null, &names, &types, &@splat(.{}));
            const op = if (kind == .left) " LEFT JOIN " else " INNER JOIN ";
            return Plan(sql ++ " FROM " ++ d.quote(table) ++ " AS l" ++ op ++ d.quote(Right.table_name) ++ " AS r ON l." ++ d.quote(@tagName(lhs)) ++ " = r." ++ d.quote(@tagName(rhs)), @Tuple(&.{}), Result, d);
        }

        fn Key(comptime key: Field) type {
            const K = @FieldType(T, @tagName(key));
            if (@typeInfo(K) == .optional) @compileError("equality requires a non-nullable field");
            return K;
        }
        pub fn insert(comptime d: Dialect) type {
            return insertMany(d, 1);
        }
        fn BatchArgs(comptime size: usize) type {
            if (size == 0) @compileError("empty insert batch");
            const fields = std.meta.fieldNames(T);
            if (fields.len == 0) @compileError("empty insert model");
            if (size > 65535 / fields.len) @compileError("too many insert parameters");
            const total = size * fields.len;
            @setEvalBranchQuota(4000 + 1500 * total);
            var types: [total]type = undefined;
            for (0..total) |i| types[i] = @FieldType(T, fields[i % fields.len]);
            return @Tuple(&types);
        }
        /// Bind rows in declaration order, one complete row before the next.
        pub fn insertMany(comptime d: Dialect, comptime size: usize) type {
            const Args = BatchArgs(size);
            const fields = std.meta.fieldNames(T);
            @setEvalBranchQuota(4000 + 1500 * size * fields.len);
            var sql: []const u8 = "INSERT INTO " ++ d.quote(table) ++ " (";
            for (fields, 0..) |name, i| sql = sql ++ (if (i == 0) "" else ", ") ++ d.quote(name);
            sql = sql ++ ") VALUES ";
            for (0..size) |r| {
                sql = sql ++ (if (r == 0) "(" else ", (");
                for (0..fields.len) |i| {
                    const index = r * fields.len + i;
                    sql = sql ++ (if (i == 0) "" else ", ") ++ d.param(index + 1);
                }
                sql = sql ++ ")";
            }
            return Plan(sql ++ "", Args, void, d);
        }
        pub fn batchArgs(comptime size: usize, rows: *const [size]T) BatchArgs(size) {
            var args: BatchArgs(size) = undefined;
            const names = comptime std.meta.fieldNames(T);
            inline for (0..size) |r| {
                inline for (names, 0..) |name, i| args[r * names.len + i] = @field(rows[r], name);
            }
            return args;
        }
        /// Empty updates mean DO NOTHING for the specified unique constraint.
        pub fn onConflict(comptime d: Dialect, comptime keys: []const Field, comptime updates: []const Field) type {
            return onConflictMany(d, 1, keys, updates);
        }
        pub fn onConflictMany(comptime d: Dialect, comptime size: usize, comptime keys: []const Field, comptime updates: []const Field) type {
            if (d != .sqlite and d != .postgres and d != .duckdb) @compileError("onConflict requires SQLite, PostgreSQL or DuckDB");
            if (keys.len == 0) @compileError("missing conflict target");
            const base = insertMany(d, size);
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
        /// Each collision takes the selected values from its own incoming row.
        pub fn onDuplicateMany(comptime d: Dialect, comptime size: usize, comptime updates: []const Field) type {
            if (d != .mysql and d != .mariadb) @compileError("onDuplicateMany requires MySQL or MariaDB");
            if (updates.len == 0) @compileError("empty duplicate update list");
            const batch = insertMany(d, size);
            const alias = d.quote(if (std.ascii.eqlIgnoreCase(table, "incoming")) "incoming_row" else "incoming");
            var sql: []const u8 = batch.sql;
            if (d == .mysql) sql = sql ++ " AS " ++ alias;
            sql = sql ++ " ON DUPLICATE KEY UPDATE ";
            for (updates, 0..) |field, i| {
                for (updates[0..i]) |prev| if (prev == field) @compileError("duplicate update field");
                const col = d.quote(@tagName(field));
                const value = if (d == .mysql) alias ++ "." ++ col else "VALUES(" ++ col ++ ")";
                sql = sql ++ (if (i == 0) "" else ", ") ++ col ++ " = " ++ value;
            }
            return Plan(sql ++ "", batch.Args, void, d);
        }
        pub fn checkedSelect(comptime d: Dialect, comptime sql: []const u8) type {
            return @import("checked.zig").select(@This(), d, sql);
        }
        pub fn select(comptime d: Dialect, comptime cols: []const Field, comptime key: Field) type {
            _ = Key(key);
            return find(d, cols, .{ .filters = &.{.{ .field = key }} });
        }
        pub const Combine = enum { all, any };
        pub const Filter = struct {
            connector: ?Combine = null,
            open_groups: usize = 0,
            close_groups: usize = 0,
            field: Field,
            op: enum { eq, ne, lt, lte, gt, gte, is_null, is_not_null } = .eq,
        };
        pub const Options = struct {
            filters: []const Filter = &.{},
            combine: Combine = .all,
            order_by: ?Field = null,
            direction: enum { asc, desc } = .asc,
            tie_breaker: ?Field = null,
            limit: ?u32 = null,
            offset: u32 = 0,
            bind_limit: bool = false,
            bind_offset: bool = false,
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
            var args: [options.filters.len + 2]type = undefined;
            var depth: usize = 0;
            var bound: usize = 0;
            for (options.filters, 0..) |filter, i| {
                const field = @tagName(filter.field);
                const F = @FieldType(T, field);
                if (i == 0 and filter.connector != null) @compileError("first filter cannot have a connector");
                depth += filter.open_groups;
                if (filter.close_groups > depth) @compileError("unexpected closing parenthesis");
                depth -= filter.close_groups;
                const separator = if (i == 0) " WHERE " else if ((filter.connector orelse options.combine) == .all) " AND " else " OR ";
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
                sql = sql ++ separator;
                for (0..filter.open_groups) |_| sql = sql ++ "(";
                sql = sql ++ d.quote(field) ++ operator;
                if (filter.op != .is_null and filter.op != .is_not_null) {
                    args[bound] = if (@typeInfo(F) == .optional) @typeInfo(F).optional.child else F;
                    bound += 1;
                    sql = sql ++ d.param(bound);
                }
                for (0..filter.close_groups) |_| sql = sql ++ ")";
            }
            if (depth != 0) @compileError("unclosed filter group");
            if (options.bind_limit and options.limit != null) @compileError("limit cannot be both bound and constant");
            if (options.bind_offset and options.offset != 0) @compileError("offset cannot be both bound and constant");
            if ((options.offset != 0 or options.bind_offset) and ((options.limit == null and !options.bind_limit) or options.order_by == null)) @compileError("offset requires limit and order_by");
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
            return Plan(sql ++ "", @Tuple(args[0..bound]), R, d);
        }
        pub fn update(comptime d: Dialect, comptime col: Field, comptime key: Field) type {
            return updateFields(d, &.{col}, &.{key});
        }
        pub fn updateFields(comptime d: Dialect, comptime cols: []const Field, comptime keys: []const Field) type {
            if (cols.len == 0) @compileError("empty update field list");
            return writePlan(d, cols, keys);
        }
        pub fn delete(comptime d: Dialect, comptime key: Field) type {
            return deleteBy(d, &.{key});
        }
        pub fn deleteBy(comptime d: Dialect, comptime keys: []const Field) type {
            return writePlan(d, &.{}, keys);
        }
        fn writePlan(comptime d: Dialect, comptime cols: []const Field, comptime keys: []const Field) type {
            if (keys.len == 0) @compileError("write requires at least one condition");
            @setEvalBranchQuota(4000 + 1500 * (cols.len + keys.len));
            var types: [cols.len + keys.len]type = undefined;
            var sql: []const u8 = (if (cols.len == 0) "DELETE FROM " else "UPDATE ") ++ d.quote(table);
            for (cols, 0..) |col, i| {
                for (cols[0..i]) |prev| if (prev == col) @compileError("duplicate update field");
                types[i] = @FieldType(T, @tagName(col));
                sql = sql ++ (if (i == 0) " SET " else ", ") ++ d.quote(@tagName(col)) ++ " = " ++ d.param(i + 1);
            }
            for (keys, 0..) |key, i| {
                for (keys[0..i]) |prev| if (prev == key) @compileError("duplicate write condition");
                types[cols.len + i] = Key(key);
                sql = sql ++ (if (i == 0) " WHERE " else " AND ") ++ d.quote(@tagName(key)) ++ " = " ++ d.param(cols.len + i + 1);
            }
            return Plan(sql ++ "", @Tuple(&types), void, d);
        }
    };
}
test {
    _ = @import("tests.zig");
}
pub const Postgres = @import("postgres.zig");
pub const MySql = @import("mysql.zig");
pub const DuckDb = @import("duckdb.zig");
pub const Diagnostic = @import("diagnostic.zig");
