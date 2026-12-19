//! Pair two independent pools. Preserve transaction affinity and never replay work.
pub fn Router(comptime Writer: type, comptime Reader: type) type {
    return struct {
        const Self = @This();
        writer: *Writer,
        reader: *Reader,
        fallback: bool = true,
        pub const Intent = enum { read, consistent, write };

        pub fn withConnection(self: Self, intent: Intent, context: anytype, comptime callback: anytype) !void {
            self.route(intent, context, callback) catch |err| {
                const cause: anyerror = err;
                if (cause == error.ConnectionLost or cause == error.ReadOnlyServer) self.failover();
                return err;
            };
        }
        fn route(self: Self, intent: Intent, context: anytype, comptime callback: anytype) !void {
            if (intent != .read) return self.writer.withConnection(context, callback);
            const Call = struct {
                entered: bool = false,
                ctx: @TypeOf(context),
                fn invoke(db: Reader.Connection, c: *@This()) !void {
                    c.entered = true;
                    try callback(db, c.ctx);
                }
            };
            var call: Call = .{ .ctx = context };
            self.reader.withConnection(&call, Call.invoke) catch |err| {
                if (call.entered or !self.fallback) return err;
                switch (@as(anyerror, err)) {
                    error.ConnectionUnavailable, error.PoolExhausted, error.Timeout => return self.writer.withConnection(context, callback),
                    else => return err,
                }
            };
        }
        /// Signal a topology change after a promotion. In-flight callbacks finish on their original connection.
        pub fn failover(self: Self) void {
            self.writer.invalidate();
            self.reader.invalidate();
        }
        pub fn transaction(self: Self, context: anytype, comptime callback: anytype) !void {
            const Adapter = struct {
                fn run(db: Writer.Connection, ctx: @TypeOf(context)) !void {
                    if (@hasField(Writer.Connection, "db")) return db.db.transaction(ctx, callback);
                    return db.transaction(ctx, callback);
                }
            };
            try self.withConnection(.write, context, Adapter.run);
        }
    };
}

test "writer affinity, failover, no replay after callback entry" {
    const std = @import("std");
    const F = struct {
        pub const PoolConfig = *State;
        const State = struct { writes: usize = 0, opens: usize = 0, down: bool = false };
        state: *State,
        pub fn open(s: *State) !@This() {
            if (s.down) return error.Offline;
            s.opens += 1;
            return .{ .state = s };
        }
        pub fn close(_: @This()) void {}
        pub fn healthy(db: @This()) bool {
            return !db.state.down;
        }
        pub fn transaction(db: @This(), ctx: anytype, comptime cb: anytype) !void {
            try cb(db, ctx);
        }
        fn disconnected(_: @This(), _: void) !void {
            return error.ConnectionLost;
        }
        fn work(db: @This(), fail: bool) !void {
            db.state.writes += 1;
            if (fail) return error.ConnectionUnavailable;
        }
    };
    const P = @import("pool.zig").Pool(F, 1);
    var a: F.State = .{};
    var b: F.State = .{};
    var w = try P.initManaged(std.testing.io, &a, 10);
    defer w.deinit();
    var r = try P.initManaged(std.testing.io, &b, 10);
    defer r.deinit();
    const router = Router(P, P){ .writer = &w, .reader = &r };
    try router.withConnection(.read, false, F.work);
    try std.testing.expectError(error.ConnectionUnavailable, router.withConnection(.read, true, F.work));
    try std.testing.expectEqual(0, a.writes);
    try router.transaction(false, F.work);
    try router.withConnection(.consistent, false, F.work);
    b.down = true;
    try router.withConnection(.read, false, F.work);
    try std.testing.expectEqual(3, a.writes);
    router.failover();
    try router.withConnection(.write, false, F.work);
    try std.testing.expectEqual(2, a.opens);
    try std.testing.expectEqual(2, b.writes);
    try std.testing.expectError(error.ConnectionLost, router.withConnection(.write, {}, F.disconnected));
    try router.withConnection(.consistent, false, F.work);
    try std.testing.expectEqual(3, a.opens);
}
