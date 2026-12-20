// DuckDB 1.4 C ABI. Text borrows the current data chunk.
const std = @import("std");
const Db = @This();
const Observer = @import("telemetry.zig");
const Diagnostic = @import("diagnostic.zig");
const Database = opaque {};
const Connection = opaque {};
const Statement = opaque {};
const Result = extern struct {
    legacy_counts: [3]u64,
    legacy_columns: ?*anyopaque,
    legacy_error: ?[*:0]u8,
    internal: ?*anyopaque,
};
const Text = extern struct { length: u32, prefix: [4]u8, tail: [8]u8 align(8) };
const Chunk = opaque {};
const Vector = opaque {};
observer: ?*const Observer = null,
diagnostic: ?*Diagnostic = null,
database: *Database,
connection: *Connection,
in_transaction: bool = false,
extern fn duckdb_open([*:0]const u8, *?*Database) c_int;
extern fn duckdb_close(*?*Database) void;
extern fn duckdb_connect(*Database, *?*Connection) c_int;
extern fn duckdb_disconnect(*?*Connection) void;
extern fn duckdb_prepare(*Connection, [*:0]const u8, *?*Statement) c_int;
extern fn duckdb_destroy_prepare(*?*Statement) void;
extern fn duckdb_nparams(*Statement) u64;
extern fn duckdb_bind_null(*Statement, u64) c_int;
extern fn duckdb_bind_int64(*Statement, u64, i64) c_int;
extern fn duckdb_bind_boolean(*Statement, u64, bool) c_int;
extern fn duckdb_bind_double(*Statement, u64, f64) c_int;
extern fn duckdb_bind_varchar_length(*Statement, u64, [*]const u8, u64) c_int;
extern fn duckdb_execute_prepared(*Statement, *Result) c_int;
extern fn duckdb_destroy_result(*Result) void;
extern fn duckdb_rows_changed(*Result) u64;
extern fn duckdb_column_count(*Result) u64;
extern fn duckdb_column_type(*Result, u64) c_int;
extern fn duckdb_fetch_chunk(Result) ?*Chunk;
extern fn duckdb_destroy_data_chunk(*?*Chunk) void;
extern fn duckdb_data_chunk_get_size(*Chunk) u64;
extern fn duckdb_data_chunk_get_vector(*Chunk, u64) *Vector;
extern fn duckdb_vector_get_data(*Vector) *anyopaque;
extern fn duckdb_vector_get_validity(*Vector) ?[*]u64;
extern fn duckdb_validity_row_is_valid([*]u64, u64) bool;
extern fn duckdb_string_t_data(*Text) [*]const u8;
extern fn duckdb_result_error(*Result) ?[*:0]const u8;

extern fn duckdb_prepare_error(*Statement) ?[*:0]const u8;
extern fn duckdb_result_error_type(*Result) c_int;
fn failure(self: Db, result: *Result) error{ ConstraintViolation, InvalidSql, ExecutionFailed } {
    const code = duckdb_result_error_type(result);
    Diagnostic.record(self.diagnostic, .{ .duckdb = code }, if (duckdb_result_error(result)) |msg| std.mem.span(msg) else "");
    // duckdb_error_type in the 1.4 C API.
    return switch (code) {
        18 => error.ConstraintViolation,
        14 => error.InvalidSql,
        else => error.ExecutionFailed,
    };
}

pub fn open(path: [:0]const u8) !Db {
    if (std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
    var database: ?*Database = null;
    if (duckdb_open(path.ptr, &database) != 0) return error.OpenFailed;
    errdefer duckdb_close(&database);
    var connection: ?*Connection = null;
    if (duckdb_connect(database.?, &connection) != 0) return error.ConnectionFailed;
    return .{ .database = database.?, .connection = connection.? };
}
pub fn close(self: Db) void {
    var connection: ?*Connection = self.connection;
    var database: ?*Database = self.database;
    duckdb_disconnect(&connection);
    duckdb_close(&database);
}
fn bind(stmt: *Statement, i: u64, value: anytype) !void {
    const T = @TypeOf(value);
    if (@typeInfo(T) == .optional) {
        if (value) |v| return bind(stmt, i, v);
        if (duckdb_bind_null(stmt, i) != 0) return error.BindFailed;
        return;
    }
    const rc = switch (T) {
        i64, u32 => duckdb_bind_int64(stmt, i, value),
        bool => duckdb_bind_boolean(stmt, i, value),
        f64 => duckdb_bind_double(stmt, i, value),
        []const u8 => duckdb_bind_varchar_length(stmt, i, if (value.len == 0) "" else value.ptr, value.len),
        else => @compileError("unsupported DuckDB parameter"),
    };
    if (rc != 0) return error.BindFailed;
}
fn compile(self: Db, comptime P: type) !*Statement {
    if (P.dialect != .duckdb) @compileError("expected DuckDB plan");
    if (comptime std.mem.findScalar(u8, P.sql, 0) != null) return error.InvalidSql;
    var stmt: ?*Statement = null;
    errdefer duckdb_destroy_prepare(&stmt);
    if (duckdb_prepare(self.connection, P.sql.ptr, &stmt) != 0) {
        const msg = if (stmt) |st| duckdb_prepare_error(st) else null;
        Diagnostic.record(self.diagnostic, null, if (msg) |v| std.mem.span(v) else "");
        return error.PrepareFailed;
    }
    const fields = comptime std.meta.fieldNames(P.Args);
    if (duckdb_nparams(stmt.?) != fields.len) return error.ParameterCount;
    return stmt.?;
}
fn execute(self: Db, comptime P: type, args: P.Args) !Result {
    var stmt: ?*Statement = try self.compile(P);
    defer duckdb_destroy_prepare(&stmt);
    return self.bound(P, stmt.?, args);
}
fn bound(self: Db, comptime P: type, stmt: *Statement, args: P.Args) !Result {
    inline for (comptime std.meta.fieldNames(P.Args), 1..) |name, i| try bind(stmt, i, @field(args, name));
    var result = std.mem.zeroes(Result);
    errdefer duckdb_destroy_result(&result);
    if (duckdb_execute_prepared(stmt, &result) != 0) return self.failure(&result);
    return result;
}
pub fn run(self: Db, comptime P: type, args: P.Args) !u64 {
    var timer = Observer.begin(self.observer, .duckdb, P.sql);
    defer Observer.Timer.finish(timer);
    errdefer if (timer) |*watch| {
        watch.failed = true;
    };
    return self.runImpl(P, args);
}
fn runImpl(self: Db, comptime P: type, args: P.Args) !u64 {
    if (P.Row != void) @compileError("expected DuckDB write");
    var result = try self.execute(P, args);
    defer duckdb_destroy_result(&result);
    return duckdb_rows_changed(&result);
}
fn base(comptime T: type) type {
    return if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T;
}
pub fn query(self: Db, comptime P: type, args: P.Args) !Cursor(P.Row) {
    var timer = Observer.begin(self.observer, .duckdb, P.sql);
    errdefer {
        if (timer) |*watch| watch.failed = true;
        Observer.Timer.finish(timer);
    }
    var rows = try self.queryImpl(P, args);
    rows.timer = timer;
    return rows;
}
fn queryImpl(self: Db, comptime P: type, args: P.Args) !Cursor(P.Row) {
    return cursor(P, try self.execute(P, args));
}
fn cursor(comptime P: type, raw: Result) !Cursor(P.Row) {
    var result = raw;
    errdefer duckdb_destroy_result(&result);
    const fields = comptime std.meta.fieldNames(P.Row);
    if (duckdb_column_count(&result) != fields.len) return error.ColumnCount;
    inline for (fields, 0..) |name, i| {
        const id: c_int = switch (base(@FieldType(P.Row, name))) {
            bool => 1,
            i64 => 5,
            f64 => 11,
            []const u8 => 17,
            else => @compileError("unsupported DuckDB column"),
        };
        if (duckdb_column_type(&result, i) != id) return error.ColumnType;
    }
    return .{ .result = result };
}
pub fn Cursor(comptime Row: type) type {
    return struct {
        timer: ?Observer.Timer = null,
        result: Result,
        chunk: ?*Chunk = null,
        index: usize = 0,
        done: bool = false,
        pub fn close(self: *@This()) void {
            defer Observer.Timer.finish(self.timer);
            if (self.chunk != null) duckdb_destroy_data_chunk(&self.chunk);
            duckdb_destroy_result(&self.result);
        }
        pub fn next(self: *@This()) !?Row {
            errdefer if (self.timer) |*timer| {
                timer.failed = true;
            };
            if (self.done) return null;
            errdefer self.done = true;
            if (self.chunk == null or self.index >= duckdb_data_chunk_get_size(self.chunk.?)) {
                if (self.chunk != null) duckdb_destroy_data_chunk(&self.chunk);
                self.chunk = duckdb_fetch_chunk(self.result);
                if (self.chunk == null) {
                    self.done = true;
                    if (duckdb_result_error(&self.result) != null) return error.FetchFailed;
                    return null;
                }
                self.index = 0;
            }
            var row: Row = undefined;
            inline for (comptime std.meta.fieldNames(Row), 0..) |name, i| {
                const T = @FieldType(Row, name);
                const vector = duckdb_data_chunk_get_vector(self.chunk.?, i);
                const valid = if (duckdb_vector_get_validity(vector)) |bits| duckdb_validity_row_is_valid(bits, self.index) else true;
                if (!valid) {
                    if (@typeInfo(T) != .optional) return error.UnexpectedNull;
                    @field(row, name) = null;
                } else {
                    const data = duckdb_vector_get_data(vector);
                    const F = base(T);
                    if (F == []const u8) {
                        const strings: [*]Text = @ptrCast(@alignCast(data));
                        const str = &strings[self.index];
                        @field(row, name) = duckdb_string_t_data(str)[0..str.length];
                    } else {
                        const values: [*]const F = @ptrCast(@alignCast(data));
                        @field(row, name) = values[self.index];
                    }
                }
            }
            self.index += 1;
            return row;
        }
    };
}

/// DuckDB resolves temporary tables before persistent tables for unqualified names.
pub fn checkColumns(self: Db, comptime Model: type) !void {
    const Info = struct {
        pub const dialect = @import("root.zig").Dialect.duckdb;
        pub const Args = @Tuple(&.{[]const u8});
        pub const Row = struct { name: []const u8, decl: []const u8, required: i64 };
        pub const sql: [:0]const u8 =
            "SELECT name, type, CAST(\"notnull\" AS BIGINT) FROM pragma_table_info(?)";
    };
    var rows = try self.query(Info, .{comptime Model.quotedTable(.duckdb)});
    defer rows.close();
    try @import("columns.zig").compare(Model, .duckdb, &rows);
}

extern fn duckdb_query(*Connection, [*:0]const u8, *Result) c_int;
fn control(self: Db, comptime sql: [:0]const u8) !void {
    var result = std.mem.zeroes(Result);
    defer duckdb_destroy_result(&result);
    if (duckdb_query(self.connection, sql.ptr, &result) != 0) return self.failure(&result);
}

/// Use only the supplied connection inside the callback and propagate errors.
pub fn transaction(self: Db, context: anytype, comptime callback: anytype) !void {
    if (self.in_transaction) return error.NestedTransaction;
    try self.control("BEGIN TRANSACTION");
    var tx = self;
    tx.in_transaction = true;
    callback(tx, context) catch |err| {
        self.control("ROLLBACK") catch return error.RollbackFailed;
        return err;
    };
    // DuckDB may turn COMMIT on an aborted transaction into a rollback.
    self.control("SELECT 1") catch {
        self.control("ROLLBACK") catch return error.RollbackFailed;
        return error.TransactionAborted;
    };
    self.control("COMMIT") catch {
        self.control("ROLLBACK") catch return error.CommitOutcomeUnknown;
        return error.CommitFailed;
    };
}

const owned = @import("owned.zig");
/// Copy at most the first row. The caller must deinit the result even when empty.
pub fn fetchOne(self: Db, allocator: std.mem.Allocator, comptime P: type, args: P.Args) !owned.Result(P.Row) {
    return owned.fetch(self, allocator, P, args, true);
}

/// Copy all rows and their text into caller-owned storage.
pub fn fetchAll(self: Db, allocator: std.mem.Allocator, comptime P: type, args: P.Args) !owned.Result(P.Row) {
    return owned.fetch(self, allocator, P, args, false);
}

pub fn prepareRead(self: Db, comptime P: type) !PreparedRead(P) {
    if (comptime !std.mem.startsWith(u8, P.sql, "SELECT ")) @compileError("expected SELECT");
    return .{ .db = self, .stmt = try self.compile(P) };
}
pub fn PreparedRead(comptime P: type) type {
    return struct {
        db: Db,
        stmt: ?*Statement,
        pub fn close(self: *@This()) void {
            duckdb_destroy_prepare(&self.stmt);
        }
        pub fn query(self: *@This(), args: P.Args) !Cursor(P.Row) {
            var timer = Observer.begin(self.db.observer, .duckdb, P.sql);
            errdefer {
                if (timer) |*watch| watch.failed = true;
                Observer.Timer.finish(timer);
            }
            var rows = try self.queryImpl(args);
            rows.timer = timer;
            return rows;
        }
        fn queryImpl(self: *@This(), args: P.Args) !Cursor(P.Row) {
            return cursor(P, try self.db.bound(P, self.stmt.?, args));
        }
    };
}
