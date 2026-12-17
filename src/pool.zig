const std = @import("std");

/// Fixed-capacity pool. Keep it at a stable address and join workers before deinit.
pub fn Pool(comptime Driver: type, comptime size: usize) type {
    if (size == 0) @compileError("empty connection pool");
    return struct {
        const Self = @This();
        const Slot = struct { busy: std.atomic.Value(bool) = .init(false), db: Driver };
        const Network = @hasDecl(Driver, "PoolConfig");
        // Network configuration strings are borrowed for the lifetime of the pool.
        config: if (Network) Driver.PoolConfig else void,
        slots: [size]Slot,

        pub fn init(config: anytype) !Self {
            var self: Self = undefined;
            self.config = if (Network) config else {};
            var opened: usize = 0;
            errdefer for (self.slots[0..opened]) |slot| slot.db.close();
            for (&self.slots) |*slot| {
                slot.* = .{ .db = try Driver.open(config) };
                opened += 1;
            }
            return self;
        }
        pub fn deinit(self: *Self) void {
            for (&self.slots) |*slot| {
                std.debug.assert(!slot.busy.load(.acquire));
                slot.db.close();
            }
            self.* = undefined;
        }
        /// The callback must close all cursors and finish transactions before returning.
        pub fn withConnection(self: *Self, context: anytype, comptime callback: anytype) !void {
            var unavailable = false;
            for (&self.slots) |*slot| {
                if (slot.busy.cmpxchgStrong(false, true, .acquire, .monotonic) != null) continue;
                defer slot.busy.store(false, .release);
                if (Network and !slot.db.healthy()) {
                    const fresh = Driver.open(self.config) catch {
                        unavailable = true;
                        continue;
                    };
                    slot.db.close();
                    slot.db = fresh;
                }
                // Never replay a callback: a write may already have committed.
                return callback(slot.db, context);
            }
            if (unavailable) return error.ConnectionUnavailable;
            return error.PoolExhausted;
        }
    };
}
