// Shared MySQL and MariaDB adapter using MariaDB Connector/C.
const std = @import("std");
const Db = @This();
const Connection = opaque {};
const Statement = opaque {};
handle: *Connection,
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
const Param = extern struct { ptr: ?*const anyopaque, len: c_ulong, kind: enum(c_int) { nil, integer, real, boolean, text } };
extern fn orm_execute(*Statement, [*]const Param, usize) c_int;

pub const Config = struct { host: [:0]const u8, user: [:0]const u8, password: [:0]const u8, database: [:0]const u8, port: u16 = 3306 };
pub fn open(cfg: Config) !Db {
    for ([_][:0]const u8{ cfg.host, cfg.user, cfg.password, cfg.database }) |v| if (std.mem.findScalar(u8, v, 0) != null) return error.InvalidConfig;
    const conn = mysql_init(null) orelse return error.OutOfMemory;
    errdefer mysql_close(conn);
    _ = mysql_real_connect(conn, cfg.host.ptr, cfg.user.ptr, cfg.password.ptr, cfg.database.ptr, cfg.port, null, 0) orelse return error.ConnectionFailed;
    if (mysql_set_character_set(conn, "utf8mb4") != 0) return error.CharsetFailed;
    return .{ .handle = conn };
}
pub fn close(self: Db) void {
    mysql_close(self.handle);
}
/// Execute trusted schema SQL only.
pub fn exec(self: Db, sql: []const u8) !void {
    if (mysql_real_query(self.handle, sql.ptr, @intCast(sql.len)) != 0) return error.ExecutionFailed;
    if (mysql_field_count(self.handle) != 0) {
        const result = mysql_store_result(self.handle) orelse return error.ExecutionFailed;
        mysql_free_result(result);
        return error.ExpectedWrite;
    }
}
fn param(ptr: anytype) Param {
    const T = @TypeOf(ptr.*);
    if (@typeInfo(T) == .optional) {
        if (ptr.*) |*v| return param(v);
        return .{ .ptr = null, .len = 0, .kind = .nil };
    }
    if (T == []const u8) return .{ .ptr = if (ptr.len == 0) @ptrCast("".ptr) else ptr.ptr, .len = @intCast(ptr.len), .kind = .text };
    return .{ .ptr = ptr, .len = @sizeOf(T), .kind = switch (T) {
        i64 => .integer,
        f64 => .real,
        bool => .boolean,
        else => @compileError("unsupported MySQL parameter"),
    } };
}
pub fn run(self: Db, comptime P: type, args: P.Args) !u64 {
    if (P.dialect != .mysql and P.dialect != .mariadb) @compileError("expected MySQL or MariaDB plan");
    const stmt = mysql_stmt_init(self.handle) orelse return error.OutOfMemory;
    defer _ = mysql_stmt_close(stmt);
    if (mysql_stmt_prepare(stmt, P.sql.ptr, P.sql.len) != 0) return error.PrepareFailed;
    if (mysql_stmt_field_count(stmt) != 0) return error.ExpectedWrite;
    const fields = comptime std.meta.fieldNames(P.Args);
    var params: [fields.len]Param = undefined;
    inline for (fields, 0..) |name, i| params[i] = param(&@field(args, name));
    if (orm_execute(stmt, &params, params.len) != 0) return error.ExecutionFailed;
    return mysql_stmt_affected_rows(stmt);
}
