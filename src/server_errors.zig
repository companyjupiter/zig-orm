//! Server error codes shared by the C and Pure Zig drivers.
const std = @import("std");

pub const Postgres = error{ ReadOnlyServer, Deadlock, QueryCanceled, SerializationFailure, UniqueViolation, ForeignKeyViolation, NotNullViolation, CheckViolation, SchemaMismatch, DatabaseBusy, InvalidSql };
/// Null for codes without a specific error.
pub fn postgres(state: []const u8) ?Postgres {
    const table = .{
        .{ "25006", error.ReadOnlyServer },
        .{ "40P01", error.Deadlock },
        .{ "57014", error.QueryCanceled },
        .{ "40001", error.SerializationFailure },
        .{ "23505", error.UniqueViolation },
        .{ "23503", error.ForeignKeyViolation },
        .{ "23502", error.NotNullViolation },
        .{ "23514", error.CheckViolation },
        .{ "42P01", error.SchemaMismatch },
        .{ "42703", error.SchemaMismatch },
        .{ "55P03", error.DatabaseBusy },
        .{ "42601", error.InvalidSql },
    };
    inline for (table) |entry| if (std.mem.eql(u8, state, entry[0])) return entry[1];
    return null;
}

pub const MySql = error{ UniqueViolation, ForeignKeyViolation, NotNullViolation, CheckViolation, SchemaMismatch, Deadlock, QueryTimeout, DatabaseBusy, ReadOnlyServer, InvalidSql };
/// Codes shared by MySQL and MariaDB.
pub fn mysql(code: c_uint) ?MySql {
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
        1064 => error.InvalidSql,
        else => null,
    };
}

test "unknown server codes stay unclassified" {
    const t = std.testing;
    try t.expectEqual(error.UniqueViolation, postgres("23505").?);
    try t.expectEqual(null, postgres("22012"));
    try t.expectEqual(null, postgres(""));
    try t.expectEqual(error.Deadlock, mysql(1213).?);
    try t.expectEqual(null, mysql(1305));
}
