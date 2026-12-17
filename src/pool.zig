const std = @import("std");

/// Fixed-capacity pool. Keep it at a stable address and join workers before deinit.
pub fn Pool(comptime Driver: type, comptime size: usize) type {
    if (size == 0) @compileError("empty connection pool");
    return struct {
        const Self = @This();
        const Slot = struct { busy: std.atomic.Value(bool) = .init(false), db: Driver };
        slots: [size]Slot,

        pub fn init(config: anytype) !Self {
            var self: Self = undefined;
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
            for (&self.slots) |*slot| {
                if (slot.busy.cmpxchgStrong(false, true, .acquire, .monotonic) != null) continue;
                defer slot.busy.store(false, .release);
                return callback(slot.db, context);
            }
            return error.PoolExhausted;
        }
    };
}
