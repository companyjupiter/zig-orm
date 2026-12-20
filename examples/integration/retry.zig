const std = @import("std");
const orm = @import("orm");
const Log = orm.Model("retry_log", struct { id: i64 });

pub fn verify(db: orm.Postgres, comptime force: [:0]const u8) !void {
    _ = try db.run(Log.createTable(.postgres, .{ .temporary = true, .primary_key = &.{.id} }), .{});
    const Work = struct {
        attempts: u8 = 0,
        failures: u8,
        fn apply(tx: orm.Postgres, self: *@This()) !void {
            self.attempts += 1;
            _ = try tx.run(Log.insert(.postgres), .{7});
            if (self.attempts <= self.failures) {
                const Fail = struct {
                    pub const sql = force;
                    pub const dialect = orm.Dialect.postgres;
                    pub const Args = @Tuple(&.{});
                };
                _ = try tx.run(Fail, .{});
            }
        }
    };
    var work = Work{ .failures = 2 };
    try std.testing.expectError(error.InvalidAttemptLimit, db.transactionRetry(0, &work, Work.apply));
    try std.testing.expectEqual(0, work.attempts);
    try std.testing.expectError(error.SerializationFailure, db.transactionRetry(2, &work, Work.apply));
    try std.testing.expectEqual(2, work.attempts);
    work = .{ .failures = 1 };
    try db.transactionRetry(3, &work, Work.apply);
    try std.testing.expectEqual(2, work.attempts);
    work = .{ .failures = 0 };
    try std.testing.expectError(error.UniqueViolation, db.transactionRetry(3, &work, Work.apply));
    try std.testing.expectEqual(1, work.attempts);
    try std.testing.expectEqual(1, try db.run(Log.delete(.postgres, .id), .{7}));
}
