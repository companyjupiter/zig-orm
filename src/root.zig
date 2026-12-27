//! Typed query plans and database adapters. See docs/compatibility.md for the 3.x contract.
pub const version = "3.7.0";
const std = @import("std");

pub const Db = @import("sqlite.zig");
/// Name the owned result type when returning rows across a function boundary.
pub const OwnedResult = @import("owned.zig").Result;
pub const Dialect = @import("sql.zig").Dialect;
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
pub const StatementKind = @import("sql.zig").StatementKind;
pub const statementKind = @import("sql.zig").statementKind;
pub const Model = @import("model.zig").Model;

test {
    _ = @import("tests.zig");
    _ = @import("type_tests.zig");
    _ = @import("pg_codec.zig");
    _ = @import("server_errors.zig");
    _ = @import("native_common.zig");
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
pub const Decimal = types_sql.Decimal;
pub const Json = types_sql.Json;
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
