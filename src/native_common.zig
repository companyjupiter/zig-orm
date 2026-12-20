//! Shared conventions for the Unix socket and TLS clients.
const std = @import("std");

/// Io.concurrent needs a concrete call signature. Capture the plan in the
/// task type so only runtime arguments cross the task boundary.
pub fn fetchAsync(io: std.Io, db: anytype, comptime Plan: type, args: Plan.Args, rows: []Plan.Row, text: []u8) !std.Io.Future(anyerror![]Plan.Row) {
    const Task = struct {
        fn run(client: @TypeOf(db), params: Plan.Args, out: []Plan.Row, buf: []u8) anyerror![]Plan.Row {
            return client.fetchInto(Plan, params, out, buf);
        }
    };
    return io.concurrent(Task.run, .{ db, args, rows, text });
}
