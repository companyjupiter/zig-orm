const std = @import("std");

/// Fixed-capacity pool. Keep it at a stable address and join workers before deinit.
pub fn Pool(comptime Driver: type, comptime size: usize) type {
    if (size == 0) @compileError("empty connection pool");
    return struct {
        const Self = @This();
        const Counter = std.atomic.Value(usize);
        const Slot = struct { busy: std.atomic.Value(bool) = .init(false), db: ?Driver, retry_at: i64 = 0, delay_ms: u32 = 100 };
        const Network = @hasDecl(Driver, "PoolConfig");
        // Network configuration strings are borrowed for the lifetime of the pool.
        config: if (Network) Driver.PoolConfig else void,
        slots: [size]Slot,
        io: ?std.Io = null,
        permits: std.Io.Semaphore = .{ .permits = size },
        wait_ms: u32 = 0,
        active: Counter = .init(0),
        waiting: Counter = .init(0),
        acquired: Counter = .init(0),
        rejected: Counter = .init(0),
        reconnects: Counter = .init(0),
        failures: Counter = .init(0),
        pub const Stats = struct { active: usize, waiting: usize, acquired: usize, rejected: usize, reconnects: usize, failures: usize };
        /// Independent relaxed loads. A snapshot can span concurrent changes.
        pub fn stats(self: *const Self) Stats {
            var out: Stats = undefined;
            inline for (comptime std.meta.fieldNames(Stats)) |name| @field(out, name) = @field(self, name).load(.monotonic);
            return out;
        }

        pub fn initManaged(io: std.Io, config: anytype, wait_ms: u32) !Self {
            var pool = try init(config);
            pool.io = io;
            pool.wait_ms = wait_ms;
            return pool;
        }

        pub fn init(config: anytype) !Self {
            var self: Self = .{ .config = undefined, .slots = undefined };
            self.config = if (Network) config else {};
            var opened: usize = 0;
            errdefer for (self.slots[0..opened]) |slot| if (slot.db) |db| db.close();
            for (&self.slots) |*slot| {
                slot.* = .{ .db = try Driver.open(config) };
                opened += 1;
            }
            return self;
        }
        pub fn deinit(self: *Self) void {
            for (&self.slots) |*slot| {
                std.debug.assert(!slot.busy.load(.acquire));
                if (slot.db) |db| db.close();
            }
            self.* = undefined;
        }
        /// The callback must close all cursors and finish transactions before returning.
        pub fn withConnection(self: *Self, context: anytype, comptime callback: anytype) !void {
            var admitted = false;
            errdefer if (!admitted) {
                _ = self.rejected.fetchAdd(1, .monotonic);
            };
            if (self.io) |io| {
                _ = self.waiting.fetchAdd(1, .monotonic);
                defer _ = self.waiting.fetchSub(1, .monotonic);
                try self.permits.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(self.wait_ms) } });
            }
            defer if (self.io) |io| self.permits.post(io);
            var unavailable = false;
            for (&self.slots) |*slot| {
                if (slot.busy.cmpxchgStrong(false, true, .acquire, .monotonic) != null) continue;
                defer slot.busy.store(false, .release);
                if (Network) {
                    // A failed session may still hold locks and count toward the
                    // server connection limit. Retire it before opening another.
                    if (slot.db) |db| {
                        if (!db.healthy()) {
                            db.close();
                            slot.db = null;
                        }
                    }
                    if (slot.db == null) {
                        if (self.io) |io| {
                            if (std.Io.Timestamp.now(io, .awake).toMilliseconds() < slot.retry_at) {
                                unavailable = true;
                                continue;
                            }
                        }
                        slot.db = Driver.open(self.config) catch {
                            if (self.io) |io| {
                                slot.retry_at = std.Io.Timestamp.now(io, .awake).toMilliseconds() + slot.delay_ms;
                                slot.delay_ms = @min(5000, slot.delay_ms * 2);
                            }
                            unavailable = true;
                            continue;
                        };
                        _ = self.reconnects.fetchAdd(1, .monotonic);
                        slot.delay_ms = 100;
                    }
                }
                if (slot.db == null) {
                    unavailable = true;
                    continue;
                }
                // Never replay a callback: a write may already have committed.
                admitted = true;
                _ = self.acquired.fetchAdd(1, .monotonic);
                _ = self.active.fetchAdd(1, .monotonic);
                defer _ = self.active.fetchSub(1, .monotonic);
                errdefer _ = self.failures.fetchAdd(1, .monotonic);
                const result = callback(slot.db.?, context);
                if (@hasDecl(Driver, "resetSession")) {
                    slot.db.?.resetSession(self.config) catch |err| {
                        slot.db.?.close();
                        slot.db = null;
                        try result;
                        return err;
                    };
                }
                return result;
            }
            if (unavailable) return error.ConnectionUnavailable;
            return error.PoolExhausted;
        }
    };
}
