const orm = @import("root.zig");

/// The caller has checked for an active outer transaction. Keep every command
/// static so no caller data can be interpolated into transaction control SQL.
pub fn run(db: anytype, comptime d: orm.Dialect, comptime command: anytype, comptime name: []const u8, context: anytype, comptime callback: anytype) !void {
    if (name.len > 63) @compileError("savepoint name exceeds 63 bytes");
    const ident = comptime d.quote(name);
    const release = comptime "RELEASE SAVEPOINT " ++ ident;
    try command(db, "SAVEPOINT " ++ ident);
    callback(db, context) catch |err| {
        command(db, "ROLLBACK TO SAVEPOINT " ++ ident) catch return error.SavepointRollbackFailed;
        command(db, release) catch return error.SavepointReleaseFailed;
        return err;
    };
    command(db, release) catch return error.SavepointReleaseFailed;
}
