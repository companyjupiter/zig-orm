// Optional synchronous libpq adapter. Results own the returned text slices.
const std = @import("std");
const Db = @This();
const Observer = @import("telemetry.zig");
const Diagnostic = @import("diagnostic.zig");
const Conn = opaque {};
const Result = opaque {};
observer: ?*const Observer = null,
diagnostic: ?*Diagnostic = null,
handle: *Conn,
extern fn PQconnectdb([*:0]const u8) ?*Conn;
extern fn PQfinish(*Conn) void;
extern fn PQstatus(*Conn) c_int;
extern fn PQexec(*Conn, [*:0]const u8) ?*Result;
extern fn PQsendQueryParams(*Conn, [*:0]const u8, c_int, [*]const c_uint, [*]const ?[*]const u8, [*]const c_int, [*]const c_int, c_int) c_int;
extern fn PQenterPipelineMode(*Conn) c_int;
extern fn PQpipelineSync(*Conn) c_int;
extern fn PQgetResult(*Conn) ?*Result;
extern fn PQexitPipelineMode(*Conn) c_int;
extern fn PQexecParams(*Conn, [*:0]const u8, c_int, [*]const c_uint, [*]const ?[*]const u8, [*]const c_int, [*]const c_int, c_int) ?*Result;
extern fn PQresultErrorField(*Result, c_int) ?[*:0]const u8;
extern fn PQerrorMessage(*Conn) [*:0]const u8;
extern fn PQresultErrorMessage(*Result) [*:0]const u8;
extern fn PQclear(*Result) void;
extern fn PQresultStatus(*Result) c_int;
extern fn PQcmdTuples(*Result) [*:0]const u8;
extern fn PQntuples(*Result) c_int;
extern fn PQnfields(*Result) c_int;
extern fn PQftype(*Result, c_int) c_uint;
extern fn PQgetisnull(*Result, c_int, c_int) c_int;
extern fn PQgetlength(*Result, c_int, c_int) c_int;
extern fn PQgetvalue(*Result, c_int, c_int) [*]const u8;

pub const PoolConfig = [:0]const u8;
/// Local check only after an acknowledged pool reset.
pub fn healthyAfterReset(self: Db) bool {
    return PQstatus(self.handle) == 0 and PQtransactionStatus(self.handle) == .idle;
}
pub fn healthy(self: Db) bool {
    if (PQtransactionStatus(self.handle) != .idle) return false;
    const r = PQexec(self.handle, "SELECT 1") orelse return false;
    defer PQclear(r);
    return PQresultStatus(r) == 2;
}
pub fn open(config: [:0]const u8) !Db {
    if (std.mem.findScalar(u8, config, 0) != null) return error.InvalidConfig;
    const conn = PQconnectdb(config.ptr) orelse return error.OutOfMemory;
    errdefer PQfinish(conn);
    if (PQstatus(conn) != 0) return error.ConnectionFailed;
    return .{ .handle = conn };
}
pub fn close(self: Db) void {
    PQfinish(self.handle);
}
fn Base(comptime T: type) type {
    return if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T;
}
fn oid(comptime T: type) c_uint {
    return switch (T) {
        bool => 16,
        i64 => 20,
        f64 => 701,
        []const u8 => 25,
        else => @compileError("unsupported PostgreSQL type " ++ @typeName(T)),
    };
}
fn execute(self: Db, comptime P: type, args: P.Args, expected: c_int, prepared: ?[*:0]const u8, comptime pipeline: bool) !*Result {
    if (P.dialect != .postgres) @compileError("expected PostgreSQL plan");
    if (comptime std.mem.findScalar(u8, P.sql, 0) != null) return error.InvalidSql;
    const fields = comptime std.meta.fieldNames(P.Args);
    const n = fields.len;
    var storage: [n][8]u8 = undefined;
    var values: [n]?[*]const u8 = @splat(null);
    var lengths: [n]c_int = @splat(0);
    var types: [n]c_uint = undefined;
    const formats: [n]c_int = @splat(1);
    inline for (fields, 0..) |name, i| {
        const T = Base(@FieldType(P.Args, name));
        types[i] = oid(if (T == u32) i64 else T);
        const v: ?T = @field(args, name);
        if (v) |value| {
            if (T == []const u8) {
                if (std.mem.findScalar(u8, value, 0) != null) return error.InvalidText;
                lengths[i] = std.math.cast(c_int, value.len) orelse return error.TextTooLong;
                values[i] = if (value.len == 0) "" else value.ptr;
            } else {
                if (T == bool) {
                    storage[i][0] = @intFromBool(value);
                } else {
                    const bits: u64 = if (T == u32) value else @bitCast(value);
                    std.mem.writeInt(u64, &storage[i], bits, .big);
                }
                lengths[i] = if (T == bool) 1 else 8;
                values[i] = &storage[i];
            }
        }
    }
    if (pipeline) {
        const conn = self.handle;
        if (PQenterPipelineMode(conn) != 1) return error.PipelineFailed;
        if (PQsendQueryParams(conn, P.sql.ptr, n, &types, &values, &lengths, &formats, 1) != 1 or
            PQpipelineSync(conn) != 1 or
            PQsendQueryParams(conn, "DISCARD ALL", 0, &.{}, &.{}, &.{}, &.{}, 0) != 1 or
            PQpipelineSync(conn) != 1) return error.PipelineFailed;
        // Separate sync boundaries keep DISCARD outside the read transaction.
        // Keep even SQL errors until the reset is acknowledged. Never replay a read.
        const result = PQgetResult(conn) orelse return error.PipelineFailed;
        errdefer PQclear(result);
        try self.finishSegment();
        PQclear(try self.checked(PQgetResult(conn), 1));
        try self.finishSegment();
        if (PQexitPipelineMode(conn) != 1 or !self.healthyAfterReset()) return error.ResetFailed;
        return result;
    }
    const raw = if (prepared) |name| PQexecPrepared(self.handle, name, n, &values, &lengths, &formats, 1) else PQexecParams(self.handle, P.sql.ptr, n, &types, &values, &lengths, &formats, 1);
    return self.checked(raw, expected);
}
fn finishSegment(self: Db) !void {
    if (PQgetResult(self.handle)) |unexpected| {
        PQclear(unexpected);
        return error.PipelineFailed;
    }
    const pipeline_sync = 10; // PGRES_PIPELINE_SYNC
    PQclear(try self.checked(PQgetResult(self.handle), pipeline_sync));
}

/// Pool-only operation. Discard the connection on any incomplete pipeline.
pub fn fetchAndReset(self: Db, allocator: std.mem.Allocator, comptime P: type, args: P.Args, clean: *bool) !owned.Result(P.Row) {
    if (comptime !std.mem.startsWith(u8, P.sql, "SELECT ")) @compileError("expected SELECT");
    var timer = Observer.begin(self.observer, .postgres, P.sql);
    defer Observer.Timer.finish(timer);
    errdefer if (timer) |*watch| {
        watch.failed = true;
    };
    const result = try self.execute(P, args, 2, null, true);
    clean.* = true;
    return owned.collect(try resultCursor(P, try self.checked(result, 2)), allocator, P, false);
}

fn checked(self: Db, raw: ?*Result, expected: c_int) !*Result {
    const result = raw orelse {
        Diagnostic.record(self.diagnostic, null, std.mem.span(PQerrorMessage(self.handle)));
        return if (PQstatus(self.handle) != 0) error.ConnectionLost else error.ExecutionFailed;
    };
    errdefer PQclear(result);
    if (PQresultStatus(result) != expected) {
        // Copy before PQclear. SQLSTATE is exactly five ASCII bytes.
        const state = if (PQresultErrorField(result, 'C')) |v| std.mem.span(v) else "";
        Diagnostic.record(self.diagnostic, if (state.len == 5) .{ .postgres = state[0..5].* } else null, std.mem.span(PQresultErrorMessage(result)));
        const eql = std.mem.eql;
        if (eql(u8, state, "25006")) return error.ReadOnlyServer;
        if (eql(u8, state, "40P01")) return error.Deadlock;
        if (eql(u8, state, "57014")) return error.QueryCanceled;
        if (eql(u8, state, "40001")) return error.SerializationFailure;
        if (eql(u8, state, "23505")) return error.UniqueViolation;
        if (eql(u8, state, "23503")) return error.ForeignKeyViolation;
        if (eql(u8, state, "23502")) return error.NotNullViolation;
        if (eql(u8, state, "23514")) return error.CheckViolation;
        if (eql(u8, state, "42P01") or eql(u8, state, "42703")) return error.SchemaMismatch;
        if (eql(u8, state, "55P03")) return error.DatabaseBusy;
        if (eql(u8, state, "42601")) return error.InvalidSql;
        if (PQstatus(self.handle) != 0 or std.mem.startsWith(u8, state, "08")) return error.ConnectionLost;
        return error.ExecutionFailed;
    }
    return result;
}
pub fn run(self: Db, comptime P: type, args: P.Args) !usize {
    var timer = Observer.begin(self.observer, .postgres, P.sql);
    defer Observer.Timer.finish(timer);
    errdefer if (timer) |*watch| {
        watch.failed = true;
    };
    return self.runImpl(P, args);
}
fn runImpl(self: Db, comptime P: type, args: P.Args) !usize {
    const result = try self.execute(P, args, 1, null, false);
    defer PQclear(result);
    const count = std.mem.span(PQcmdTuples(result));
    return if (count.len == 0) 0 else try std.fmt.parseInt(usize, count, 10);
}
pub fn query(self: Db, comptime P: type, args: P.Args) !Cursor(P.Row) {
    var timer = Observer.begin(self.observer, .postgres, P.sql);
    errdefer {
        if (timer) |*watch| watch.failed = true;
        Observer.Timer.finish(timer);
    }
    var rows = try self.queryImpl(P, args);
    rows.timer = timer;
    return rows;
}
fn queryImpl(self: Db, comptime P: type, args: P.Args) !Cursor(P.Row) {
    return self.cursor(P, args, null);
}
fn cursor(self: Db, comptime P: type, args: P.Args, prepared: ?[*:0]const u8) !Cursor(P.Row) {
    return resultCursor(P, try self.execute(P, args, 2, prepared, false));
}
fn resultCursor(comptime P: type, result: *Result) !Cursor(P.Row) {
    errdefer PQclear(result);
    const fields = comptime std.meta.fieldNames(P.Row);
    if (PQnfields(result) != fields.len) return error.ColumnCount;
    inline for (fields, 0..) |field, i| {
        const T = Base(@FieldType(P.Row, field));
        const actual = PQftype(result, i);
        if (actual != oid(T) and !(T == []const u8 and actual == 1043)) return error.ColumnType;
    }
    return .{ .result = result };
}
pub fn Cursor(comptime Row: type) type {
    return struct {
        timer: ?Observer.Timer = null,
        result: *Result,
        index: c_int = 0,
        done: bool = false,
        pub fn remainingRows(self: *const @This()) usize {
            if (self.done) return 0;
            return @intCast(PQntuples(self.result) - self.index);
        }
        pub fn close(self: @This()) void {
            defer Observer.Timer.finish(self.timer);
            PQclear(self.result);
        }
        pub fn next(self: *@This()) !?Row {
            errdefer if (self.timer) |*timer| {
                timer.failed = true;
            };
            if (self.done) return null;
            errdefer self.done = true;
            if (self.index >= PQntuples(self.result)) return null;
            var row: Row = undefined;
            inline for (comptime std.meta.fieldNames(Row), 0..) |name, i| {
                const T = @FieldType(Row, name);
                if (PQgetisnull(self.result, self.index, i) != 0) {
                    if (@typeInfo(T) != .optional) return error.UnexpectedNull;
                    @field(row, name) = null;
                } else {
                    const bytes = PQgetvalue(self.result, self.index, i)[0..@intCast(PQgetlength(self.result, self.index, i))];
                    @field(row, name) = switch (Base(T)) {
                        []const u8 => bytes,
                        bool => if (bytes.len == 1) bytes[0] != 0 else return error.ColumnType,
                        i64, f64 => if (bytes.len == 8) @as(Base(T), @bitCast(std.mem.readInt(u64, bytes[0..8], .big))) else return error.ColumnType,
                        else => unreachable,
                    };
                }
            }
            self.index += 1;
            return row;
        }
    };
}

const TxStatus = enum(c_int) { idle, active, in_transaction, failed, unknown };
extern fn PQtransactionStatus(*Conn) TxStatus;

fn control(self: Db, comptime command: [:0]const u8) !void {
    // Simple protocol only for driver-owned literals. Caller SQL stays parameterized.
    var timer = Observer.begin(self.observer, .postgres, command);
    defer Observer.Timer.finish(timer);
    errdefer if (timer) |*watch| {
        watch.failed = true;
    };
    PQclear(try self.checked(PQexec(self.handle, command.ptr), 1));
}

pub fn resetSession(self: Db, _: PoolConfig) !void {
    try self.rollback();
    try self.control("DISCARD ALL");
}

pub fn statementTimeout(self: Db, ms: u32) !void {
    var buf: [64]u8 = undefined;
    const sql = try std.fmt.bufPrintSentinel(&buf, "SET statement_timeout = {d}", .{ms}, 0);
    PQclear(try self.checked(PQexecParams(self.handle, sql.ptr, 0, &.{}, &.{}, &.{}, &.{}, 1), 1));
}

fn rollback(self: Db) !void {
    switch (PQtransactionStatus(self.handle)) {
        .idle => return,
        .in_transaction, .failed => self.control("ROLLBACK") catch return error.RollbackFailed,
        else => return error.RollbackFailed,
    }
}

/// Reserve the connection for the callback. Do not manually end the transaction.
pub fn transaction(self: Db, context: anytype, comptime callback: anytype) !void {
    switch (PQtransactionStatus(self.handle)) {
        .idle => {},
        .in_transaction, .failed => return error.NestedTransaction,
        else => return error.ConnectionUnavailable,
    }
    try self.control("BEGIN");
    callback(self, context) catch |err| {
        try self.rollback();
        return err;
    };
    // PostgreSQL may acknowledge COMMIT as ROLLBACK after a caught SQL error.
    if (PQtransactionStatus(self.handle) != .in_transaction) {
        try self.rollback();
        return error.TransactionAborted;
    }
    self.control("COMMIT") catch |err| {
        if (PQtransactionStatus(self.handle) == .unknown) return error.CommitOutcomeUnknown;
        try self.rollback();
        return err;
    };
}

/// Replay the entire callback only on SerializationFailure. The first attempt counts.
/// Keep external effects outside the callback and propagate database errors.
pub fn transactionRetry(self: Db, max_attempts: u8, context: anytype, comptime callback: anytype) !void {
    if (max_attempts == 0) return error.InvalidAttemptLimit;
    var remaining = max_attempts;
    while (true) {
        remaining -= 1;
        self.transaction(context, callback) catch |err| {
            if ((err == error.SerializationFailure or err == error.Deadlock) and remaining > 0 and PQtransactionStatus(self.handle) == .idle) continue;
            return err;
        };
        return;
    }
}

/// Resolve the quoted table via the connection's search path, including pg_temp.
pub fn checkColumns(self: Db, comptime Model: type) !void {
    const Info = struct {
        pub const dialect = @import("root.zig").Dialect.postgres;
        pub const Args = @Tuple(&.{[]const u8});
        pub const Row = struct { name: []const u8, decl: []const u8, required: i64 };
        pub const sql: [:0]const u8 =
            "SELECT attname::text, pg_catalog.format_type(atttypid,atttypmod), " ++
            "CASE WHEN attnotnull THEN 1 ELSE 0 END::bigint " ++
            "FROM pg_catalog.pg_attribute " ++
            "WHERE attrelid = pg_catalog.to_regclass(pg_catalog.quote_ident($1)) " ++
            "AND attnum > 0 AND NOT attisdropped AND attgenerated = ''";
    };
    var rows = try self.query(Info, .{Model.table_name});
    defer rows.close();
    try @import("columns.zig").compare(Model, .postgres, &rows);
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

extern fn PQprepare(*Conn, [*:0]const u8, [*:0]const u8, c_int, [*]const c_uint) ?*Result;
extern fn PQexecPrepared(*Conn, [*:0]const u8, c_int, [*]const ?[*]const u8, [*]const c_int, [*]const c_int, c_int) ?*Result;
var serial = std.atomic.Value(u64).init(0);

pub fn prepareRead(self: Db, comptime P: type) !PreparedRead(P) {
    if (comptime P.dialect != .postgres or !std.mem.startsWith(u8, P.sql, "SELECT ")) @compileError("expected PostgreSQL SELECT");
    if (comptime std.mem.findScalar(u8, P.sql, 0) != null) return error.InvalidSql;
    const fields = comptime std.meta.fieldNames(P.Args);
    var types: [fields.len]c_uint = undefined;
    inline for (fields, 0..) |field, i| {
        const T = Base(@FieldType(P.Args, field));
        types[i] = oid(if (T == u32) i64 else T);
    }
    var stmt = PreparedRead(P){ .db = self };
    const name = try std.fmt.bufPrintSentinel(&stmt.name, "zig_orm_{d}", .{serial.fetchAdd(1, .monotonic)}, 0);
    PQclear(try self.checked(PQprepare(self.handle, name.ptr, P.sql.ptr, fields.len, &types), 1));
    return stmt;
}
pub fn PreparedRead(comptime P: type) type {
    return struct {
        db: Db,
        name: [32:0]u8 = @splat(0),
        pub fn close(self: *@This()) void {
            var buf: [48]u8 = undefined;
            const sql = std.fmt.bufPrintSentinel(&buf, "DEALLOCATE {s}", .{std.mem.sliceTo(&self.name, 0)}, 0) catch unreachable;
            if (PQexecParams(self.db.handle, sql.ptr, 0, &.{}, &.{}, &.{}, &.{}, 1)) |r| PQclear(r);
            self.* = undefined;
        }
        pub fn query(self: *@This(), args: P.Args) !Cursor(P.Row) {
            var timer = Observer.begin(self.db.observer, .postgres, P.sql);
            errdefer {
                if (timer) |*watch| watch.failed = true;
                Observer.Timer.finish(timer);
            }
            var rows = try self.queryImpl(args);
            rows.timer = timer;
            return rows;
        }
        fn queryImpl(self: *@This(), args: P.Args) !Cursor(P.Row) {
            return self.db.cursor(P, args, &self.name);
        }
    };
}

/// Roll back only this callback on failure. Use distinct names within a transaction.
pub fn savepoint(self: Db, comptime name: []const u8, context: anytype, comptime callback: anytype) !void {
    if (PQtransactionStatus(self.handle) != .in_transaction) return error.TransactionRequired;
    return @import("savepoint.zig").run(self, .postgres, control, name, context, callback);
}

extern fn PQconnectdbParams([*]const ?[*:0]const u8, [*]const ?[*:0]const u8, c_int) ?*Conn;
/// Separate fields keep tokens and credentials out of conninfo syntax.
pub fn openVerified(host: [:0]const u8, port: [:0]const u8, user: [:0]const u8, database: [:0]const u8, ca: [:0]const u8, password: [:0]const u8) !Db {
    const keys = [_]?[*:0]const u8{ "host", "port", "user", "dbname", "sslrootcert", "password", "sslmode", "connect_timeout", "gssencmode", null };
    const values = [_]?[*:0]const u8{ host.ptr, port.ptr, user.ptr, database.ptr, ca.ptr, password.ptr, "verify-full", "5", "disable", null };
    for ([_][:0]const u8{ host, port, user, database, ca, password }) |v| if (v.len == 0 or std.mem.findScalar(u8, v, 0) != null) return error.InvalidConfig;
    const conn = PQconnectdbParams(&keys, &values, 0) orelse return error.OutOfMemory;
    errdefer PQfinish(conn);
    if (PQstatus(conn) != 0) return error.ConnectionFailed;
    return .{ .handle = conn };
}

pub fn fetchInto(self: Db, comptime P: type, args: P.Args, rows: []P.Row, text: []u8) ![]P.Row {
    var cur = try self.query(P, args);
    defer cur.close();
    return owned.into(&cur, P, rows, text);
}

/// Internal transport for explicit AWS Emulator plans only.
pub fn emulatorRead(self: Db, sql: [:0]const u8, comptime Row: type, rows: []Row, text: []u8) ![]Row {
    const result = try self.checked(PQexec(self.handle, sql.ptr), 2);
    defer PQclear(result);
    const names = comptime std.meta.fieldNames(Row);
    if (PQnfields(result) != names.len) return error.ColumnCount;
    const n: usize = @intCast(PQntuples(result));
    if (n > rows.len) return error.RowBufferTooSmall;
    var rest = text;
    for (rows[0..n], 0..) |*row, index| {
        const i: c_int = @intCast(index);
        inline for (names, 0..) |name, j| {
            const value = if (PQgetisnull(result, i, j) != 0) null else PQgetvalue(result, i, j)[0..@intCast(PQgetlength(result, i, j))];
            @field(row, name) = try @import("emulator.zig").decode(@FieldType(Row, name), value, &rest);
        }
    }
    return rows[0..n];
}
