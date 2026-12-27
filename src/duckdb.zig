// DuckDB 1.4 C ABI. Text borrows the current data chunk.
const std = @import("std");
const Db = @This();
const Observer = @import("telemetry.zig");
const Diagnostic = @import("diagnostic.zig");
const types = @import("types.zig");
const scalar = types.scalar;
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
const Hugeint = extern struct { lower: u64, upper: i64 };
const Uhugeint = extern struct { lower: u64, upper: u64 };
const RawDate = extern struct { days: i32 };
const RawTimestamp = extern struct { micros: i64 };
const RawDecimal = extern struct { width: u8, scale: u8, value: Hugeint };
const Value = opaque {};
const LogicalType = opaque {};
/// duckdb_type in the 1.4 C API.
const Type = enum(c_int) {
    boolean = 1,
    tinyint = 2,
    smallint = 3,
    integer = 4,
    bigint = 5,
    utinyint = 6,
    usmallint = 7,
    uinteger = 8,
    ubigint = 9,
    float = 10,
    double = 11,
    timestamp = 12,
    date = 13,
    hugeint = 16,
    varchar = 17,
    blob = 18,
    decimal = 19,
    @"enum" = 23,
    uuid = 27,
    _,
};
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
extern fn duckdb_bind_blob(*Statement, u64, [*]const u8, u64) c_int;
extern fn duckdb_bind_date(*Statement, u64, RawDate) c_int;
extern fn duckdb_bind_timestamp(*Statement, u64, RawTimestamp) c_int;
extern fn duckdb_bind_decimal(*Statement, u64, RawDecimal) c_int;
extern fn duckdb_bind_value(*Statement, u64, *Value) c_int;
extern fn duckdb_create_uuid(Uhugeint) ?*Value;
extern fn duckdb_destroy_value(*?*Value) void;
extern fn duckdb_column_logical_type(*Result, u64) ?*LogicalType;
extern fn duckdb_destroy_logical_type(*?*LogicalType) void;
extern fn duckdb_decimal_scale(*LogicalType) u8;
extern fn duckdb_decimal_internal_type(*LogicalType) Type;
extern fn duckdb_enum_internal_type(*LogicalType) Type;
extern fn duckdb_enum_dictionary_value(*LogicalType, u64) ?[*:0]u8;
extern fn duckdb_free(*anyopaque) void;
extern fn duckdb_bind_double(*Statement, u64, f64) c_int;
extern fn duckdb_bind_varchar_length(*Statement, u64, [*]const u8, u64) c_int;
extern fn duckdb_execute_prepared(*Statement, *Result) c_int;
extern fn duckdb_destroy_result(*Result) void;
extern fn duckdb_rows_changed(*Result) u64;
extern fn duckdb_column_count(*Result) u64;
extern fn duckdb_column_type(*Result, u64) Type;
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
fn bind(stmt: *Statement, i: u64, argument: anytype) !void {
    const T = @TypeOf(argument);
    if (@typeInfo(T) == .optional) {
        if (argument) |v| return bind(stmt, i, v);
        if (duckdb_bind_null(stmt, i) != 0) return error.BindFailed;
        return;
    }
    // DuckDB copies text and blobs while binding.
    var buffer: types.Buffer(T) = undefined;
    const value = types.encode(T, argument, &buffer);
    const rc = switch (comptime types.family(T)) {
        .int => duckdb_bind_int64(stmt, i, value),
        .boolean => duckdb_bind_boolean(stmt, i, value),
        .float => duckdb_bind_double(stmt, i, value),
        .text, .tag => bindText(stmt, i, value),
        .json => bindText(stmt, i, value.text),
        .blob => duckdb_bind_blob(stmt, i, if (value.bytes.len == 0) "" else value.bytes.ptr, value.bytes.len),
        .date => blk: {
            if (infinite(i32, value.days_since_epoch)) return error.InvalidDate;
            break :blk duckdb_bind_date(stmt, i, .{ .days = value.days_since_epoch });
        },
        .timestamp => blk: {
            if (infinite(i64, value.unix_micros)) return error.InvalidTimestamp;
            break :blk duckdb_bind_timestamp(stmt, i, .{ .micros = value.unix_micros });
        },
        .decimal => blk: {
            try value.check();
            const bits: u128 = @bitCast(value.unscaled);
            const D = @TypeOf(value);
            break :blk duckdb_bind_decimal(stmt, i, .{ .width = D.precision, .scale = D.scale, .value = .{ .lower = @truncate(bits), .upper = @bitCast(@as(u64, @truncate(bits >> 64))) } });
        },
        .uuid => blk: {
            const bits = std.mem.readInt(u128, &value, .big);
            var uuid = duckdb_create_uuid(.{ .lower = @truncate(bits), .upper = @truncate(bits >> 64) });
            defer duckdb_destroy_value(&uuid);
            break :blk duckdb_bind_value(stmt, i, uuid orelse return error.BindFailed);
        },
    };
    if (rc != 0) return error.BindFailed;
}
fn bindText(stmt: *Statement, i: u64, text: []const u8) c_int {
    return duckdb_bind_varchar_length(stmt, i, if (text.len == 0) "" else text.ptr, text.len);
}
/// DuckDB stores infinity as the largest value and its negation.
fn infinite(comptime T: type, value: T) bool {
    return value == std.math.maxInt(T) or value <= -std.math.maxInt(T);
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
    @setEvalBranchQuota(types.branches(P.Args));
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
fn accepts(comptime T: type, id: Type) bool {
    return switch (comptime types.family(T)) {
        .int => switch (id) {
            .tinyint, .smallint, .integer, .bigint, .utinyint, .usmallint, .uinteger, .ubigint => true,
            else => false,
        },
        .float => id == .float or id == .double,
        .boolean => id == .boolean,
        // JSON is an alias of VARCHAR.
        .text, .json => id == .varchar,
        .tag => id == .varchar or id == .@"enum",
        .blob => id == .blob,
        .uuid => id == .uuid,
        .date => id == .date,
        .timestamp => id == .timestamp,
        .decimal => id == .decimal,
    };
}
const Column = struct { type: Type, logical: ?*LogicalType = null };
fn cell(comptime T: type, data: *anyopaque, i: usize) T {
    return @as([*]const T, @ptrCast(@alignCast(data)))[i];
}
fn hugeint(data: *anyopaque, i: usize) i128 {
    const raw = cell(Hugeint, data, i);
    return @as(i128, raw.upper) << 64 | raw.lower;
}
fn readCell(comptime T: type, column: Column, data: *anyopaque, i: usize) !T {
    const text = struct {
        fn at(ptr: *anyopaque, index: usize) []const u8 {
            const str = &@as([*]Text, @ptrCast(@alignCast(ptr)))[index];
            return duckdb_string_t_data(str)[0..str.length];
        }
    }.at;
    return types.decode(T, switch (comptime types.family(T)) {
        .int => switch (column.type) {
            .tinyint => cell(i8, data, i),
            .smallint => cell(i16, data, i),
            .integer => cell(i32, data, i),
            .bigint => cell(i64, data, i),
            .utinyint => cell(u8, data, i),
            .usmallint => cell(u16, data, i),
            .uinteger => cell(u32, data, i),
            .ubigint => std.math.cast(i64, cell(u64, data, i)) orelse return error.IntegerOutOfRange,
            else => return error.ColumnType,
        },
        .float => if (column.type == .float) cell(f32, data, i) else cell(f64, data, i),
        .boolean => cell(bool, data, i),
        .text => text(data, i),
        .json => .{ .text = text(data, i) },
        .blob => .{ .bytes = text(data, i) },
        .tag => blk: {
            if (column.type == .varchar) break :blk text(data, i);
            const logical = column.logical.?;
            const index: u64 = switch (duckdb_enum_internal_type(logical)) {
                .utinyint => cell(u8, data, i),
                .usmallint => cell(u16, data, i),
                .uinteger => cell(u32, data, i),
                else => return error.ColumnType,
            };
            const label = duckdb_enum_dictionary_value(logical, index) orelse return error.InvalidEnum;
            defer duckdb_free(label);
            // The label lives only here, and a tag keeps no slice.
            return types.decode(T, std.mem.span(label));
        },
        .uuid => blk: {
            // The top bit is stored flipped so that UUIDs sort as signed integers.
            var out: types.Uuid = undefined;
            std.mem.writeInt(u128, &out, @as(u128, @bitCast(hugeint(data, i))) ^ (1 << 127), .big);
            break :blk out;
        },
        .date => blk: {
            const days = cell(i32, data, i);
            if (infinite(i32, days)) return error.InvalidDate;
            break :blk .{ .days_since_epoch = days };
        },
        .timestamp => blk: {
            const micros = cell(i64, data, i);
            if (infinite(i64, micros)) return error.InvalidTimestamp;
            break :blk .{ .unix_micros = micros };
        },
        .decimal => blk: {
            const logical = column.logical.?;
            const unscaled: i128 = switch (duckdb_decimal_internal_type(logical)) {
                .smallint => cell(i16, data, i),
                .integer => cell(i32, data, i),
                .bigint => cell(i64, data, i),
                .hugeint => hugeint(data, i),
                else => return error.ColumnType,
            };
            break :blk try types.Encoded(T).fromScaled(unscaled, duckdb_decimal_scale(logical));
        },
    });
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
    @setEvalBranchQuota(types.branches(P.Row));
    var result = raw;
    errdefer duckdb_destroy_result(&result);
    const fields = comptime std.meta.fieldNames(P.Row);
    if (duckdb_column_count(&result) != fields.len) return error.ColumnCount;
    var columns: [fields.len]Column = undefined;
    inline for (fields, 0..) |name, i| {
        columns[i] = .{ .type = duckdb_column_type(&result, i) };
        if (!accepts(scalar(@FieldType(P.Row, name)), columns[i].type)) return error.ColumnType;
    }
    errdefer for (&columns) |*column| duckdb_destroy_logical_type(&column.logical);
    for (&columns, 0..) |*column, i| switch (column.type) {
        .decimal, .@"enum" => column.logical = duckdb_column_logical_type(&result, i) orelse return error.OutOfMemory,
        else => {},
    };
    return .{ .result = result, .columns = columns };
}
pub fn Cursor(comptime Row: type) type {
    return struct {
        timer: ?Observer.Timer = null,
        result: Result,
        columns: [std.meta.fieldNames(Row).len]Column,
        chunk: ?*Chunk = null,
        index: usize = 0,
        done: bool = false,
        pub fn close(self: *@This()) void {
            defer Observer.Timer.finish(self.timer);
            if (self.chunk != null) duckdb_destroy_data_chunk(&self.chunk);
            for (&self.columns) |*column| duckdb_destroy_logical_type(&column.logical);
            duckdb_destroy_result(&self.result);
        }
        pub fn next(self: *@This()) !?Row {
            @setEvalBranchQuota(types.branches(Row));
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
                } else @field(row, name) = try readCell(scalar(T), self.columns[i], duckdb_vector_get_data(vector), self.index);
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
