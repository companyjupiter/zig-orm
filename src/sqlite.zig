const types = @import("types.zig");
const std = @import("std");
const c = @import("c.zig");
const Db = @This();
const Observer = @import("telemetry.zig");
const Diagnostic = @import("diagnostic.zig");
handle: *c.sqlite3,
observer: ?*const Observer = null,
diagnostic: ?*Diagnostic = null,
/// SQL templates only. Raw exec SQL can contain literals.
trace: ?*const fn ([]const u8) void = null,

pub fn busyTimeout(self: Db, ms: u31) !void {
    if (c.sqlite3_busy_timeout(self.handle, ms) != c.SQLITE_OK) return error.TimeoutConfigurationFailed;
}

const Failure = error{ ExecFailed, PrepareFailed, WriteFailed, ReadFailed, SchemaMismatch, UniqueViolation, ForeignKeyViolation, NotNullViolation, CheckViolation, ConstraintViolation, DatabaseBusy, OutOfMemory };
fn failure(self: Db, fallback: Failure) Failure {
    const code = c.sqlite3_extended_errcode(self.handle);
    const msg = std.mem.span(c.sqlite3_errmsg(self.handle));
    Diagnostic.record(self.diagnostic, .{ .sqlite = code }, msg);
    // SQLITE_ERROR has no separate extended code for unresolved names.
    if (code == 1 and (std.mem.startsWith(u8, msg, "no such column:") or std.mem.startsWith(u8, msg, "no such table:") or std.mem.find(u8, msg, " has no column named ") != null)) return error.SchemaMismatch;
    return switch (code) {
        1555, 2067, 2579 => error.UniqueViolation,
        787 => error.ForeignKeyViolation,
        1299 => error.NotNullViolation,
        275 => error.CheckViolation,
        else => switch (code & 0xff) {
            5, 6 => error.DatabaseBusy,
            7 => error.OutOfMemory,
            17 => error.SchemaMismatch,
            19 => error.ConstraintViolation,
            else => fallback,
        },
    };
}

pub fn open(path: [:0]const u8) !Db {
    if (std.mem.findScalar(u8, path, 0) != null) return error.InvalidPath;
    var db: ?*c.sqlite3 = null;
    if (c.sqlite3_open(path.ptr, &db) != c.SQLITE_OK) {
        if (db) |handle| _ = c.sqlite3_close_v2(handle);
        return error.OpenFailed;
    }
    const handle = db orelse return error.OpenFailed;
    errdefer _ = c.sqlite3_close_v2(handle);
    // A misspelled quoted column must never become a constant WHERE clause.
    for ([_]c_int{ c.SQLITE_DBCONFIG_DQS_DML, c.SQLITE_DBCONFIG_DQS_DDL }) |option| {
        var enabled: c_int = 1;
        if (c.sqlite3_db_config(handle, option, @as(c_int, 0), &enabled) != c.SQLITE_OK or enabled != 0)
            return error.UnsafeSqliteConfiguration;
    }
    return .{ .handle = handle };
}

extern fn sqlite3_limit(*c.sqlite3, c_int, c_int) c_int;
pub fn parameterLimit(self: Db) usize {
    return @intCast(sqlite3_limit(self.handle, 9, -1));
}
pub fn resetSession(self: Db, _: void) !void {
    try self.rollback();
}
pub fn close(self: Db) void {
    _ = c.sqlite3_close_v2(self.handle);
}

/// Execute trusted SQL, e.g. schema definitions. Use run/query for user data.
pub fn exec(self: Db, sql: [:0]const u8) !void {
    if (std.mem.findScalar(u8, sql, 0) != null) return error.InvalidSql;
    if (self.trace) |log| log(sql);
    if (c.sqlite3_exec(self.handle, sql.ptr, null, null, null) != c.SQLITE_OK)
        return self.failure(error.ExecFailed);
}

// SQLite already parsed the first statement, including quoted semicolons and
// trigger bodies. Never prepare the tail: some PRAGMAs act during preparation.
fn emptyTail(tail: []const u8) bool {
    var rest = tail;
    while (true) {
        rest = std.mem.trimStart(u8, rest, " ;\t\n\r\x0c");
        if (rest.len == 0) return true;
        if (std.mem.startsWith(u8, rest, "--")) {
            const end = std.mem.findScalar(u8, rest, '\n') orelse return true;
            rest = rest[end + 1 ..];
        } else if (std.mem.startsWith(u8, rest, "/*")) {
            const end = std.mem.find(u8, rest[2..], "*/") orelse return true;
            rest = rest[end + 4 ..];
        } else return false;
    }
}

fn compile(self: Db, comptime Plan: type) !*c.sqlite3_stmt {
    if (@hasDecl(Plan, "dialect") and Plan.dialect != .sqlite) @compileError("expected SQLite plan");
    var ptr: ?*c.sqlite3_stmt = null;
    const sql: [:0]const u8 = Plan.sql;
    if (comptime std.mem.findScalar(u8, sql, 0) != null) return error.InvalidSql;
    var tail: [*:0]const u8 = undefined;
    if (c.sqlite3_prepare_v2(self.handle, sql.ptr, @intCast(sql.len + 1), &ptr, &tail) != c.SQLITE_OK)
        return self.failure(error.PrepareFailed);
    const stmt = ptr orelse return error.EmptyStatement;
    errdefer _ = c.sqlite3_finalize(stmt);
    if (tail[0] != 0 and !emptyTail(std.mem.span(tail))) return error.MultipleStatements;
    if (c.sqlite3_bind_parameter_count(stmt) != std.meta.fieldNames(Plan.Args).len) return error.ParameterCount;
    return stmt;
}
fn prepare(self: Db, comptime Plan: type, args: Plan.Args) !*c.sqlite3_stmt {
    const stmt = try self.compile(Plan);
    errdefer _ = c.sqlite3_finalize(stmt);
    try self.bindArgs(Plan, stmt, args);
    return stmt;
}
fn bindArgs(self: Db, comptime Plan: type, stmt: *c.sqlite3_stmt, args: Plan.Args) !void {
    @setEvalBranchQuota(types.branches(Plan.Args));
    if (self.trace) |log| log(Plan.sql);
    const fields = comptime std.meta.fieldNames(Plan.Args);

    inline for (fields, 1..) |field, i| try bind(stmt, i, @field(args, field));
}

// SQLITE_TRANSIENT is the all-ones sentinel, not an aligned function pointer.
// Use the ABI-compatible opaque pointer to pass it on strict-alignment targets.
extern fn sqlite3_bind_text(stmt: *c.sqlite3_stmt, index: c_int, data: [*]const u8, len: c_int, destructor: ?*anyopaque) c_int;

fn bind(stmt: *c.sqlite3_stmt, i: c_int, value: anytype) !void {
    const T = @TypeOf(value);
    if (@typeInfo(T) == .optional) {
        if (value) |v| return bind(stmt, i, v);
        if (c.sqlite3_bind_null(stmt, i) != c.SQLITE_OK) return error.BindFailed;
        return;
    }
    // SQLITE_TRANSIENT copies text, so these buffers may end with this call.
    var buf: types.Buffer(T) = undefined;
    return bindStored(stmt, i, types.encode(T, value, &buf));
}

fn bindStored(stmt: *c.sqlite3_stmt, i: c_int, value: anytype) !void {
    const T = @TypeOf(value);
    if (comptime types.family(T) == .decimal) {
        try value.check();
        var text: [41]u8 = undefined;
        return bindStored(stmt, i, value.write(&text));
    }
    const rc = switch (T) {
        types.Date => c.sqlite3_bind_int64(stmt, i, value.days_since_epoch),
        types.Timestamp => c.sqlite3_bind_int64(stmt, i, value.unix_micros),
        types.Uuid => return bindStored(stmt, i, types.Blob{ .bytes = &value }),
        types.Json => return bindStored(stmt, i, value.text),
        types.Blob => c.sqlite3_bind_blob(stmt, i, if (value.bytes.len == 0) "" else value.bytes.ptr, std.math.cast(c_int, value.bytes.len) orelse return error.BlobTooLong, @ptrFromInt(std.math.maxInt(usize))),
        i64 => c.sqlite3_bind_int64(stmt, i, value),
        f64 => c.sqlite3_bind_double(stmt, i, value),
        bool => c.sqlite3_bind_int(stmt, i, @intFromBool(value)),
        []const u8 => sqlite3_bind_text(stmt, i, if (value.len == 0) "" else value.ptr, std.math.cast(c_int, value.len) orelse return error.TextTooLong, @ptrFromInt(std.math.maxInt(usize))),
        else => @compileError("unsupported SQLite parameter: " ++ @typeName(T)),
    };
    if (rc != c.SQLITE_OK) return error.BindFailed;
}

pub fn run(self: Db, comptime Plan: type, args: Plan.Args) !usize {
    var timer = Observer.begin(self.observer, .sqlite, Plan.sql);
    defer Observer.Timer.finish(timer);
    errdefer if (timer) |*watch| {
        watch.failed = true;
    };
    return self.runImpl(Plan, args);
}
fn runImpl(self: Db, comptime Plan: type, args: Plan.Args) !usize {
    const stmt = try self.prepare(Plan, args);
    defer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_column_count(stmt) != 0) return error.ExpectedWrite;
    return self.stepWrite(stmt);
}

fn stepWrite(self: Db, stmt: *c.sqlite3_stmt) !usize {
    // sqlite3_changes retains the last DML count after DDL. Use the cumulative
    // counter only as a change signal, never as a delta (it includes triggers).
    const before = c.sqlite3_total_changes(self.handle);
    if (c.sqlite3_step(stmt) != c.SQLITE_DONE) return self.failure(error.WriteFailed);
    if (c.sqlite3_total_changes(self.handle) == before) return 0;
    return @intCast(c.sqlite3_changes(self.handle));
}

fn requireValueRow(comptime Row: type) void {
    @setEvalBranchQuota(types.branches(Row));
    inline for (std.meta.fieldNames(Row)) |field| {
        const T = types.scalar(@FieldType(Row, field));
        if (types.holdsSlice(T))
            @compileError("one requires value fields; use fetchOne or a cursor for text and blobs");
    }
}

/// First row by value, without allocation by the ORM. Additional rows are ignored.
pub fn one(self: Db, comptime P: type, args: P.Args) !?P.Row {
    comptime requireValueRow(P.Row);
    var timer = Observer.begin(self.observer, .sqlite, P.sql);
    defer Observer.Timer.finish(timer);
    errdefer if (timer) |*watch| {
        watch.failed = true;
    };
    const stmt = try self.prepare(P, args);
    defer _ = c.sqlite3_finalize(stmt);
    if (sqlite3_stmt_readonly(stmt) == 0) return error.ExpectedRead;
    if (c.sqlite3_column_count(stmt) != std.meta.fieldNames(P.Row).len) return error.ColumnCount;
    return self.stepRow(P.Row, stmt);
}

pub fn query(self: Db, comptime Plan: type, args: Plan.Args) !Cursor(Plan.Row) {
    var timer = Observer.begin(self.observer, .sqlite, Plan.sql);
    errdefer {
        if (timer) |*watch| watch.failed = true;
        Observer.Timer.finish(timer);
    }
    var rows = try self.queryImpl(Plan, args);
    rows.timer = timer;
    return rows;
}
fn queryImpl(self: Db, comptime Plan: type, args: Plan.Args) !Cursor(Plan.Row) {
    const stmt = try self.prepare(Plan, args);
    errdefer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_column_count(stmt) != std.meta.fieldNames(Plan.Row).len) return error.ColumnCount;
    return .{ .stmt = stmt, .db = self };
}

/// Materialize the complete result into caller-owned storage. On error
/// discard both buffers. Text fields point into text, never into SQLite.
pub fn fetchInto(self: Db, comptime Plan: type, args: Plan.Args, rows: []Plan.Row, text: []u8) ![]Plan.Row {
    var cursor = try self.query(Plan, args);
    defer cursor.close();
    return @import("owned.zig").into(&cursor, Plan, rows, text);
}

pub fn Cursor(comptime Row: type) type {
    return struct {
        timer: ?Observer.Timer = null,
        db: Db,
        stmt: *c.sqlite3_stmt,
        active: ?*bool = null,
        done: bool = false,

        pub fn close(self: @This()) void {
            defer Observer.Timer.finish(self.timer);
            if (self.active) |active| {
                _ = c.sqlite3_reset(self.stmt);
                _ = c.sqlite3_clear_bindings(self.stmt);
                active.* = false;
            } else _ = c.sqlite3_finalize(self.stmt);
        }

        /// Text slices are borrowed until the next step or close.
        pub fn next(self: *@This()) !?Row {
            errdefer if (self.timer) |*timer| {
                timer.failed = true;
            };
            if (self.done) return null;
            self.done = true;
            const row = try self.db.stepRow(Row, self.stmt) orelse return null;
            self.done = false;
            return row;
        }
    };
}

inline fn stepRow(self: Db, comptime Row: type, stmt: *c.sqlite3_stmt) !?Row {
    @setEvalBranchQuota(types.branches(Row));
    switch (c.sqlite3_step(stmt)) {
        c.SQLITE_DONE => return null,
        c.SQLITE_ROW => {},
        else => return self.failure(error.ReadFailed),
    }
    var row: Row = undefined;
    inline for (comptime std.meta.fieldNames(Row), 0..) |field, i| {
        @field(row, field) = try read(@FieldType(Row, field), stmt, i);
    }
    return row;
}

fn read(comptime T: type, stmt: *c.sqlite3_stmt, i: c_int) !T {
    return readTyped(T, stmt, i, c.sqlite3_column_type(stmt, i));
}

fn readTyped(comptime T: type, stmt: *c.sqlite3_stmt, i: c_int, kind: c_int) !T {
    if (@typeInfo(T) == .optional) {
        if (kind == c.SQLITE_NULL) return null;
        return try readTyped(@typeInfo(T).optional.child, stmt, i, kind);
    }
    if (kind == c.SQLITE_NULL) return error.UnexpectedNull;
    const Stored = types.Encoded(T);
    if (T != Stored) return types.decode(T, try readTyped(Stored, stmt, i, kind));
    if (comptime types.family(T) == .decimal) return T.parse(try readTyped([]const u8, stmt, i, kind));
    if (T == types.Json) return .{ .text = try readTyped([]const u8, stmt, i, kind) };
    if (T == types.Date) return .{ .days_since_epoch = std.math.cast(i32, try readTyped(i64, stmt, i, kind)) orelse return error.InvalidDate };
    if (T == types.Timestamp) return .{ .unix_micros = try readTyped(i64, stmt, i, kind) };
    if (T == types.Blob or T == types.Uuid) {
        if (kind != c.SQLITE_BLOB) return error.ColumnType;
        const ptr = c.sqlite3_column_blob(stmt, i);
        const len: usize = @intCast(c.sqlite3_column_bytes(stmt, i));
        const bytes: []const u8 = if (ptr) |v| v[0..len] else if (len == 0) "" else return error.OutOfMemory;
        if (T == types.Uuid) return if (len == 16) bytes[0..16].* else error.InvalidUuid;
        return .{ .bytes = bytes };
    }
    if (T == i64 or T == bool) {
        if (kind != c.SQLITE_INTEGER) return error.ColumnType;
        const n = c.sqlite3_column_int64(stmt, i);
        if (T == i64) return n;
        return switch (n) {
            0 => false,
            1 => true,
            else => error.InvalidBoolean,
        };
    }
    if (T == f64) {
        if (kind != c.SQLITE_FLOAT and kind != c.SQLITE_INTEGER) return error.ColumnType;
        return c.sqlite3_column_double(stmt, i);
    }
    if (T == []const u8) {
        if (kind != c.SQLITE_TEXT) return error.ColumnType;
        const ptr = c.sqlite3_column_text(stmt, i) orelse return error.OutOfMemory;
        return ptr[0..@intCast(c.sqlite3_column_bytes(stmt, i))];
    }
    @compileError("unsupported SQLite column: " ++ @typeName(T));
}

test "SQLite copies text parameters, handles nullable values and rejects invalid booleans" {
    const db = try open(":memory:");
    defer db.close();
    const Plan = struct {
        pub const Args = struct { text: []const u8, n: ?i64, flag: bool, score: f64 };
        pub const Row = Args;
        pub const sql = "SELECT ?, ?, ?, ?";
    };
    var bytes = [_]u8{ 'a', 0, 'b' };
    var cursor = try db.query(Plan, .{ .text = &bytes, .n = 42, .flag = true, .score = 1.5 });
    defer cursor.close();
    bytes[0] = 'z';
    const row = (try cursor.next()).?;
    try std.testing.expectEqualStrings("a\x00b", row.text);
    try std.testing.expect(row.n == 42 and row.flag and row.score == 1.5);
    try std.testing.expect(try cursor.next() == null);
    try std.testing.expect(try cursor.next() == null);
    const Bad = struct {
        pub const Args = struct {};
        pub const Row = struct { flag: bool };
        pub const sql = "SELECT 2";
    };
    var bad = try db.query(Bad, .{});
    defer bad.close();
    try std.testing.expectError(error.InvalidBoolean, bad.next());
}

extern fn sqlite3_get_autocommit(db: *c.sqlite3) c_int;

/// The callback owns exclusive use of this connection until it returns.
/// Close cursors inside the callback. Do not issue transaction control SQL.
pub fn transaction(self: Db, context: anytype, comptime callback: anytype) !void {
    try self.exec("BEGIN");
    callback(self, context) catch |err| {
        try self.rollback();
        return err;
    };
    self.exec("COMMIT") catch |err| {
        try self.rollback();
        return err;
    };
}

fn rollback(self: Db) !void {
    // A constraint with ON CONFLICT ROLLBACK may already have ended the transaction.
    if (sqlite3_get_autocommit(self.handle) == 0)
        self.exec("ROLLBACK") catch return error.RollbackFailed;
}

test "transaction rolls back callback and deferred commit errors and remains reusable" {
    const db = try open(":memory:");
    defer db.close();
    try db.exec("PRAGMA foreign_keys=ON; CREATE TABLE parent(id INTEGER PRIMARY KEY); CREATE TABLE child(id INTEGER REFERENCES parent(id) DEFERRABLE INITIALLY DEFERRED);");
    const Work = struct {
        fn insert(conn: Db, fail: bool) !void {
            try conn.exec("INSERT INTO child VALUES(1)");
            if (fail) return error.Cancelled;
        }
    };
    try std.testing.expectError(error.Cancelled, db.transaction(true, Work.insert));
    try std.testing.expectError(error.ForeignKeyViolation, db.transaction(false, Work.insert));
    try db.exec("INSERT INTO parent VALUES(1)");
    try db.transaction(false, Work.insert);
    const Count = struct {
        pub const Args = struct {};
        pub const Row = struct { count: i64 };
        pub const sql = "SELECT COUNT(*) FROM child";
    };
    var rows = try db.query(Count, .{});
    defer rows.close();
    try std.testing.expectEqual(@as(i64, 1), (try rows.next()).?.count);
}

/// Compare the visible stored columns of the resolved SQLite table or view.
pub fn checkColumns(self: Db, comptime Model: type) !void {
    const Info = struct {
        pub const Args = @Tuple(&.{[]const u8});
        pub const Row = struct { name: []const u8, decl: []const u8, required: i64 };
        pub const sql = "SELECT name, CASE WHEN pk=1 AND upper(type)='INTEGER' THEN 'BIGINT' ELSE type END, [notnull] FROM pragma_table_xinfo(?) WHERE hidden = 0";
    };
    var rows = try self.query(Info, .{Model.table_name});
    defer rows.close();
    try @import("columns.zig").compare(Model, .sqlite, &rows);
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

/// Caller-managed single-plan cache for repeated writes on one connection.
pub fn prepareWrite(self: Db, comptime P: type) !PreparedWrite(P) {
    const stmt = try self.compile(P);
    errdefer _ = c.sqlite3_finalize(stmt);
    if (c.sqlite3_column_count(stmt) != 0) return error.ExpectedWrite;
    return .{ .db = self, .stmt = stmt };
}

pub fn PreparedWrite(comptime P: type) type {
    return struct {
        db: Db,
        stmt: *c.sqlite3_stmt,
        pub fn close(self: @This()) void {
            _ = c.sqlite3_finalize(self.stmt);
        }
        pub fn run(self: @This(), args: P.Args) !usize {
            var timer = Observer.begin(self.db.observer, .sqlite, P.sql);
            defer Observer.Timer.finish(timer);
            errdefer if (timer) |*watch| {
                watch.failed = true;
            };
            return self.runImpl(args);
        }
        fn runImpl(self: @This(), args: P.Args) !usize {
            defer {
                _ = c.sqlite3_reset(self.stmt);
                _ = c.sqlite3_clear_bindings(self.stmt);
            }
            try self.db.bindArgs(P, self.stmt, args);
            return self.db.stepWrite(self.stmt);
        }
    };
}

/// Append-only trusted migrations. Reserve PRAGMA user_version for this list.
/// Steps must not contain transaction control or change user_version.
pub fn migrate(self: Db, comptime steps: []const [:0]const u8) !void {
    try self.exec("BEGIN IMMEDIATE");
    self.applySteps(steps) catch |err| {
        try self.rollback();
        return err;
    };
}
fn applySteps(self: Db, comptime steps: []const [:0]const u8) !void {
    const Version = struct {
        pub const sql = "PRAGMA user_version";
        pub const Args = struct {};
        pub const Row = struct { version: i64 };
    };
    const version = blk: {
        var rows = try self.query(Version, .{});
        defer rows.close();
        break :blk (try rows.next() orelse return error.InvalidVersion).version;
    };
    if (version < 0 or version > steps.len) return error.InvalidVersion;
    for (steps, 0..) |step, i| if (i >= version) try self.exec(step);
    try self.exec(std.fmt.comptimePrint("PRAGMA user_version={d}", .{steps.len}));
    try self.exec("COMMIT");
}

extern fn sqlite3_stmt_readonly(*c.sqlite3_stmt) c_int;

pub fn prepareRead(self: Db, comptime P: type) !PreparedRead(P) {
    const stmt = try self.compile(P);
    errdefer _ = c.sqlite3_finalize(stmt);
    if (sqlite3_stmt_readonly(stmt) == 0) return error.ExpectedRead;
    if (c.sqlite3_column_count(stmt) != std.meta.fieldNames(P.Row).len) return error.ColumnCount;
    return .{ .db = self, .stmt = stmt };
}

pub fn PreparedRead(comptime P: type) type {
    return struct {
        db: Db,
        stmt: *c.sqlite3_stmt,
        active: bool = false,
        pub fn close(self: *@This()) void {
            std.debug.assert(!self.active);
            _ = c.sqlite3_finalize(self.stmt);
            self.* = undefined;
        }
        /// Reset on every exit, including conversion errors.
        pub fn one(self: *@This(), args: P.Args) !?P.Row {
            @setEvalBranchQuota(types.branches(P.Row));
            comptime requireValueRow(P.Row);
            var timer = Observer.begin(self.db.observer, .sqlite, P.sql);
            defer Observer.Timer.finish(timer);
            errdefer if (timer) |*watch| {
                watch.failed = true;
            };
            if (self.active) return error.CursorActive;
            self.active = true;
            defer self.active = false;
            // Every execution rebinds every slot. Scalar bindings own no buffers.
            const owns_bytes = comptime blk: {
                for (std.meta.fieldNames(P.Args)) |field| {
                    const T = types.scalar(@FieldType(P.Args, field));
                    switch (types.family(T)) {
                        .int, .float, .boolean, .date, .timestamp => {},
                        else => break :blk true,
                    }
                }
                break :blk false;
            };
            defer {
                _ = c.sqlite3_reset(self.stmt);
                if (owns_bytes) _ = c.sqlite3_clear_bindings(self.stmt);
            }
            try self.db.bindArgs(P, self.stmt, args);
            return self.db.stepRow(P.Row, self.stmt);
        }
        pub fn query(self: *@This(), args: P.Args) !Cursor(P.Row) {
            var timer = Observer.begin(self.db.observer, .sqlite, P.sql);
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
            errdefer _ = c.sqlite3_clear_bindings(self.stmt);
            try self.db.bindArgs(P, self.stmt, args);
            self.active = true;
            return .{ .db = self.db, .stmt = self.stmt, .active = &self.active };
        }
    };
}

/// Roll back only this callback on failure. Use distinct names within a transaction.
pub fn savepoint(self: Db, comptime name: []const u8, context: anytype, comptime callback: anytype) !void {
    if (sqlite3_get_autocommit(self.handle) != 0) return error.TransactionRequired;
    return @import("savepoint.zig").run(self, .sqlite, exec, name, context, callback);
}

test "one returns only value fields and prepared reads recover after errors" {
    const t = std.testing;
    const db = try open(":memory:");
    defer db.close();
    const Q = struct {
        pub const sql: [:0]const u8 = "SELECT ? AS flag WHERE ? > 0";
        pub const Args = @Tuple(&.{ ?i64, i64 });
        pub const Row = struct { flag: ?bool };
    };
    try t.expect(try db.one(Q, .{ 1, 0 }) == null);
    try t.expect((try db.one(Q, .{ null, 1 })).?.flag == null);
    try t.expect((try db.one(Q, .{ 1, 1 })).?.flag.?);
    var stmt = try db.prepareRead(Q);
    defer stmt.close();
    try t.expectError(error.InvalidBoolean, stmt.one(.{ 2, 1 }));
    try t.expect(!(try stmt.one(.{ 0, 1 })).?.flag.?);
    {
        var rows = try stmt.query(.{ 1, 1 });
        defer rows.close();
        try t.expectError(error.CursorActive, stmt.one(.{ 0, 1 }));
        try t.expect((try rows.next()).?.flag.?);
    }
    try t.expect(try stmt.one(.{ 1, 0 }) == null);
    const Multi = struct {
        pub const sql: [:0]const u8 = "SELECT 1 UNION ALL SELECT 2";
        pub const Row = struct { n: i64 };
        pub const Args = @Tuple(&.{});
    };
    try t.expectEqual(1, (try db.one(Multi, .{})).?.n);
    const Write = struct {
        pub const sql: [:0]const u8 = "INSERT INTO probe VALUES (1) RETURNING id";
        pub const Row = Multi.Row;
        pub const Args = Multi.Args;
    };
    try db.exec("CREATE TABLE probe(id INTEGER)");
    try t.expectError(error.ExpectedRead, db.one(Write, .{}));
    const Count = struct {
        pub const sql: [:0]const u8 = "SELECT count(*) FROM probe";
        pub const Row = Multi.Row;
        pub const Args = Multi.Args;
    };
    try t.expectEqual(0, (try db.one(Count, .{})).?.n);
}

test "prepared one replaces text input and handles empty text" {
    const db = try open(":memory:");
    defer db.close();
    const Q = struct {
        pub const sql: [:0]const u8 = "SELECT length(?)";
        pub const Args = @Tuple(&.{?[]const u8});
        pub const Row = struct { n: ?i64 };
    };
    var stmt = try db.prepareRead(Q);
    defer stmt.close();
    try std.testing.expectEqual(3, (try stmt.one(.{"abc"})).?.n.?);
    try std.testing.expect((try stmt.one(.{null})).?.n == null);
    try std.testing.expectEqual(0, (try stmt.one(.{""})).?.n.?);
}
