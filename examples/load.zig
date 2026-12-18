const std = @import("std");
const orm = @import("orm");
fn Load(comptime Driver: type, comptime dialect_id: orm.Dialect) type {
    return struct {
        const Pool = orm.Pool(Driver, 4);
        const Worker = struct {
            pool: *Pool,
            times: []i64,
            errors: usize = 0,
            gate: *std.atomic.Value(bool),

            before_ns: u64 = 0,
            read_ns: u64 = 0,
            after_ns: u64 = 0,

            fn read(db: Driver, allocator: std.mem.Allocator) !void {
                const Plan = struct {
                    pub const dialect = dialect_id;
                    pub const sql: [:0]const u8 = if (dialect == .postgres) "SELECT $1::text" else "SELECT ?";
                    pub const Args = @Tuple(&.{[]const u8});
                    pub const Row = struct { value: []const u8 };
                };
                var result = try db.fetchAll(allocator, Plan, .{"stress"});
                defer result.deinit();
                if (result.rows.len != 1 or !std.mem.eql(u8, result.rows[0].value, "stress")) return error.WrongResult;
            }
            const Timing = struct {
                io: std.Io,
                entered: std.Io.Timestamp = undefined,
                finished: std.Io.Timestamp = undefined,
            };
            fn timedRead(db: Driver, timing: *Timing) !void {
                timing.entered = std.Io.Timestamp.now(timing.io, .awake);
                try read(db, std.heap.page_allocator);
                timing.finished = std.Io.Timestamp.now(timing.io, .awake);
            }

            fn run(self: *Worker) void {
                const io = self.pool.io.?;
                while (!self.gate.load(.acquire)) std.Thread.yield() catch {};
                for (self.times) |*ns| {
                    const start = std.Io.Timestamp.now(io, .awake);
                    var timing = Timing{ .io = io };
                    if (self.pool.withConnection(&timing, timedRead)) {
                        const end = std.Io.Timestamp.now(io, .awake);
                        ns.* = @intCast(start.durationTo(end).toNanoseconds());
                        self.before_ns += @intCast(start.durationTo(timing.entered).toNanoseconds());
                        self.read_ns += @intCast(timing.entered.durationTo(timing.finished).toNanoseconds());
                        self.after_ns += @intCast(timing.finished.durationTo(end).toNanoseconds());
                    } else |err| {
                        if (self.errors == 0) std.debug.print("first worker error: {s}\n", .{@errorName(err)});
                        self.errors += 1;
                        ns.* = @intCast(start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds());
                    }
                }
            }
        };
        fn measure(io: std.Io, config: anytype, n: usize, iterations: usize, wait_ms: u32) !void {
            var pool = try Pool.initManaged(io, config, wait_ms);
            defer pool.deinit();
            const samples = try std.heap.page_allocator.alloc(i64, n * iterations);
            defer std.heap.page_allocator.free(samples);
            var gate = std.atomic.Value(bool).init(false);
            var workers: [16]Worker = undefined;
            var threads: [16]std.Thread = undefined;
            var started: usize = 0;
            const start = blk: {
                defer {
                    gate.store(true, .release);
                    for (threads[0..started]) |thread| thread.join();
                }
                for (0..n) |i| {
                    workers[i] = .{ .pool = &pool, .times = samples[i * iterations ..][0..iterations], .gate = &gate };
                    threads[i] = try std.Thread.spawn(.{}, Worker.run, .{&workers[i]});
                    started += 1;
                }
                break :blk std.Io.Timestamp.now(io, .awake);
            };
            const elapsed = start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds();
            std.mem.sort(i64, samples, {}, std.sort.asc(i64));
            const stats = pool.stats();
            var errors: usize = 0;
            var before: u64 = 0;
            var query: u64 = 0;
            var after: u64 = 0;
            for (workers[0..n]) |worker| {
                errors += worker.errors;
                before += worker.before_ns;
                query += worker.read_ns;
                after += worker.after_ns;
            }
            if (errors == 0) std.debug.print("mean checkout/read/return ns={d}/{d}/{d}\n", .{ before / samples.len, query / samples.len, after / samples.len });
            std.debug.print("workers={d} ops={d} ops/s={d} errors={d} p50/p95/p99 ns={d}/{d}/{d}\n", .{ n, samples.len, @divTrunc(@as(i96, samples.len) * 1_000_000_000, elapsed), errors, samples[(samples.len * 50 - 1) / 100], samples[(samples.len * 95 - 1) / 100], samples[(samples.len * 99 - 1) / 100] });
            std.debug.print("max_ns={d} rejected={d} failures={d} reconnects={d}\n", .{ samples[samples.len - 1], stats.rejected, stats.failures, stats.reconnects });
            if (errors != 0 or stats.acquired != samples.len or stats.active != 0 or stats.waiting != 0 or stats.failures != 0 or stats.rejected != 0) return error.InvalidStats;
        }
    };
}
pub fn run(init: std.process.Init, comptime Driver: type, config: anytype, comptime dialect: orm.Dialect) !void {
    const Test = Load(Driver, dialect);
    const iters = try std.fmt.parseInt(u32, init.environ_map.get("ORM_ITERATIONS") orelse "1000", 10);
    if (iters == 0 or iters > 1_000_000) return error.InvalidIterations;
    const wait_ms = try std.fmt.parseInt(u32, init.environ_map.get("ORM_WAIT_MS") orelse "10000", 10);
    for ([_]usize{ 1, 4, 16 }) |n| try Test.measure(init.io, config, n, iters, wait_ms);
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
