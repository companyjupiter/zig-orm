//! Typed query plans and database adapters. See docs/compatibility.md for the 3.x contract.
pub const version = "3.2.0";
const std = @import("std");
const scalar = types_sql.scalar;
pub const Db = @import("sqlite.zig");
/// Name the owned result type when returning rows across a function boundary.
pub const OwnedResult = @import("owned.zig").Result;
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
    fn param(d: Dialect, n: usize) []const u8 {
        return if (d == .postgres) std.fmt.comptimePrint("${d}", .{n}) else "?";
    }
};
pub const ErrorClass = enum { admission, buffer, connection, other };
/// Classify errors without dropping the original driver error.
pub fn classifyError(err: anyerror) ErrorClass {
    return switch (err) {
        error.PoolExhausted, error.ConnectionUnavailable, error.Timeout, error.Canceled => .admission,
        error.RowBufferTooSmall, error.TextBufferTooSmall => .buffer,
        error.ConnectionLost, error.ResetFailed, error.ConnectionBusy, error.QueryTimeout => .connection,
        else => .other,
    };
}

/// Common pool admission failures. Opening a driver may propagate additional errors.
pub const AdmissionError = error{ PoolExhausted, ConnectionUnavailable, Timeout, Canceled };
pub const BufferError = error{ RowBufferTooSmall, TextBufferTooSmall };
pub const StatementKind = enum { select, insert, update, delete, ddl, other };
/// Raw plans predate kind metadata. Preserve their SQL prefix checks.
pub fn statementKind(comptime P: type) StatementKind {
    if (@hasDecl(P, "kind") and @TypeOf(P.kind) == StatementKind) return P.kind;
    inline for (.{ .{ "SELECT ", .select }, .{ "INSERT ", .insert }, .{ "UPDATE ", .update }, .{ "DELETE ", .delete } }) |pair| {
        if (std.mem.startsWith(u8, P.sql, pair[0])) return pair[1];
    }
    return .other;
}
fn Plan(comptime operation: StatementKind, comptime statement: [:0]const u8, comptime A: type, comptime R: type, comptime d: Dialect) type {
    return struct {
        pub const kind = operation;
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
            identity: ?Field = null,
            primary_key: []const Field = &.{},
        };

        pub fn columnType(comptime d: Dialect, comptime name: []const u8) []const u8 {
            const F = @FieldType(T, name);
            const Base = scalar(F);
            return switch (Base) {
                Date, Timestamp => if (d == .sqlite) "BIGINT" else @compileError("temporal wrapper requires SQLite"),
                Blob, Uuid => if (d == .sqlite) "BLOB" else @compileError("binary wrapper requires SQLite"),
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
            return Plan(.ddl, "ALTER TABLE " ++ d.quote(table) ++ " ADD COLUMN " ++ definition(d, name) ++ "", @Tuple(&.{}), void, d);
        }

        pub fn createTable(comptime d: Dialect, comptime options: TableOptions) type {
            const fields = std.meta.fieldNames(T);
            if (fields.len == 0) @compileError("empty table");
            var sql: []const u8 = (if (options.temporary) "CREATE TEMPORARY TABLE " else "CREATE TABLE ") ++ d.quote(table) ++ " (";
            for (fields, 0..) |name, i| {
                sql = sql ++ (if (i == 0) "" else ", ");
                if (options.identity != null and std.mem.eql(u8, name, @tagName(options.identity.?))) {
                    if (@FieldType(T, name) != i64 or options.primary_key.len != 0) @compileError("identity requires a single i64 key without primary_key");
                    sql = sql ++ d.quote(name) ++ switch (d) {
                        .sqlite => " INTEGER PRIMARY KEY NOT NULL",
                        .postgres => " BIGINT GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY",
                        .mysql, .mariadb => " BIGINT AUTO_INCREMENT PRIMARY KEY",
                        .duckdb => @compileError("DuckDB identity requires an explicit sequence"),
                    };
                } else sql = sql ++ definition(d, name);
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
            return Plan(.ddl, sql ++ ")", @Tuple(&.{}), void, d);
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
                const Base = scalar(F);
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
            return Plan(.ddl, sql ++ ")", @Tuple(&.{}), void, d);
        }

        const JoinKind = enum { inner, left };
        pub fn join(comptime d: Dialect, comptime Right: type, comptime kind: JoinKind, comptime lhs: Field, comptime rhs: Right.Field, comptime left_cols: []const Field, comptime right_cols: []const Right.Field) type {
            return joinVia(d, Right, kind, lhs, rhs, left_cols, right_cols, null);
        }
        pub fn joinVia(comptime d: Dialect, comptime Right: type, comptime kind: JoinKind, comptime lhs: Field, comptime rhs: Right.Field, comptime left_cols: []const Field, comptime right_cols: []const Right.Field, comptime through: anytype) type {
            const L = @FieldType(T, @tagName(lhs));
            const R = @FieldType(Right.Row, @tagName(rhs));
            if (scalar(L) != scalar(R)) @compileError("incompatible join key types");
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
            const from = " FROM " ++ d.quote(table) ++ " AS l";
            const to = op ++ d.quote(Right.table_name) ++ " AS r ON ";
            const a = "l." ++ d.quote(@tagName(lhs));
            const b = "r." ++ d.quote(@tagName(rhs));
            const link = if (@TypeOf(through) == @TypeOf(null))
                to ++ a ++ " = " ++ b
            else
                op ++ through.model.quotedTable(d) ++ " AS j ON " ++
                    a ++ " = j." ++ d.quote(@tagName(through.left)) ++
                    to ++ "j." ++ d.quote(@tagName(through.right)) ++ " = " ++ b;
            return Plan(.select, sql ++ from ++ link, @Tuple(&.{}), Result, d);
        }

        fn Key(comptime key: Field) type {
            const K = @FieldType(T, @tagName(key));
            if (@typeInfo(K) == .optional) @compileError("equality requires a non-nullable field");
            return K;
        }
        pub fn insert(comptime d: Dialect) type {
            return insertMany(d, 1);
        }
        pub fn insertGenerated(comptime d: Dialect, comptime key: Field) type {
            if (@FieldType(T, @tagName(key)) != i64) @compileError("expected i64 identity");
            const fields = std.meta.fieldNames(T);
            var types: [fields.len - 1]type = undefined;
            var names: []const u8 = "";
            var markers: []const u8 = "";
            var n: usize = 0;
            for (fields) |name| {
                if (std.mem.eql(u8, name, @tagName(key))) continue;
                const sep = if (n == 0) "" else ", ";
                types[n] = @FieldType(T, name);
                names = names ++ sep ++ d.quote(name);
                markers = markers ++ sep ++ d.param(n + 1);
                n += 1;
            }
            const suffix = if (n != 0) " (" ++ names ++ ") VALUES (" ++ markers ++ ")" else if (d == .mysql or d == .mariadb) " () VALUES ()" else " DEFAULT VALUES";
            return Plan(.insert, "INSERT INTO " ++ d.quote(table) ++ suffix, @Tuple(&types), void, d);
        }

        pub fn returning(comptime Write: type, comptime cols: []const Field) type {
            const d = Write.dialect;
            if (d == .mysql or d == .mariadb) @compileError("RETURNING unsupported by this driver");
            if (Write.Row != void or !(std.mem.startsWith(u8, Write.sql, "INSERT INTO " ++ d.quote(table) ++ " ") or std.mem.startsWith(u8, Write.sql, "UPDATE " ++ d.quote(table) ++ " ") or std.mem.startsWith(u8, Write.sql, "DELETE FROM " ++ d.quote(table) ++ " "))) @compileError("expected a write for this table");
            var sql: []const u8 = Write.sql ++ " RETURNING ";
            for (cols, 0..) |col, i| sql = sql ++ (if (i == 0) "" else ", ") ++ d.quote(@tagName(col));
            return Plan(statementKind(Write), sql ++ "", Write.Args, find(d, cols, .{}).Row, d);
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
            return Plan(.insert, sql ++ "", Args, void, d);
        }
        /// Atomic for transactional tables. Each subplan stays within the live bind limit.
        pub fn insertBatched(db: anytype, comptime d: Dialect, rows: []const T) !void {
            if (rows.len == 0) return;
            const Driver = @TypeOf(db);
            const Work = struct {
                fn apply(conn: Driver, items: []const T) !void {
                    const max = if (d == .sqlite) conn.parameterLimit() else @as(usize, 65535);
                    const width = comptime std.meta.fieldNames(T).len;
                    if (max < width) return error.ParameterLimit;
                    var rest = items;
                    inline for (.{ 16, 8, 4, 2, 1 }) |n| {
                        if (comptime n * width <= 65535) {
                            while (rest.len >= n and max >= n * width) {
                                _ = try conn.run(insertMany(d, n), batchArgs(n, rest[0..n]));
                                rest = rest[n..];
                            }
                        }
                    }
                }
            };
            try db.transaction(rows, Work.apply);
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
            return Plan(.insert, sql ++ "", base.Args, void, d);
        }
        /// Any unique-key collision updates the chosen field with the final argument.
        pub fn onDuplicateUpdate(comptime d: Dialect, comptime col: Field) type {
            if (d != .mysql and d != .mariadb) @compileError("onDuplicateUpdate requires MySQL or MariaDB");
            const fields = std.meta.fieldNames(T);
            var types: [fields.len + 1]type = undefined;
            for (fields, 0..) |name, i| types[i] = @FieldType(T, name);
            types[fields.len] = @FieldType(T, @tagName(col));
            return Plan(.insert, insert(d).sql ++ " ON DUPLICATE KEY UPDATE " ++ d.quote(@tagName(col)) ++ " = ?", @Tuple(&types), void, d);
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
            return Plan(.insert, sql ++ "", batch.Args, void, d);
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
            op: enum { eq, ne, lt, lte, gt, gte, is_null, is_not_null, like, between, in_list } = .eq,
            list_size: usize = 0,
            negate: bool = false,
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
            /// Bind the last order key and optional tie-breaker after filters.
            bind_after: bool = false,
        };
        // Only SELECT plans vary with the filter mask. Runtime values never
        // participate in SQL generation or the plan's type identity.
        fn activeFilters(comptime options: Options, comptime mask: usize) Options {
            comptime {
                var filters: [@popCount(mask)]Filter = undefined;
                var used = 0;
                for (options.filters, 0..) |filter, i| {
                    if (mask & (@as(usize, 1) << i) == 0) continue;
                    filters[used] = filter;
                    used += 1;
                }
                const selected = filters;
                var result = options;
                result.filters = &selected;
                return result;
            }
        }

        /// Runtime optional predicates. Null skips a predicate. Append required pagination arguments after filter values.
        pub fn search(db: anytype, allocator: std.mem.Allocator, comptime d: Dialect, comptime cols: []const Field, comptime options: Options, values: anytype) !OwnedResult(find(d, cols, .{}).Row) {
            const n = options.filters.len;
            if (n > 6) @compileError("search supports at most six filters");
            const page_args = comptime blk: {
                var page = options;
                page.filters = &.{};
                break :blk std.meta.fieldNames(find(d, cols, page).Args).len;
            };
            if (values.len != n + page_args) @compileError("search requires one optional value per filter followed by all bound pagination arguments");
            var mask: usize = 0;
            inline for (options.filters, 0..) |f, i| {
                if (f.connector != null or f.open_groups != 0 or f.close_groups != 0 or f.op == .in_list or f.op == .between or f.op == .is_null or f.op == .is_not_null) @compileError("search needs simple single-value predicates");
                if (values[i] != null) mask |= @as(usize, 1) << i;
            }
            inline for (0..(@as(usize, 1) << n)) |bits| {
                if (mask == bits) {
                    const Query = find(d, cols, activeFilters(options, bits));
                    var args: Query.Args = undefined;
                    comptime var index: usize = 0;
                    inline for (0..n) |i| if (bits & (@as(usize, 1) << i) != 0) {
                        args[index] = values[i].?;
                        index += 1;
                    };
                    inline for (0..page_args) |j| args[index + j] = values[n + j];
                    return db.fetchAll(allocator, Query, args);
                }
            }
            unreachable;
        }

        pub fn find(comptime d: Dialect, comptime cols: []const Field, comptime options: Options) type {
            return project(d, cols, options, false);
        }
        /// Deduplicate complete projected rows before pagination.
        pub fn findDistinct(comptime d: Dialect, comptime cols: []const Field, comptime options: Options) type {
            for ([_]?Field{ options.order_by, options.tie_breaker }) |maybe| {
                if (maybe) |key| {
                    for (cols) |col| {
                        if (col == key) break;
                    } else @compileError("DISTINCT ordering requires a projected field");
                }
            }
            return project(d, cols, options, true);
        }
        /// Include one row for each distinct tuple, including tuples containing NULL.
        pub fn countDistinct(comptime d: Dialect, comptime cols: []const Field, comptime options: Options) type {
            const Sub = findDistinct(d, cols, .{ .filters = options.filters, .combine = options.combine });
            return Plan(.select, "SELECT COUNT(*) AS " ++ d.quote("total") ++ " FROM (" ++ Sub.sql ++ ") AS distinct_rows", Sub.Args, struct { total: i64 }, d);
        }
        fn project(comptime d: Dialect, comptime cols: []const Field, comptime options: Options, comptime distinct: bool) type {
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
            return readPlan(d, if (distinct) "DISTINCT " ++ names else names, R, options);
        }
        fn existencePlan(comptime d: Dialect, comptime options: Options) type {
            // A text marker has a consistent wire type on every supported driver.
            return readPlan(d, "'1'", struct { marker: []const u8 }, .{ .filters = options.filters, .combine = options.combine, .limit = 1 });
        }

        /// Test for a matching row without loading model fields or applying pagination.
        pub fn exists(db: anytype, comptime d: Dialect, comptime options: Options, args: existencePlan(d, options).Args) !bool {
            var rows = try db.query(existencePlan(d, options), args);
            defer rows.close();
            return try rows.next() != null;
        }

        /// Count all matching rows without applying the page's ordering or limit.
        pub fn count(comptime d: Dialect, comptime options: Options) type {
            return readPlan(d, "COUNT(*) AS " ++ d.quote("total"), struct { total: i64 }, .{ .filters = options.filters, .combine = options.combine });
        }
        fn cursorType(comptime field: Field) type {
            const F = @FieldType(T, @tagName(field));
            if (@typeInfo(F) == .optional) @compileError("cursor fields must be non-nullable");
            return F;
        }
        fn readPlan(comptime d: Dialect, comptime names: []const u8, comptime R: type, comptime options: Options) type {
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
                if (i == 0 and filter.connector != null) @compileError("first filter cannot have a connector");
                depth += filter.open_groups;
                if (filter.close_groups > depth) @compileError("unexpected closing parenthesis");
                depth -= filter.close_groups;
                const separator = if (i == 0) (if (options.bind_after) " WHERE (" else " WHERE ") else if ((filter.connector orelse options.combine) == .all) " AND " else " OR ";
                if (filter.negate and filter.op != .between and filter.op != .in_list and filter.op != .like) @compileError("negate requires IN, BETWEEN or LIKE");
                const operator = switch (filter.op) {
                    .between => " BETWEEN ",
                    .in_list => " IN (",
                    .like => if (F == []const u8 or F == ?[]const u8) " LIKE " else @compileError("LIKE requires text"),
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
        /// One numeric summary. A null group returns one row even on empty input.
        pub fn summarize(comptime d: Dialect, comptime value: Field, comptime group: ?Field, comptime having_min_count: bool) type {
            const V = @FieldType(T, @tagName(value));
            const N = scalar(V);
            if (N != i64 and N != f64) @compileError("expected a numeric aggregate field");
            const col = d.quote(@tagName(value));
            const key = if (group) |g| d.quote(@tagName(g)) else "";
            const Result = if (group) |g| struct { key: @FieldType(T, @tagName(g)), total: i64, sum: ?f64, avg: ?f64, min: ?N, max: ?N } else struct { total: i64, sum: ?f64, avg: ?f64, min: ?N, max: ?N };
            var sql: []const u8 = "SELECT " ++ (if (group != null) key ++ ", " else "") ++ "COUNT(*)";
            for (.{ "SUM", "AVG" }) |op| {
                const expr = op ++ "(" ++ col ++ ")";
                sql = sql ++ ", " ++ switch (d) {
                    .mysql, .mariadb => "(" ++ expr ++ " + 0e0)",
                    .sqlite => "CAST(" ++ expr ++ " AS REAL)",
                    .postgres, .duckdb => "CAST(" ++ expr ++ " AS DOUBLE PRECISION)",
                };
            }
            sql = sql ++ ", MIN(" ++ col ++ "), MAX(" ++ col ++ ") FROM " ++ d.quote(table);
            if (group != null) sql = sql ++ " GROUP BY " ++ key;
            if (having_min_count) sql = sql ++ " HAVING COUNT(*) >= " ++ d.param(1);
            return Plan(.select, sql ++ "", if (having_min_count) @Tuple(&.{i64}) else @Tuple(&.{}), Result, d);
        }

        /// A single-column subquery carries its own dialect and binding tuple.
        pub fn whereIn(comptime cols: []const Field, comptime key: Field, comptime Sub: type, comptime mode: enum { subquery, cte }) type {
            const d = Sub.dialect;
            const names = std.meta.fieldNames(Sub.Row);
            if (names.len != 1 or !std.mem.startsWith(u8, Sub.sql, "SELECT ")) @compileError("expected a single column SELECT");
            if (@FieldType(Sub.Row, names[0]) != @FieldType(T, @tagName(key))) @compileError("incompatible subquery key");
            const base = find(d, cols, .{});
            const alias = d.quote(if (std.ascii.eqlIgnoreCase(table, "orm_keys")) "orm_keys_2" else "orm_keys");
            const prefix = if (mode == .cte) "WITH " ++ alias ++ " AS (" ++ Sub.sql ++ ") " else "";
            const source = if (mode == .cte) "SELECT * FROM " ++ alias else Sub.sql;
            return Plan(.select, prefix ++ base.sql ++ " WHERE " ++ d.quote(@tagName(key)) ++ " IN (" ++ source ++ ")", Sub.Args, base.Row, d);
        }

        /// Opt-in lifecycle plans. Timestamps are Unix seconds from the database.
        pub fn tracked(comptime d: Dialect, comptime key: Field) type {
            if (key == .created_at or key == .updated_at or key == .deleted_at) @compileError("managed timestamp cannot be the lookup key");
            if (@FieldType(T, "created_at") != i64 or @FieldType(T, "updated_at") != i64 or @FieldType(T, "deleted_at") != ?i64) @compileError("expected i64 created_at, updated_at and ?i64 deleted_at");
            const now = switch (d) {
                .sqlite => "CAST(strftime('%s','now') AS INTEGER)",
                .postgres => "CAST(FLOOR(EXTRACT(EPOCH FROM statement_timestamp())) AS BIGINT)",
                .mysql, .mariadb => "UNIX_TIMESTAMP()",
                .duckdb => "CAST(FLOOR(epoch(current_timestamp)) AS BIGINT)",
            };
            const target = "UPDATE " ++ d.quote(table) ++ " SET ";
            const deleted = d.quote("deleted_at");
            const updated = d.quote("updated_at") ++ " = " ++ now;
            const where = " WHERE " ++ d.quote(@tagName(key)) ++ " = ";
            const active = " AND " ++ deleted ++ " IS NULL";
            const Keys = @Tuple(&.{Key(key)});
            const fields = std.meta.fieldNames(T);
            var types: [fields.len - 3]type = undefined;
            var names: []const u8 = "";
            var args: []const u8 = "";
            var i: usize = 0;
            for (fields, 0..) |name, j| {
                const sep = if (j == 0) "" else ", ";
                names = names ++ sep ++ d.quote(name);
                args = args ++ sep;
                if (std.mem.eql(u8, name, "created_at") or std.mem.eql(u8, name, "updated_at")) args = args ++ now else if (std.mem.eql(u8, name, "deleted_at")) args = args ++ "NULL" else {
                    types[i] = @FieldType(T, name);
                    i += 1;
                    args = args ++ d.param(i);
                }
            }
            const InsertPlan = Plan(.insert, "INSERT INTO " ++ d.quote(table) ++ " (" ++ names ++ ") VALUES (" ++ args ++ ")", @Tuple(&types), void, d);
            const ModelType = @This();
            return struct {
                pub const add = InsertPlan;
                pub const softDelete = Plan(.update, target ++ deleted ++ " = " ++ now ++ ", " ++ updated ++ where ++ d.param(1) ++ active, Keys, void, d);
                pub const restore = Plan(.update, target ++ deleted ++ " = NULL, " ++ updated ++ where ++ d.param(1) ++ " AND " ++ deleted ++ " IS NOT NULL", Keys, void, d);
                pub fn change(comptime field: Field) type {
                    if (field == .created_at or field == .updated_at or field == .deleted_at or field == key) @compileError("cannot change a managed field");
                    return Plan(.update, target ++ d.quote(@tagName(field)) ++ " = " ++ d.param(1) ++ ", " ++ updated ++ where ++ d.param(2) ++ active, @Tuple(&.{ @FieldType(T, @tagName(field)), Key(key) }), void, d);
                }
                pub fn visible(comptime cols: []const Field) type {
                    return ModelType.find(d, cols, .{ .filters = &.{.{ .field = .deleted_at, .op = .is_null }} });
                }
            };
        }
        pub fn update(comptime d: Dialect, comptime col: Field, comptime key: Field) type {
            return updateFields(d, &.{col}, &.{key});
        }
        pub fn updateFields(comptime d: Dialect, comptime cols: []const Field, comptime keys: []const Field) type {
            if (cols.len == 0) @compileError("empty update field list");
            return writePlan(d, cols, keys, null);
        }
        pub fn delete(comptime d: Dialect, comptime key: Field) type {
            return deleteBy(d, &.{key});
        }
        pub fn deleteBy(comptime d: Dialect, comptime keys: []const Field) type {
            return writePlan(d, &.{}, keys, null);
        }
        /// Bind changed values, then key values, then the expected revision.
        pub fn updateVersioned(comptime d: Dialect, comptime cols: []const Field, comptime keys: []const Field, comptime revision: Field) type {
            if (cols.len == 0) @compileError("empty update field list");
            for (cols) |col| if (col == revision) @compileError("revision is updated automatically");
            validateRevision(keys, revision);
            return writePlan(d, cols, keys, revision);
        }

        /// Bind the key values and expected revision. A delete never increments the counter.
        pub fn deleteVersioned(comptime d: Dialect, comptime keys: []const Field, comptime revision: Field) type {
            validateRevision(keys, revision);
            return deleteBy(d, keys ++ &[_]Field{revision});
        }

        fn validateRevision(comptime keys: []const Field, comptime revision: Field) void {
            if (keys.len == 0) @compileError("write requires at least one condition");
            if (@FieldType(T, @tagName(revision)) != i64) @compileError("revision requires a non-nullable i64");
            for (keys) |key| if (key == revision) @compileError("revision cannot replace a write key");
        }
        fn writePlan(comptime d: Dialect, comptime cols: []const Field, comptime keys: []const Field, comptime revision: ?Field) type {
            if (keys.len == 0) @compileError("write requires at least one condition");
            @setEvalBranchQuota(4000 + 1500 * (cols.len + keys.len));
            var types: [cols.len + keys.len + @as(usize, @intFromBool(revision != null))]type = undefined;
            var sql: []const u8 = (if (cols.len == 0) "DELETE FROM " else "UPDATE ") ++ d.quote(table);
            for (cols, 0..) |col, i| {
                for (cols[0..i]) |prev| if (prev == col) @compileError("duplicate update field");
                types[i] = @FieldType(T, @tagName(col));
                sql = sql ++ (if (i == 0) " SET " else ", ") ++ d.quote(@tagName(col)) ++ " = " ++ d.param(i + 1);
            }
            if (revision) |field| {
                const name = d.quote(@tagName(field));
                sql = sql ++ ", " ++ name ++ " = " ++ name ++ " + 1";
            }
            for (keys, 0..) |key, i| {
                for (keys[0..i]) |prev| if (prev == key) @compileError("duplicate write condition");
                types[cols.len + i] = Key(key);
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
test {
    _ = @import("tests.zig");
}
pub const Postgres = @import("postgres.zig");
pub const MySql = @import("mysql.zig");
pub const DuckDb = @import("duckdb.zig");
pub const Diagnostic = @import("diagnostic.zig");
const types_sql = @import("types.zig");
pub const Blob = types_sql.Blob;
pub const Uuid = types_sql.Uuid;
pub const Date = types_sql.Date;
pub const Timestamp = types_sql.Timestamp;
pub const Pool = @import("pool.zig").Pool;

pub const Relation = @import("relation.zig").Relation;
pub const ManyToMany = @import("relation.zig").ManyToMany;
pub const Observer = @import("telemetry.zig");
pub const Redis = @import("redis.zig");
test {
    _ = Redis;
}
pub const Rds = @import("rds.zig");
test {
    _ = Rds;
}
pub const Router = @import("router.zig").Router;
test {
    _ = @import("router.zig");
}
pub const Native = @import("native.zig");
test {
    _ = Native;
}
pub const AwsEmulator = @import("emulator.zig");
test {
    _ = AwsEmulator;
}

test "common error classes" {
    try std.testing.expectEqual(ErrorClass.buffer, classifyError(error.RowBufferTooSmall));
    try std.testing.expectEqual(ErrorClass.other, classifyError(error.OutOfMemory));
}

test "statement kinds include generated and legacy plans" {
    const U = Model("users", struct { id: i64, name: []const u8 });
    const t = std.testing;
    try t.expectEqual(StatementKind.select, U.select(.sqlite, &.{.name}, .id).kind);
    try t.expectEqual(StatementKind.insert, U.insert(.postgres).kind);
    try t.expectEqual(StatementKind.update, U.update(.mysql, .name, .id).kind);
    try t.expectEqual(StatementKind.delete, U.delete(.duckdb, .id).kind);
    try t.expectEqual(StatementKind.ddl, U.createTable(.sqlite, .{}).kind);
    try t.expectEqual(StatementKind.update, comptime statementKind(struct {
        pub const sql = "UPDATE users SET id = 1";
    }));
}
