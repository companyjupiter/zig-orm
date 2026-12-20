const std = @import("std");
const orm = @import("orm");
fn Config(comptime Driver: type) type {
    return if (Driver == orm.Db) [:0]const u8 else Driver.PoolConfig;
}

fn Load(comptime Driver: type, comptime dialect_id: orm.Dialect, comptime mode: enum { callback, pipeline, single, point, single_point }, comptime inject: bool) type {
    return struct {
        const pipeline = mode == .pipeline;
        const Pool = orm.Pool(Driver, 4);
        const Worker = struct {
            pool: *Pool,
            times: []i64,
            phases: ?[]Phase,
            errors: usize = 0,
            injected: usize = 0,
            gate: *std.atomic.Value(bool),

            before_ns: u64 = 0,
            read_ns: u64 = 0,
            after_ns: u64 = 0,

            const Phase = struct {
                checkout: i64,
                read: i64,
                release: i64,
            };
            const Plan = struct {
                pub const dialect = dialect_id;
                pub const sql: [:0]const u8 = if (mode == .point or mode == .single_point) "SELECT value FROM public.orm_load WHERE id = $1" else if (dialect == .postgres) "SELECT $1::text" else "SELECT ?";
                pub const Args = @Tuple(&.{[]const u8});
                pub const Row = struct { value: []const u8 };
            };
            fn pooledRead(self: *Worker) !void {
                var result = try self.pool.fetchAll(std.heap.page_allocator, Plan, .{"stress"});
                defer result.deinit();
                if (result.rows.len != 1 or !std.mem.eql(u8, result.rows[0].value, "stress")) return error.WrongResult;
            }
            fn read(db: anytype, allocator: std.mem.Allocator) !void {
                var result = try db.fetchAll(allocator, Plan, .{"stress"});
                defer result.deinit();
                if (result.rows.len != 1 or !std.mem.eql(u8, result.rows[0].value, "stress")) return error.WrongResult;
            }
            const Timing = struct {
                io: std.Io,
                entered: std.Io.Timestamp = undefined,
                finished: std.Io.Timestamp = undefined,
            };
            fn timedRead(db: if (mode == .single or mode == .single_point) *Pool.SingleRead else Driver, timing: *Timing) !void {
                timing.entered = std.Io.Timestamp.now(timing.io, .awake);
                try read(db, std.heap.page_allocator);
                timing.finished = std.Io.Timestamp.now(timing.io, .awake);
            }

            fn interrupt(db: Driver, _: void) !void {
                return @import("server.zig").disconnect(db);
            }

            fn run(self: *Worker) void {
                const io = self.pool.io.?;
                while (!self.gate.load(.acquire)) std.Thread.yield() catch {};
                for (self.times, 0..) |*ns, i| {
                    const start = std.Io.Timestamp.now(io, .awake);
                    if (inject and i % 100 == 49) {
                        self.pool.withConnection({}, interrupt) catch |err| {
                            if (err == error.InterruptedWork) self.injected += 1 else self.errors += 1;
                        };
                        ns.* = @intCast(start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds());
                        continue;
                    }
                    var timing = Timing{ .io = io };
                    if (if (pipeline) self.pooledRead() else self.pool.withConnection(&timing, timedRead)) {
                        const end = std.Io.Timestamp.now(io, .awake);
                        ns.* = @intCast(start.durationTo(end).toNanoseconds());
                        if (pipeline) continue;
                        const phase = Phase{
                            .checkout = @intCast(start.durationTo(timing.entered).toNanoseconds()),
                            .read = @intCast(timing.entered.durationTo(timing.finished).toNanoseconds()),
                            .release = @intCast(timing.finished.durationTo(end).toNanoseconds()),
                        };
                        self.before_ns += @intCast(phase.checkout);
                        self.read_ns += @intCast(phase.read);
                        self.after_ns += @intCast(phase.release);
                        if (self.phases) |data| data[i] = phase;
                    } else |err| {
                        if (self.errors == 0) std.debug.print("first worker error: {s}\n", .{@errorName(err)});
                        self.errors += 1;
                        ns.* = @intCast(start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds());
                    }
                }
            }
        };
        fn measure(io: std.Io, config: Config(Driver), n: usize, iterations: usize, wait_ms: u32, profile: bool) !void {
            var pool = try Pool.initManaged(io, config, wait_ms);
            defer pool.deinit();
            const samples = try std.heap.page_allocator.alloc(i64, n * iterations);
            defer std.heap.page_allocator.free(samples);
            const phases = if (profile and !pipeline) try std.heap.page_allocator.alloc(Worker.Phase, samples.len) else null;
            defer if (phases) |data| std.heap.page_allocator.free(data);
            var gate = std.atomic.Value(bool).init(false);
            var workers: [64]Worker = undefined;
            var threads: [64]std.Thread = undefined;
            var started: usize = 0;
            const start = blk: {
                defer {
                    gate.store(true, .release);
                    for (threads[0..started]) |thread| thread.join();
                }
                for (0..n) |i| {
                    workers[i] = .{ .pool = &pool, .times = samples[i * iterations ..][0..iterations], .phases = if (phases) |data| data[i * iterations ..][0..iterations] else null, .gate = &gate };
                    threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&workers[i]});
                    started += 1;
                }
                break :blk std.Io.Timestamp.now(io, .awake);
            };
            const elapsed = start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds();
            std.mem.sort(i64, samples, {}, std.sort.asc(i64));
            const stats = pool.stats();
            var errors: usize = 0;
            var injected: usize = 0;
            var before: u64 = 0;
            var query: u64 = 0;
            var after: u64 = 0;
            for (workers[0..n]) |worker| {
                injected += worker.injected;
                errors += worker.errors;
                before += worker.before_ns;
                query += worker.read_ns;
                after += worker.after_ns;
            }
            if (!inject and !pipeline and errors == 0) std.debug.print("mean checkout/read/return ns={d}/{d}/{d}\n", .{ before / samples.len, query / samples.len, after / samples.len });
            std.debug.print("workers={d} ops={d} ops/s={d} errors={d} p50/p95/p99 ns={d}/{d}/{d}\n", .{ n, samples.len, @divTrunc(@as(i96, samples.len) * 1_000_000_000, elapsed), errors, samples[(samples.len * 50 - 1) / 100], samples[(samples.len * 95 - 1) / 100], samples[(samples.len * 99 - 1) / 100] });
            std.debug.print("max_ns={d} rejected={d} failures={d} reconnects={d}\n", .{ samples[samples.len - 1], stats.rejected, stats.failures, stats.reconnects });
            if (inject) {
                std.debug.print("injected disconnects={d}\n", .{injected});
                if (injected != n * (iterations / 100) or stats.reconnects != injected) return error.RecoveryMismatch;
                try pool.withConnection(std.heap.page_allocator, Worker.read);
            }
            if (errors != 0 or stats.acquired != samples.len or stats.active != 0 or stats.waiting != 0 or stats.failures != injected or stats.rejected != 0) return error.InvalidStats;
            if (phases) |data| {
                // Reuse the latency buffer only after reporting the end-to-end distribution.
                inline for (comptime std.meta.fieldNames(Worker.Phase)) |name| {
                    for (data, samples) |phase, *ns| ns.* = @field(phase, name);
                    std.mem.sort(i64, samples, {}, std.sort.asc(i64));
                    std.debug.print("{s} p99_ns={d}\n", .{ name, samples[(samples.len * 99 - 1) / 100] });
                }
            }
        }
    };
}
pub fn run(init: std.process.Init, comptime Driver: type, config: Config(Driver), comptime dialect: orm.Dialect) !void {
    const Test = Load(Driver, dialect, .callback, false);
    const iters = try std.fmt.parseInt(u32, init.environ_map.get("ORM_ITERATIONS") orelse "1000", 10);
    if (iters == 0 or iters > 1_000_000) return error.InvalidIterations;
    const single = init.environ_map.get("ORM_PG_SINGLE_READ") != null;
    const point = init.environ_map.get("ORM_PG_POINT") != null;
    if ((single or point) and (dialect != .postgres or init.environ_map.get("ORM_LOAD_WORKERS") == null or init.environ_map.get("ORM_PG_PIPELINE") != null)) return error.InvalidSingleRead;
    const wait_ms = try std.fmt.parseInt(u32, init.environ_map.get("ORM_WAIT_MS") orelse "10000", 10);
    if (dialect != .sqlite and init.environ_map.get("ORM_DISCONNECT_SWEEP") != null) {
        if (iters % 100 != 0 or init.environ_map.get("ORM_LOAD_WORKERS") != null or init.environ_map.get("ORM_PG_PIPELINE") != null) return error.InvalidDisconnectSweep;
        inline for (.{ false, true }) |inject| {
            std.debug.print("{s} disconnects={}\n", .{ @tagName(dialect), inject });
            for ([_]usize{ 1, 4, 16 }) |n| try Load(Driver, dialect, .callback, inject).measure(init.io, config, n, iters, wait_ms, false);
        }
        return;
    }
    if (init.environ_map.get("ORM_LOAD_WORKERS")) |raw| {
        const workers = try std.fmt.parseInt(usize, raw, 10);
        if (workers == 0 or workers > 64) return error.InvalidWorkers;
        if (dialect == .postgres and init.environ_map.get("ORM_PG_PIPELINE") != null) {
            std.debug.print("PostgreSQL pool.fetchAll\n", .{});
            try Load(Driver, dialect, .pipeline, false).measure(init.io, config, workers, iters, wait_ms, false);
        } else if (dialect == .postgres and point) {
            std.debug.print("PostgreSQL primary key lookup\n", .{});
            if (single) {
                std.debug.print("PostgreSQL withConnection SingleRead\n", .{});
                try Load(Driver, dialect, .single_point, false).measure(init.io, config, workers, iters, wait_ms, true);
            } else try Load(Driver, dialect, .point, false).measure(init.io, config, workers, iters, wait_ms, true);
        } else if (dialect == .postgres and single) {
            std.debug.print("PostgreSQL withConnection SingleRead\n", .{});
            try Load(Driver, dialect, .single, false).measure(init.io, config, workers, iters, wait_ms, true);
        } else try Test.measure(init.io, config, workers, iters, wait_ms, true);
    } else {
        for ([_]usize{ 1, 4, 16 }) |n| try Test.measure(init.io, config, n, iters, wait_ms, false);
    }
    if (dialect == .sqlite) return;
    const cycles = try std.fmt.parseInt(u32, init.environ_map.get("ORM_SOAK_CYCLES") orelse "1000", 10);
    if (cycles == 0) return error.InvalidIterations;
    const db = try Driver.open(config);
    defer db.close();
    var gpa: std.heap.DebugAllocator(.{ .enable_memory_limit = true, .stack_trace_frames = 0 }) = .init;
    defer if (gpa.deinit() != .ok) @panic("allocator leak");
    for (0..cycles) |_| {
        try Test.Worker.read(db, gpa.allocator());
        if (gpa.total_requested_bytes != 0) return error.ResultLeak;
    }
    std.debug.print("{s}: {d} cycles, no outstanding result allocations\n", .{ @tagName(dialect), cycles });
}
pub fn main(init: std.process.Init) !void {
    try run(init, orm.Db, ":memory:", .sqlite);
}
