// Shared MySQL and MariaDB adapter using MariaDB Connector/C.
const std = @import("std");
const Db = @This();
const Observer = @import("telemetry.zig");
const Diagnostic = @import("diagnostic.zig");
const types = @import("types.zig");
const calendar = @import("calendar.zig");
const scalar = types.scalar;
const Connection = opaque {};
const Statement = opaque {};
observer: ?*const Observer = null,
diagnostic: ?*Diagnostic = null,
handle: *Connection,
/// The session time zone is UTC. Set by Config.utc.
utc: bool = false,
extern fn mysql_init(?*Connection) ?*Connection;
extern fn mysql_real_connect(*Connection, [*:0]const u8, [*:0]const u8, [*:0]const u8, [*:0]const u8, c_uint, ?[*:0]const u8, c_ulong) ?*Connection;
extern fn mysql_close(*Connection) void;
extern fn mysql_set_character_set(*Connection, [*:0]const u8) c_int;
extern fn mysql_real_query(*Connection, [*]const u8, c_ulong) c_int;
extern fn mysql_store_result(*Connection) ?*anyopaque;
extern fn mysql_free_result(*anyopaque) void;
extern fn mysql_field_count(*Connection) c_uint;
extern fn mysql_stmt_init(*Connection) ?*Statement;
extern fn mysql_stmt_prepare(*Statement, [*]const u8, c_ulong) c_int;
extern fn mysql_stmt_close(*Statement) u8;
extern fn mysql_stmt_field_count(*Statement) c_uint;
extern fn mysql_stmt_affected_rows(*Statement) u64;
/// Shared with mysql_bind.c, which owns the MYSQL_BIND and MYSQL_TIME layouts.
const Kind = enum(c_int) { nil, integer, real, boolean, text, blob, decimal, date, datetime, json };
const Param = extern struct { ptr: ?*const anyopaque, len: c_ulong, kind: Kind };
const Time = extern struct { year: c_uint, month: c_uint, day: c_uint, hour: c_uint = 0, minute: c_uint = 0, second: c_uint = 0, micros: c_ulong = 0 };
extern fn orm_mariadb_114(*Connection) c_int;
extern fn orm_execute(*Statement, [*]const Param, usize, ?[*]const u8, usize) c_int;

extern fn mysql_stmt_errno(*Statement) c_uint;
extern fn mysql_stmt_error(*Statement) [*:0]const u8;
extern fn mysql_error(*Connection) [*:0]const u8;

const Failure = error{ PrepareFailed, ExecutionFailed, ResultFailed, FetchFailed, UniqueViolation, ForeignKeyViolation, NotNullViolation, CheckViolation, SchemaMismatch, DatabaseBusy, Deadlock, QueryTimeout, ConnectionLost, ReadOnlyServer, InvalidSql };
fn failure(self: Db, stmt: ?*Statement, fallback: Failure) Failure {
    const code = if (stmt) |st| mysql_stmt_errno(st) else mysql_errno(self.handle);
    const msg = if (stmt) |st| mysql_stmt_error(st) else mysql_error(self.handle);
    Diagnostic.record(self.diagnostic, .{ .mysql = code }, std.mem.span(msg));
    return switch (code) {
        1062 => error.UniqueViolation,
        1451, 1452 => error.ForeignKeyViolation,
        1048 => error.NotNullViolation,
        3819, 4025 => error.CheckViolation,
        1054, 1146 => error.SchemaMismatch,
        1213 => error.Deadlock,
        3024, 1969 => error.QueryTimeout,
        1205 => error.DatabaseBusy,
        1792, 1836 => error.ReadOnlyServer,
        2006, 2013 => error.ConnectionLost,
        1064 => error.InvalidSql,
        else => fallback,
    };
}

pub const Config = struct {
    host: [:0]const u8,
    user: [:0]const u8,
    password: [:0]const u8,
    database: [:0]const u8,
    port: u16 = 3306,
    connect_seconds: u32 = 5,
    io_seconds: u32 = 30,
    tls_ca: ?[:0]const u8 = null,
    /// Set the session time zone to UTC. Timestamp fields require it.
    utc: bool = false,
};
pub const PoolConfig = Config;
extern fn orm_disable_reconnect(*Connection) c_int;
extern fn orm_timeouts(*Connection, c_uint, c_uint) c_int;
extern fn mysql_reset_connection(*Connection) c_int;
extern fn mysql_ping(*Connection) c_int;
/// Local check only after an acknowledged pool reset.
pub fn healthyAfterReset(self: Db) bool {
    return orm_in_transaction(self.handle) == 0;
}
pub fn healthy(self: Db) bool {
    return mysql_ping(self.handle) == 0 and orm_in_transaction(self.handle) == 0;
}
extern fn orm_tls(*Connection, [*:0]const u8) c_int;
extern fn mysql_get_ssl_cipher(*Connection) ?[*:0]const u8;
pub fn pingSql(self: Db) !void {
    if (mysql_real_query(self.handle, "SELECT 1", 8) != 0) return error.ExecutionFailed;
    const result = mysql_store_result(self.handle) orelse return error.ResultFailed;
    defer mysql_free_result(result);
    const row = mysql_fetch_row(result) orelse return error.MissingRow;
    if (!std.mem.eql(u8, std.mem.span(row[0] orelse return error.MissingRow), "1")) return error.InvalidResult;
}
pub fn open(cfg: Config) !Db {
    for ([_][:0]const u8{ cfg.host, cfg.user, cfg.password, cfg.database }) |v| if (std.mem.findScalar(u8, v, 0) != null) return error.InvalidConfig;
    const conn = mysql_init(null) orelse return error.OutOfMemory;
    errdefer mysql_close(conn);
    if (orm_timeouts(conn, cfg.connect_seconds, cfg.io_seconds) != 0) return error.InvalidConfig;
    if (orm_disable_reconnect(conn) != 0) return error.InvalidConfig;
    if (cfg.tls_ca) |ca| {
        if (ca.len == 0 or std.mem.findScalar(u8, ca, 0) != null or orm_tls(conn, ca.ptr) != 0) return error.InvalidConfig;
    }
    _ = mysql_real_connect(conn, cfg.host.ptr, cfg.user.ptr, cfg.password.ptr, cfg.database.ptr, cfg.port, null, 0) orelse return error.ConnectionFailed;
    if (cfg.tls_ca != null and mysql_get_ssl_cipher(conn) == null) return error.TlsRequired;
    if (mysql_set_character_set(conn, "utf8mb4") != 0) return error.CharsetFailed;
    const self: Db = .{ .handle = conn, .utc = cfg.utc };
    if (cfg.utc) self.exec(set_utc) catch return error.TimeZoneFailed;
    return self;
}
extern fn orm_reset_defaults_match(*Connection, [*:0]const u8) c_int;
extern fn mysql_select_db(*Connection, [*:0]const u8) c_int;
const set_utc = "SET time_zone = '+00:00'";
pub fn resetSession(self: Db, cfg: Config) !void {
    try self.resetDefaults(cfg);
    // A reset restores the server time zone.
    if (self.utc or cfg.utc) self.exec(set_utc) catch return error.ResetFailed;
}
fn resetDefaults(self: Db, cfg: Config) !void {
    if (mysql_reset_connection(self.handle) != 0) return error.ResetFailed;
    if (cfg.database.len != 0) {
        const match = orm_reset_defaults_match(self.handle, cfg.database.ptr);
        if (match < 0) return error.ResetFailed;
        if (match == 1) return;
        if (mysql_select_db(self.handle, cfg.database.ptr) != 0) return error.ResetFailed;
    }
    if (mysql_set_character_set(self.handle, "utf8mb4") != 0) return error.ResetFailed;
}
pub fn statementTimeout(self: Db, engine: enum { mysql, mariadb }, ms: u32) !void {
    var buf: [96]u8 = undefined;
    const sql = if (engine == .mysql) try std.fmt.bufPrint(&buf, "SET SESSION MAX_EXECUTION_TIME={d}", .{ms}) else try std.fmt.bufPrint(&buf, "SET SESSION max_statement_time={d}/1000.0", .{ms});
    try self.exec(sql);
}
pub fn transactionRetry(self: Db, attempts: u8, context: anytype, comptime callback: anytype) !void {
    if (attempts == 0) return error.InvalidAttemptLimit;
    var left = attempts;
    while (true) {
        left -= 1;
        self.transaction(context, callback) catch |err| {
            if (err == error.Deadlock and left > 0 and self.healthy()) continue;
            return err;
        };
        return;
    }
}
pub fn close(self: Db) void {
    mysql_close(self.handle);
}
/// Execute trusted schema SQL only.
pub fn exec(self: Db, sql: []const u8) !void {
    if (std.mem.findScalar(u8, sql, 0) != null) return error.InvalidSql;
    if (mysql_real_query(self.handle, sql.ptr, @intCast(sql.len)) != 0) return self.failure(null, error.ExecutionFailed);
    if (mysql_field_count(self.handle) != 0) {
        const result = mysql_store_result(self.handle) orelse return self.failure(null, error.ExecutionFailed);
        mysql_free_result(result);
        return error.ExpectedWrite;
    }
}
fn kind(comptime T: type) Kind {
    return switch (comptime types.family(T)) {
        .int => .integer,
        .float => .real,
        .boolean => .boolean,
        .text, .tag => .text,
        .blob, .uuid => .blob,
        .decimal => .decimal,
        .date => .date,
        .timestamp => .datetime,
        .json => .json,
    };
}
/// Stable storage for one argument until execution ends.
fn Slot(comptime T: type) type {
    return struct {
        value: types.Encoded(T),
        buffer: types.Buffer(T),
        wire: switch (types.family(T)) {
            .decimal => [41]u8,
            .date, .timestamp => Time,
            else => void,
        },
    };
}
fn Slots(comptime Args: type) type {
    @setEvalBranchQuota(types.branches(Args));
    const names = std.meta.fieldNames(Args);
    var list: [names.len]type = undefined;
    for (names, 0..) |name, i| list[i] = Slot(scalar(@FieldType(Args, name)));
    return @Tuple(&list);
}
fn param(comptime T: type, value: T, slot: *Slot(T)) !Param {
    slot.value = types.encode(T, value, &slot.buffer);
    const v = &slot.value;
    const bytes: []const u8 = switch (comptime types.family(T)) {
        .text, .tag => v.*,
        .json => v.text,
        .blob => v.bytes,
        .uuid => v,
        .decimal => blk: {
            try v.check();
            break :blk v.write(&slot.wire);
        },
        .date => blk: {
            slot.wire = try time(.{ .date = calendar.fromDays(v.days_since_epoch) });
            break :blk std.mem.asBytes(&slot.wire);
        },
        .timestamp => blk: {
            slot.wire = time(calendar.split(v.unix_micros)) catch return error.InvalidTimestamp;
            break :blk std.mem.asBytes(&slot.wire);
        },
        .int, .float, .boolean => std.mem.asBytes(v),
    };
    return .{ .ptr = if (bytes.len == 0) "" else bytes.ptr, .len = std.math.cast(c_ulong, bytes.len) orelse return error.TextTooLong, .kind = kind(T) };
}
fn time(v: calendar.Instant) !Time {
    return .{ .year = try calendar.serverYear(v.date), .month = v.date.month, .day = v.date.day, .hour = v.hour, .minute = v.minute, .second = v.second, .micros = v.micros };
}
/// TIMESTAMP columns follow the session time zone, and the column type is
/// unknown when writing. Refuse before anything is sent.
fn requireUtc(self: Db, comptime P: type) error{UtcSessionRequired}!void {
    if (comptime types.uses(P, .timestamp)) if (!self.utc) return error.UtcSessionRequired;
}
fn compile(self: Db, comptime P: type, comptime read: bool) !*Statement {
    if (P.dialect != .mysql and P.dialect != .mariadb) @compileError("expected MySQL or MariaDB plan");
    if (comptime std.mem.findScalar(u8, P.sql, 0) != null) return error.InvalidSql;
    const stmt = mysql_stmt_init(self.handle) orelse return error.OutOfMemory;
    errdefer _ = mysql_stmt_close(stmt);
    if (mysql_stmt_prepare(stmt, P.sql.ptr, P.sql.len) != 0) return self.failure(stmt, error.PrepareFailed);
    if (read) {
        if (mysql_stmt_field_count(stmt) != std.meta.fieldNames(P.Row).len) return error.ColumnCount;
    } else if (mysql_stmt_field_count(stmt) != 0) return error.ExpectedWrite;
    return stmt;
}
// Only pipeline plain SELECTs with unambiguous placeholders. Keep functions,
// quoted literals, comments and SELECT INTO on the prepare-first path.
fn directRead(comptime P: type) bool {
    @setEvalBranchQuota(50000);
    if (P.sql.len > 512 or P.dialect != .mariadb or !std.mem.startsWith(u8, P.sql, "SELECT ")) return false;
    const count = std.meta.fieldNames(P.Args).len;
    if (count == 0 or std.mem.countScalar(u8, P.sql, '?') != count) return false;
    for (P.sql) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, " _.,?=<>*", ch) == null) return false;
    }
    var words = std.mem.tokenizeAny(u8, P.sql, " .,?=<>*");
    while (words.next()) |word| if (std.ascii.eqlIgnoreCase(word, "into")) return false;
    return true;
}
fn execute(self: Db, comptime P: type, args: P.Args, comptime read: bool) !*Statement {
    try self.requireUtc(P);
    if (comptime read and directRead(P)) {
        if (orm_mariadb_114(self.handle) != 0) {
            const stmt = mysql_stmt_init(self.handle) orelse return error.OutOfMemory;
            errdefer _ = mysql_stmt_close(stmt);
            try self.bindExecute(P, stmt, args, true);
            if (mysql_stmt_field_count(stmt) != std.meta.fieldNames(P.Row).len) return error.ColumnCount;
            return stmt;
        }
    }
    const stmt = try self.compile(P, read);
    errdefer _ = mysql_stmt_close(stmt);
    try self.bindExecute(P, stmt, args, false);
    return stmt;
}
fn bindExecute(self: Db, comptime P: type, stmt: *Statement, args: P.Args, comptime direct: bool) !void {
    @setEvalBranchQuota(types.branches(P.Args));
    const fields = comptime std.meta.fieldNames(P.Args);
    var params: [fields.len]Param = undefined;
    var slots: Slots(P.Args) = undefined;
    inline for (fields, 0..) |name, i| {
        const T = scalar(@FieldType(P.Args, name));
        const maybe: ?T = @field(args, name);
        params[i] = if (maybe) |value| try param(T, value, &slots[i]) else .{ .ptr = null, .len = 0, .kind = .nil };
    }
    if (orm_execute(stmt, &params, params.len, if (direct) P.sql.ptr else null, P.sql.len) != 0) return self.failure(stmt, error.ExecutionFailed);
}
pub fn run(self: Db, comptime P: type, args: P.Args) !u64 {
    var timer = Observer.begin(self.observer, P.dialect, P.sql);
    defer Observer.Timer.finish(timer);
    errdefer if (timer) |*watch| {
        watch.failed = true;
    };
    return self.runImpl(P, args);
}
fn runImpl(self: Db, comptime P: type, args: P.Args) !u64 {
    const stmt = try self.execute(P, args, false);
    defer _ = mysql_stmt_close(stmt);
    return mysql_stmt_affected_rows(stmt);
}

const Columns = opaque {};
extern fn orm_columns(*Statement, [*]const Kind, usize, **Columns, ?[*]u8, usize) c_int;
extern fn orm_free_columns(*Columns, usize) void;
extern fn orm_cell(*Columns, usize, **const anyopaque, *c_ulong, *c_int) c_int;
extern fn orm_time(*Columns, usize, *Time) void;
extern fn mysql_stmt_fetch(*Statement) c_int;

pub fn query(self: Db, comptime P: type, args: P.Args) !Cursor(P.Row) {
    var timer = Observer.begin(self.observer, P.dialect, P.sql);
    errdefer {
        if (timer) |*watch| watch.failed = true;
        Observer.Timer.finish(timer);
    }
    var rows = try self.queryImpl(P, args);
    rows.timer = timer;
    return rows;
}
fn queryImpl(self: Db, comptime P: type, args: P.Args) !Cursor(P.Row) {
    const stmt = try self.execute(P, args, true);
    errdefer _ = mysql_stmt_close(stmt);
    return self.cursor(P, stmt, null, null);
}
fn cursor(self: Db, comptime P: type, stmt: *Statement, active: ?*bool, scratch: ?[]align(16) u8) !Cursor(P.Row) {
    @setEvalBranchQuota(types.branches(P.Row));
    const fields = comptime std.meta.fieldNames(P.Row);
    if (mysql_stmt_field_count(stmt) != fields.len) return error.ColumnCount;
    var kinds: [fields.len]Kind = undefined;
    inline for (fields, 0..) |name, i| kinds[i] = comptime kind(scalar(@FieldType(P.Row, name)));
    var cols: *Columns = undefined;
    switch (orm_columns(stmt, &kinds, kinds.len, &cols, if (scratch) |b| b.ptr else null, if (scratch) |b| b.len else 0)) {
        0 => return .{ .db = self, .stmt = stmt, .cols = cols, .active = active, .borrowed = scratch != null },
        3 => return error.ScratchTooSmall,
        2 => return error.ColumnType,
        else => return self.failure(stmt, error.ResultFailed),
    }
}
pub fn Cursor(comptime Row: type) type {
    return struct {
        timer: ?Observer.Timer = null,
        db: Db,
        stmt: *Statement,
        cols: *Columns,
        borrowed: bool = false,
        active: ?*bool,
        done: bool = false,
        pub fn close(self: @This()) void {
            defer Observer.Timer.finish(self.timer);
            if (self.active) |flag| {
                _ = mysql_stmt_free_result(self.stmt);
                flag.* = false;
            } else _ = mysql_stmt_close(self.stmt);
            if (!self.borrowed) orm_free_columns(self.cols, std.meta.fieldNames(Row).len);
        }
        fn instant(self: *@This(), i: usize, comptime invalid: anyerror) @TypeOf(invalid)!calendar.Instant {
            var v: Time = undefined;
            orm_time(self.cols, i, &v);
            if (v.year > 9999 or v.month > 12 or v.day > 31 or v.hour > 23 or v.minute > 59 or v.second > 59 or v.micros > 999_999) return invalid;
            return .{
                .date = .{ .year = @intCast(v.year), .month = @intCast(v.month), .day = @intCast(v.day) },
                .hour = @intCast(v.hour),
                .minute = @intCast(v.minute),
                .second = @intCast(v.second),
                .micros = @intCast(v.micros),
            };
        }
        /// Text borrows the current row until the next fetch or close.
        pub fn next(self: *@This()) !?Row {
            @setEvalBranchQuota(types.branches(Row));
            errdefer if (self.timer) |*timer| {
                timer.failed = true;
            };
            if (self.done) return null;
            self.done = true;
            switch (mysql_stmt_fetch(self.stmt)) {
                0 => {},
                100 => return null,
                else => return self.db.failure(self.stmt, error.FetchFailed),
            }
            var row: Row = undefined;
            inline for (comptime std.meta.fieldNames(Row), 0..) |name, i| {
                const T = @FieldType(Row, name);
                var data: *const anyopaque = undefined;
                var len: c_ulong = undefined;
                var unsigned: c_int = undefined;
                switch (orm_cell(self.cols, i, &data, &len, &unsigned)) {
                    0 => {
                        if (@typeInfo(T) != .optional) return error.UnexpectedNull;
                        @field(row, name) = null;
                    },
                    1 => {
                        const F = scalar(T);
                        const bytes = @as([*]const u8, @ptrCast(data))[0..@intCast(len)];
                        @field(row, name) = try types.decode(F, switch (comptime types.family(F)) {
                            .int => blk: {
                                const n = @as(*const i64, @ptrCast(@alignCast(data))).*;
                                // The sign bit of an unsigned column is a value above maxInt(i64).
                                if (unsigned != 0 and n < 0) return error.IntegerOutOfRange;
                                break :blk n;
                            },
                            .float => @as(*const f64, @ptrCast(@alignCast(data))).*,
                            .boolean => switch (@as(*const u8, @ptrCast(data)).*) {
                                0 => false,
                                1 => true,
                                else => return error.InvalidBoolean,
                            },
                            .text, .tag => bytes,
                            .blob => .{ .bytes = bytes },
                            .json => .{ .text = bytes },
                            .uuid => if (bytes.len == 16) bytes[0..16].* else return error.ColumnType,
                            .decimal => try types.Encoded(F).parse(bytes),
                            .date => .{ .days_since_epoch = @intCast(calendar.toDays((try self.instant(i, error.InvalidDate)).date) catch return error.InvalidDate) },
                            .timestamp => .{ .unix_micros = try calendar.join(try self.instant(i, error.InvalidTimestamp)) },
                        });
                    },
                    else => return error.Truncated,
                }
            }
            self.done = false;
            return row;
        }
    };
}

extern fn orm_in_transaction(*Connection) c_int;

/// Use transactional tables and propagate statement errors. DDL can implicitly commit.
pub fn transaction(self: Db, context: anytype, comptime callback: anytype) !void {
    if (orm_in_transaction(self.handle) != 0) return error.NestedTransaction;
    try self.exec("START TRANSACTION");
    callback(self, context) catch |err| {
        self.exec("ROLLBACK") catch return error.RollbackFailed;
        return err;
    };
    if (orm_in_transaction(self.handle) == 0) return error.TransactionEnded;
    self.exec("COMMIT") catch {
        self.exec("ROLLBACK") catch return error.CommitOutcomeUnknown;
        return error.CommitFailed;
    };
}

extern fn mysql_fetch_row(*anyopaque) ?[*]?[*:0]const u8;
extern fn mysql_errno(*Connection) c_uint;
extern fn mysql_get_server_info(*Connection) [*:0]const u8;

const ColumnInfo = struct {
    result: *anyopaque,
    conn: *Connection,
    const Column = struct { name: []const u8, decl: []const u8, required: i64 };

    fn normalize(raw: []const u8) []const u8 {
        if (std.ascii.eqlIgnoreCase(raw, "bigint(20)")) return "BIGINT";
        if (std.ascii.eqlIgnoreCase(raw, "tinyint(1)")) return "BOOLEAN";
        return raw;
    }
    pub fn next(self: ColumnInfo) !?Column {
        while (mysql_fetch_row(self.result)) |row| {
            const extra = std.mem.span(row[5] orelse return error.InvalidMetadata);
            if (std.mem.find(u8, extra, "VIRTUAL GENERATED") != null or std.mem.find(u8, extra, "STORED GENERATED") != null or std.mem.find(u8, extra, "PERSISTENT GENERATED") != null) continue;
            const nullable = std.mem.span(row[2] orelse return error.InvalidMetadata);
            return .{
                .name = std.mem.span(row[0] orelse return error.InvalidMetadata),
                .decl = normalize(std.mem.span(row[1] orelse return error.InvalidMetadata)),
                .required = if (std.mem.eql(u8, nullable, "NO")) 1 else if (std.mem.eql(u8, nullable, "YES")) 0 else return error.InvalidMetadata,
            };
        }
        if (mysql_errno(self.conn) != 0) return error.FetchFailed;
        return null;
    }
};

/// SHOW COLUMNS resolves temporary tables on this connection as well.
pub fn checkColumns(self: Db, comptime Model: type) !void {
    const sql = comptime "SHOW COLUMNS FROM " ++ Model.quotedTable(.mysql);
    if (mysql_real_query(self.handle, sql.ptr, sql.len) != 0) {
        if (mysql_errno(self.handle) == 1146) return error.NoVisibleColumns;
        return self.failure(null, error.ExecutionFailed);
    }
    const result = mysql_store_result(self.handle) orelse return self.failure(null, error.ResultFailed);
    defer mysql_free_result(result);
    if (mysql_field_count(self.handle) < 6) return error.InvalidMetadata;
    const info = ColumnInfo{ .result = result, .conn = self.handle };
    // MariaDB reports JSON columns as longtext.
    if (std.mem.find(u8, std.mem.span(mysql_get_server_info(self.handle)), "MariaDB") != null)
        return @import("columns.zig").compare(Model, .mariadb, info);
    try @import("columns.zig").compare(Model, .mysql, info);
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

extern fn mysql_stmt_free_result(*Statement) u8;
pub fn prepareRead(self: Db, comptime P: type) !PreparedRead(P) {
    if (comptime !std.mem.startsWith(u8, P.sql, "SELECT ")) @compileError("expected SELECT");
    try self.requireUtc(P);
    return .{ .db = self, .stmt = try self.compile(P, true) };
}
pub fn PreparedRead(comptime P: type) type {
    return struct {
        db: Db,
        stmt: *Statement,
        active: bool = false,
        pub fn close(self: *@This()) void {
            std.debug.assert(!self.active);
            _ = mysql_stmt_close(self.stmt);
            self.* = undefined;
        }
        pub fn query(self: *@This(), args: P.Args) !Cursor(P.Row) {
            var timer = Observer.begin(self.db.observer, P.dialect, P.sql);
            errdefer {
                if (timer) |*watch| watch.failed = true;
                Observer.Timer.finish(timer);
            }
            var rows = try self.queryImpl(args);
            rows.timer = timer;
            return rows;
        }
        fn queryImpl(self: *@This(), args: P.Args) !Cursor(P.Row) {
            if (self.active) return error.CursorActive;
            errdefer _ = mysql_stmt_free_result(self.stmt);
            try self.db.bindExecute(P, self.stmt, args, false);
            const rows = try self.db.cursor(P, self.stmt, &self.active, null);
            self.active = true;
            return rows;
        }
    };
}

/// Roll back only this callback on failure. Use distinct names within a transaction.
pub fn savepoint(self: Db, comptime name: []const u8, context: anytype, comptime callback: anytype) !void {
    if (orm_in_transaction(self.handle) == 0) return error.TransactionRequired;
    return @import("savepoint.zig").run(self, .mysql, exec, name, context, callback);
}

pub fn fetchInto(self: Db, comptime P: type, args: P.Args, rows: []P.Row, text: []u8) ![]P.Row {
    var cur = try self.query(P, args);
    defer cur.close();
    return owned.into(&cur, P, rows, text);
}

/// Caller supplies stable, disjoint buffers. Up to 16 arguments use stack bindings.
pub fn fetchWithScratch(self: Db, comptime P: type, args: P.Args, rows: []P.Row, text: []u8, scratch: []align(16) u8) ![]P.Row {
    var timer = Observer.begin(self.observer, P.dialect, P.sql);
    defer Observer.Timer.finish(timer);
    errdefer if (timer) |*t| {
        t.failed = true;
    };
    if (scratch.len == 0) return error.ScratchTooSmall;
    const stmt = try self.execute(P, args, true);
    var cur = self.cursor(P, stmt, null, scratch) catch |err| {
        _ = mysql_stmt_close(stmt);
        return err;
    };
    defer cur.close();
    return owned.into(&cur, P, rows, text);
}

extern fn mysql_fetch_lengths(*anyopaque) ?[*]const c_ulong;
/// Internal transport for explicit AWS Emulator plans only.
pub fn emulatorRead(self: Db, sql: [:0]const u8, comptime Row: type, rows: []Row, text: []u8) ![]Row {
    @setEvalBranchQuota(types.branches(Row));
    if (mysql_real_query(self.handle, sql.ptr, sql.len) != 0) return self.failure(null, error.ExecutionFailed);
    const result = mysql_store_result(self.handle) orelse return error.ResultFailed;
    defer mysql_free_result(result);
    const names = comptime std.meta.fieldNames(Row);
    if (mysql_field_count(self.handle) != names.len) return error.ColumnCount;
    var n: usize = 0;
    var rest = text;
    while (mysql_fetch_row(result)) |row| {
        if (n == rows.len) return error.RowBufferTooSmall;
        const lengths = mysql_fetch_lengths(result) orelse return error.FetchFailed;
        inline for (names, 0..) |name, j| {
            const value = if (row[j]) |ptr| ptr[0..lengths[j]] else null;
            @field(rows[n], name) = try @import("emulator.zig").decode(@FieldType(Row, name), value, &rest);
        }
        n += 1;
    }
    if (mysql_errno(self.handle) != 0) return error.FetchFailed;
    return rows[0..n];
}
