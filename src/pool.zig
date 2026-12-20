const std = @import("std");

/// Fixed-capacity pool. Keep it at a stable address and join workers before deinit.
pub fn Pool(comptime Driver: type, comptime size: usize) type {
    if (size == 0) @compileError("empty connection pool");
    return struct {
        const Self = @This();
        pub const Connection = Driver;
        const Counter = std.atomic.Value(usize);
        const ResetProbe = @hasDecl(Driver, "healthyAfterReset") and @hasDecl(Driver, "resetSession");
        const Slot = struct {
            busy: std.atomic.Value(bool) = .init(false),
            db: ?Driver,
            generation: usize = 0,
            born: i64 = 0,
            idle: i64 = 0,
            leased: std.atomic.Value(i64) = .init(-1),
            used: bool = false,
            retry_at: i64 = 0,
            delay_ms: u32 = 100,
            reset_at: if (ResetProbe) ?std.Io.Timestamp else void = if (ResetProbe) null else {},

            fn healthy(slot: *Slot, io: ?std.Io) bool {
                const db = slot.db.?;
                // A server-acknowledged reset is a one-use liveness check.
                // Bound its age even when the slot was briefly unclaimed.
                if (ResetProbe) {
                    if (slot.reset_at) |at| {
                        slot.reset_at = null;
                        if (at.durationTo(std.Io.Timestamp.now(io.?, .awake)).toNanoseconds() < std.time.ns_per_ms)
                            return db.healthyAfterReset();
                    }
                }
                return db.healthy();
            }
        };
        const Network = @hasDecl(Driver, "PoolConfig");
        const Waiter = struct {
            node: std.DoublyLinkedList.Node = .{},
            ready: std.Io.Event = .unset,
            index: usize = undefined,
        };
        // Network configuration strings are borrowed for the lifetime of the pool.
        config: if (Network) Driver.PoolConfig else void,
        slots: [size]Slot,
        io: ?std.Io = null,
        mutex: std.Io.Mutex = .init,
        queue: std.DoublyLinkedList = .{},
        wait_ms: u32 = 0,
        options: ?Options = null,
        generation: Counter = .init(0),
        active: Counter = .init(0),
        waiting: Counter = .init(0),
        acquired: Counter = .init(0),
        rejected: Counter = .init(0),
        reconnects: Counter = .init(0),
        failures: Counter = .init(0),
        open_failures: if (Network) Counter else void = if (Network) .init(0) else {},
        last_open_error: if (Network) std.atomic.Value(u16) else void = if (Network) .init(0) else {},

        /// Most recent failed open across all slots, retained after recovery.
        pub fn lastOpenError(self: *const Self) ?anyerror {
            if (!Network) return null;
            const code = self.last_open_error.load(.acquire);
            return if (code == 0) null else @errorFromInt(code);
        }
        pub const Options = struct {
            min: usize = 1,
            max: usize = size,
            wait_ms: u32 = 1000,
            idle_ms: u32 = 0,
            lifetime_ms: u32 = 0,
            leak_ms: u32 = 0,
        };

        fn limit(self: *const Self) usize {
            return if (self.options) |o| o.max else size;
        }
        fn nowMs(self: *const Self) i64 {
            return std.Io.Timestamp.now(self.io.?, .awake).toMilliseconds();
        }

        pub fn initElastic(io: std.Io, config: if (Network) Driver.PoolConfig else noreturn, o: Options) !Self {
            if (o.max > size or o.max == 0 or o.min > o.max) return error.InvalidPoolSize;
            var self: Self = .{ .config = config, .slots = @splat(.{ .db = null }), .options = o, .io = io, .wait_ms = o.wait_ms };
            errdefer self.deinit();
            for (self.slots[0..o.min]) |*slot| {
                slot.db = try Driver.open(config);
                slot.born = self.nowMs();
                slot.idle = slot.born;
                slot.used = true;
            }
            return self;
        }

        pub fn overdue(self: *const Self) usize {
            const o = self.options orelse return 0;
            if (o.leak_ms == 0) return 0;
            const now = self.nowMs();
            var count: usize = 0;
            for (self.slots[0..o.max]) |*slot| {
                const start = slot.leased.load(.acquire);
                if (start >= 0 and now - start >= o.leak_ms) count += 1;
            }
            return count;
        }

        fn retire(self: *Self, index: usize, now: i64) void {
            const o = self.options.?;
            const slot = &self.slots[index];
            const expired = o.lifetime_ms > 0 and now - slot.born >= o.lifetime_ms;
            const idle = index >= o.min and o.idle_ms > 0 and now - slot.idle >= o.idle_ms;
            if (expired or idle) {
                if (slot.db) |db| db.close();
                slot.db = null;
                if (ResetProbe) slot.reset_at = null;
            }
        }

        /// Call periodically when traffic stops. Never interrupts a lease.
        pub fn reap(self: *Self) void {
            const o = self.options orelse return;
            const now = self.nowMs();
            for (self.slots[o.min..o.max], o.min..) |*slot, i| {
                if (self.waiting.load(.monotonic) != 0) break;
                if (slot.busy.cmpxchgStrong(false, true, .acquire, .monotonic) != null) continue;
                defer self.release(i);
                self.retire(i, now);
            }
        }

        pub const Stats = struct { active: usize, waiting: usize, acquired: usize, rejected: usize, reconnects: usize, open_failures: usize = 0, failures: usize };
        /// Independent relaxed loads. A snapshot can span concurrent changes.
        pub fn stats(self: *const Self) Stats {
            var out: Stats = undefined;
            inline for (comptime std.meta.fieldNames(Stats)) |name| @field(out, name) = if (@FieldType(Self, name) == void) 0 else @field(self, name).load(.monotonic);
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
        pub fn invalidate(self: *Self) void {
            if (!Network) @compileError("only network pools can reconnect");
            _ = self.generation.fetchAdd(1, .release);
        }

        pub fn deinit(self: *Self) void {
            for (&self.slots) |*slot| {
                std.debug.assert(!slot.busy.load(.acquire));
                if (slot.db) |db| db.close();
            }
            self.* = undefined;
        }
        // Managed slots stay busy across a handoff. A new caller cannot take
        // a released connection while the oldest waiter is waking up.
        fn handoff(self: *Self, io: std.Io, index: usize) void {
            if (self.queue.popFirst()) |node| {
                const waiter: *Waiter = @fieldParentPtr("node", node);
                waiter.index = index;
                waiter.ready.set(io);
            } else {
                self.slots[index].busy.store(false, .release);
            }
        }

        // Managed releases only publish a free slot under the queue lock,
        // and only when no waiter exists. Handoffs keep busy set. An atomic
        // claim can therefore take a free slot but never a reservation.
        fn checkoutCallback(self: *Self, io: std.Io) !usize {
            if (self.waiting.load(.monotonic) == 0) {
                for (self.slots[0..self.limit()], 0..) |*slot, index| {
                    if (slot.busy.load(.monotonic)) continue;
                    if (slot.busy.cmpxchgStrong(false, true, .acquire, .monotonic) == null) return index;
                }
            }
            // Recheck under the lock before queueing to avoid a missed release.
            return self.checkout(io);
        }

        fn checkout(self: *Self, io: std.Io) !usize {
            const timeout: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(self.wait_ms) } };
            const deadline = timeout.toDeadline(io);
            try self.mutex.lock(io);
            defer self.mutex.unlock(io);
            for (self.slots[0..self.limit()], 0..) |*slot, index| {
                if (slot.busy.cmpxchgStrong(false, true, .acquire, .monotonic) == null) return index;
            }
            var waiter: Waiter = .{};
            self.queue.append(&waiter.node);
            _ = self.waiting.fetchAdd(1, .monotonic);
            defer _ = self.waiting.fetchSub(1, .monotonic);
            self.mutex.unlock(io);
            const result = waiter.ready.waitTimeout(io, deadline);
            // Synchronize with set() before destroying the stack waiter, even
            // if cancellation or a deadline raced with the handoff.
            self.mutex.lockUncancelable(io);
            result catch |err| {
                if (waiter.ready.isSet()) {
                    self.handoff(io, waiter.index);
                } else self.queue.remove(&waiter.node);
                return err;
            };
            return waiter.index;
        }

        fn release(self: *Self, index: usize) void {
            if (self.io) |io| {
                self.mutex.lockUncancelable(io);
                defer self.mutex.unlock(io);
                self.handoff(io, index);
            } else self.slots[index].busy.store(false, .release);
        }

        /// One PostgreSQL SELECT and session reset, with owned rows (libpq 14+).
        pub fn fetchAll(self: *Self, allocator: std.mem.Allocator, comptime P: type, args: P.Args) !@import("owned.zig").Result(P.Row) {
            if (!@hasDecl(Driver, "fetchAndReset")) @compileError("pool.fetchAll requires PostgreSQL");
            const Request = struct {
                allocator: std.mem.Allocator,
                args: P.Args,
                clean: bool = false,
                result: @import("owned.zig").Result(P.Row) = undefined,

                fn run(db: Driver, request: *@This()) !void {
                    request.result = try db.fetchAndReset(request.allocator, P, request.args, &request.clean);
                }
            };
            var request = Request{ .allocator = allocator, .args = args };
            try self.lease(&request, Request.run, true);
            return request.result;
        }

        const ReadState = struct {
            db: Driver,
            io: ?std.Io,
            used: bool = false,
            clean: bool = false,
            reset_at: ?std.Io.Timestamp = null,
        };

        /// Borrowed only for the callback. No raw connection access or second query.
        pub const SingleRead = opaque {
            pub fn fetchAll(self: *SingleRead, allocator: std.mem.Allocator, comptime P: type, args: P.Args) !@import("owned.zig").Result(P.Row) {
                const state: *ReadState = @ptrCast(@alignCast(self));
                if (state.used) return error.ReadAlreadyUsed;
                state.used = true;
                // Conservative age bound, including the query and any callback work.
                if (state.io) |io| state.reset_at = std.Io.Timestamp.now(io, .awake);
                return state.db.fetchAndReset(allocator, P, args, &state.clean);
            }
        };

        fn singleReadCallback(comptime F: type) bool {
            return switch (@typeInfo(F)) {
                .@"fn" => |f| f.param_types.len == 2 and f.param_types[0] == *SingleRead,
                .pointer => |ptr| singleReadCallback(ptr.child),
                else => false,
            };
        }

        /// The callback must close all cursors and finish transactions before returning.
        pub fn withConnection(self: *Self, context: anytype, comptime callback: anytype) !void {
            return self.lease(context, callback, false);
        }

        /// Move-only by convention. Close cursors before releasing the lease.
        pub const Lease = struct {
            pool: *Self,
            index: usize,
            db: Driver,

            /// Discard a failed session even when used in a defer.
            pub fn release(self: *Lease) void {
                self.finish() catch {};
            }

            /// Return the connection exactly once and report reset errors.
            pub fn finish(self: *Lease) !void {
                const pool = self.pool;
                const index = self.index;
                self.* = undefined;
                defer pool.checkin(index);
                errdefer _ = pool.failures.fetchAdd(1, .monotonic);
                try pool.reset(&pool.slots[index]);
            }

            /// A diagnostic belongs to this lease, never the next borrower.
            pub fn diagnose(self: *Lease, dest: *@import("diagnostic.zig")) void {
                dest.* = .{};
                self.db.diagnostic = dest;
            }
        };

        pub fn acquire(self: *Self) !Lease {
            const index = try self.reserve(false);
            return .{ .pool = self, .index = index, .db = self.slots[index].db.? };
        }

        fn reset(self: *Self, slot: *Slot) !void {
            if (@hasDecl(Driver, "resetSession")) {
                slot.db.?.resetSession(self.config) catch |err| {
                    slot.db.?.close();
                    slot.db = null;
                    return err;
                };
                if (ResetProbe) {
                    if (self.io) |io| slot.reset_at = std.Io.Timestamp.now(io, .awake);
                }
            }
        }

        inline fn checkin(self: *Self, index: usize) void {
            _ = self.active.fetchSub(1, .monotonic);
            if (self.options != null) {
                const slot = &self.slots[index];
                slot.leased.store(-1, .release);
                slot.idle = self.nowMs();
            }
            self.release(index);
        }

        inline fn reserve(self: *Self, comptime combined: bool) !usize {
            var admitted = false;
            errdefer if (!admitted) {
                _ = self.rejected.fetchAdd(1, .monotonic);
            };
            const reserved = if (self.io) |io|
                if (combined) try self.checkout(io) else try self.checkoutCallback(io)
            else
                null;
            var unavailable = false;
            const capacity = self.limit();
            for (0..capacity) |offset| {
                const index = ((reserved orelse 0) + offset) % capacity;
                const slot = &self.slots[index];
                if (index != reserved) {
                    if (slot.busy.cmpxchgStrong(false, true, .acquire, .monotonic) != null) continue;
                }
                var claimed = false;
                defer if (!claimed) self.release(index);
                if (Network) {
                    const epoch = self.generation.load(.acquire);
                    if (slot.generation != epoch) {
                        if (slot.db) |db| db.close();
                        slot.db = null;
                        slot.generation = epoch;
                        slot.retry_at = 0;
                        slot.delay_ms = 100;
                        if (ResetProbe) slot.reset_at = null;
                    }
                    if (self.options != null) self.retire(index, self.nowMs());
                    // A failed session may still hold locks and count toward the
                    // server connection limit. Retire it before opening another.
                    if (slot.db) |db| {
                        if (!slot.healthy(self.io)) {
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
                        slot.db = Driver.open(self.config) catch |err| {
                            self.last_open_error.store(@intFromError(err), .release);
                            _ = self.open_failures.fetchAdd(1, .monotonic);
                            switch (@as(anyerror, err)) {
                                error.OutOfMemory, error.Canceled, error.InvalidConfig, error.InvalidCaPath, error.EmptyCa, error.AuthenticationFailed => return err,
                                else => {},
                            }
                            if (self.io) |io| {
                                slot.retry_at = std.Io.Timestamp.now(io, .awake).toMilliseconds() + slot.delay_ms;
                                slot.delay_ms = @min(5000, slot.delay_ms * 2);
                            }
                            unavailable = true;
                            continue;
                        };
                        if (self.options != null) slot.born = self.nowMs();
                        if (self.options == null or slot.used) _ = self.reconnects.fetchAdd(1, .monotonic);
                        slot.used = true;
                        slot.delay_ms = 100;
                    }
                }
                if (slot.db == null) {
                    unavailable = true;
                    continue;
                }
                // Never replay a callback: a write may already have committed.
                if (self.options != null) slot.leased.store(self.nowMs(), .release);
                admitted = true;
                claimed = true;
                _ = self.acquired.fetchAdd(1, .monotonic);
                _ = self.active.fetchAdd(1, .monotonic);
                return index;
            }
            if (unavailable) return error.ConnectionUnavailable;
            return error.PoolExhausted;
        }

        fn lease(self: *Self, context: anytype, comptime callback: anytype, comptime combined: bool) !void {
            const index = try self.reserve(combined);
            const slot = &self.slots[index];
            defer self.checkin(index);
            errdefer _ = self.failures.fetchAdd(1, .monotonic);
            const single = comptime !combined and singleReadCallback(@TypeOf(callback));
            if (single and !@hasDecl(Driver, "fetchAndReset")) @compileError("SingleRead requires PostgreSQL");
            var state: if (single) ReadState else void = if (single) .{ .db = slot.db.?, .io = self.io } else {};
            const result = if (single) callback(@as(*SingleRead, @ptrCast(&state)), context) else callback(slot.db.?, context);
            if (combined or (single and state.used)) {
                const clean = if (combined) context.clean else if (single) state.clean else unreachable;
                if (!clean) {
                    slot.db.?.close();
                    slot.db = null;
                    try result;
                    return error.ResetFailed;
                }
                if (ResetProbe) {
                    if (self.io) |io| slot.reset_at = if (single) state.reset_at else std.Io.Timestamp.now(io, .awake);
                }
            } else self.reset(slot) catch |err| {
                try result;
                return err;
            };
            return result;
        }
    };
}

test "managed pool reuses a fresh reset once with or without a FIFO waiter" {
    const t = std.testing;
    const Fake = struct {
        const Self = @This();
        const Counts = struct { probes: usize = 0, local: usize = 0, invalid: bool = false, fail: bool = false };
        pub const PoolConfig = *Counts;
        counts: PoolConfig,
        pub fn open(c: PoolConfig) !Self {
            return .{ .counts = c };
        }
        pub fn close(_: Self) void {}
        pub fn healthy(db: Self) bool {
            db.counts.probes += 1;
            return true;
        }
        pub fn healthyAfterReset(db: Self) bool {
            db.counts.local += 1;
            return !db.counts.invalid;
        }
        pub fn resetSession(db: Self, _: PoolConfig) !void {
            if (db.counts.fail) return error.ResetFailed;
        }
        pub fn fetchAndReset(_: Self, _: std.mem.Allocator, comptime Plan: type, _: Plan.Args, _: *bool) !@import("owned.zig").Result(Plan.Row) {
            return error.PipelineFailed;
        }
        fn work(_: Self, _: void) !void {}
        fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            return .zero;
        }
    };
    const P = Pool(Fake, 1);
    var counts: Fake.Counts = .{};
    var clock = t.io.vtable.*;
    clock.now = Fake.now;
    var frozen = t.io;
    frozen.vtable = &clock;
    var pool = try P.initManaged(frozen, &counts, 1000);
    defer pool.deinit();
    const slot = &pool.slots[0];
    // No queued borrower. The next immediate checkout should still avoid a ping.
    try pool.withConnection({}, Fake.work);
    try pool.withConnection({}, Fake.work);
    try t.expectEqual(1, counts.probes);
    try t.expectEqual(1, counts.local);
    slot.reset_at = std.Io.Timestamp.zero.subDuration(.fromMilliseconds(1));
    try pool.withConnection({}, Fake.work);
    try t.expectEqual(2, counts.probes);
    try t.expectEqual(1, counts.local);
    counts = .{};

    // Emulate a parked waiter so we can inspect the slot before it wakes.
    var waiter: P.Waiter = .{};
    const Park = struct {
        pool: *P,
        waiter: *P.Waiter,
        fn duringLease(_: Fake, ctx: @This()) !void {
            ctx.pool.queue.append(&ctx.waiter.node);
        }
    };
    try pool.withConnection(Park{ .pool = &pool, .waiter = &waiter }, Park.duringLease);
    try t.expect(waiter.ready.isSet());
    try t.expectEqual(0, waiter.index);
    try t.expect(slot.reset_at != null);
    slot.reset_at = std.Io.Timestamp.zero.subDuration(.fromMilliseconds(1));
    try t.expect(slot.healthy(frozen));
    try t.expectEqual(1, counts.probes);
    try t.expectEqual(1, counts.local);
    counts = .{};
    try t.expect(slot.reset_at == null);
    slot.reset_at = .zero;
    try t.expect(slot.healthy(frozen));
    try t.expectEqual(1, counts.local);
    try t.expect(slot.reset_at == null);
    try t.expect(slot.healthy(t.io));
    try t.expectEqual(1, counts.local);
    pool.release(waiter.index);

    // Even a fresh acknowledgement cannot override a bad local driver state.
    try pool.withConnection({}, Fake.work);
    counts.invalid = true;
    try pool.withConnection({}, Fake.work);
    try t.expectEqual(1, pool.stats().reconnects);
    counts.invalid = false;
    counts.fail = true;
    try t.expectError(error.ResetFailed, pool.withConnection({}, Fake.work));
    try t.expect(slot.db == null and slot.reset_at == null);

    // An interrupted pipeline cannot hand out a slot with unconfirmed cleanup.
    counts.fail = false;
    const Read = struct {
        pub const Args = struct {};
        pub const Row = struct { value: i64 };
    };
    try t.expectError(error.PipelineFailed, pool.fetchAll(t.allocator, Read, .{}));
    try t.expect(slot.db == null and slot.reset_at == null);
    try pool.withConnection({}, Fake.work);
    try t.expectEqual(3, pool.stats().reconnects);

    const Callback = struct {
        fn swallow(db: *P.SingleRead, _: void) !void {
            try t.expectError(error.PipelineFailed, db.fetchAll(t.allocator, Read, .{}));
            try t.expectError(error.ReadAlreadyUsed, db.fetchAll(t.allocator, Read, .{}));
        }
        fn empty(_: *P.SingleRead, _: void) !void {}
    };
    // Even a callback that handles the query error cannot suppress failed cleanup.
    try t.expectError(error.ResetFailed, pool.withConnection({}, Callback.swallow));
    try t.expect(slot.db == null and slot.reset_at == null);
    counts.fail = true;
    try t.expectError(error.ResetFailed, pool.withConnection({}, Callback.empty));
    try t.expect(slot.db == null and slot.reset_at == null);
}

test "managed pool immediate checkout skips clock and never takes reserved slots" {
    const t = std.testing;
    const Fake = struct {
        pub fn open(_: void) !@This() {
            return .{};
        }
        pub fn close(_: @This()) void {}
        fn unexpectedClock(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            @panic("uncontended checkout computed a wait deadline");
        }
    };
    var vtable = t.io.vtable.*;
    vtable.now = Fake.unexpectedClock;
    var io = t.io;
    io.vtable = &vtable;
    var pool = try Pool(Fake, 2).initManaged(io, {}, 10);
    defer pool.deinit();
    const first = try pool.checkoutCallback(io);
    const second = try pool.checkoutCallback(io);
    try t.expect(first != second);
    var waiter: Pool(Fake, 2).Waiter = .{};
    pool.queue.append(&waiter.node);
    pool.release(first);
    try t.expect(waiter.ready.isSet());
    try t.expectEqual(first, waiter.index);
    pool.release(second);
    // Even with a zero waiter count, first is still reserved until released.
    const available = try pool.checkoutCallback(io);
    try t.expectEqual(second, available);
    pool.release(available);
    pool.release(waiter.index);
}

test "elastic growth, runtime cap, leak detection and retirement" {
    const F = struct {
        pub const PoolConfig = *usize;
        count: PoolConfig,
        pub fn open(c: PoolConfig) !@This() {
            c.* += 1;
            return .{ .count = c };
        }
        pub fn healthy(_: @This()) bool {
            return true;
        }
        pub fn close(db: @This()) void {
            db.count.* -= 1;
        }
        fn work(_: @This(), _: void) !void {}
        fn nested(db: @This(), p: *Pool(@This(), 3)) !void {
            try p.withConnection({}, work);
            try std.testing.expectEqual(2, db.count.*);
            p.slots[0].leased.store(p.nowMs() - 10, .release);
            try std.testing.expectEqual(1, p.overdue());
            p.slots[1].idle -= 100;
            p.reap();
            try std.testing.expectEqual(1, db.count.*);
        }
    };
    var n: usize = 0;
    const P = Pool(F, 3);
    try std.testing.expectError(error.InvalidPoolSize, P.initElastic(std.testing.io, &n, .{ .max = 4 }));
    var p = try P.initElastic(std.testing.io, &n, .{ .max = 2, .idle_ms = 50, .lifetime_ms = 100000, .leak_ms = 5 });
    defer p.deinit();
    try p.withConnection(&p, F.nested);
    try std.testing.expectEqual(0, p.overdue());
    p.slots[0].born -= 100000;
    try p.withConnection({}, F.work);
    try std.testing.expectEqual(1, p.stats().reconnects);
}

test "elastic open preserves transient errors and propagates resource failures" {
    const Fake = struct {
        pub const PoolConfig = bool;
        pub fn open(oom: bool) !@This() {
            if (oom) return error.OutOfMemory;
            return error.ConnectionRefused;
        }
        pub fn healthy(_: @This()) bool {
            return true;
        }
        pub fn close(_: @This()) void {}
        fn never(_: @This(), _: void) !void {
            unreachable;
        }
    };
    for ([_]bool{ true, false }) |oom| {
        var pool = try Pool(Fake, 1).initElastic(std.testing.io, oom, .{ .min = 0, .max = 1 });
        defer pool.deinit();
        try std.testing.expectError(if (oom) error.OutOfMemory else error.ConnectionUnavailable, pool.withConnection({}, Fake.never));
        try std.testing.expectEqual(@as(anyerror, if (oom) error.OutOfMemory else error.ConnectionRefused), pool.lastOpenError().?);
        try std.testing.expectEqual(1, pool.stats().open_failures);
    }
}

test "manual lease retires a failed reset before reusing a slot" {
    const Fake = struct {
        pub const PoolConfig = *usize;
        count: *usize,
        pub fn open(count: *usize) !@This() {
            count.* += 1;
            return .{ .count = count };
        }
        pub fn close(_: @This()) void {}
        pub fn healthy(_: @This()) bool {
            return true;
        }
        pub fn resetSession(self: @This(), _: PoolConfig) !void {
            if (self.count.* == 1) return error.ResetFailed;
        }
    };
    var opens: usize = 0;
    var pool = try Pool(Fake, 1).init(&opens);
    defer pool.deinit();
    var first = try pool.acquire();
    try std.testing.expectError(error.PoolExhausted, pool.acquire());
    try std.testing.expectError(error.ResetFailed, first.finish());
    try std.testing.expectEqual(0, pool.stats().active);
    try std.testing.expectEqual(1, pool.stats().failures);
    var second = try pool.acquire();
    defer second.release();
    try std.testing.expectEqual(2, opens);
}

test "pool creation closes previously opened connections on every allocation failure" {
    const Fake = struct {
        allocator: std.mem.Allocator,
        data: *u8,
        pub fn open(a: std.mem.Allocator) !@This() {
            return .{ .allocator = a, .data = try a.create(u8) };
        }
        pub fn close(db: @This()) void {
            db.allocator.destroy(db.data);
        }
        fn run(a: std.mem.Allocator) !void {
            var pool = try Pool(@This(), 3).init(a);
            defer pool.deinit();
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Fake.run, .{});
}
