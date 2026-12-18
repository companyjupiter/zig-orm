const std = @import("std");
const orm = @import("orm");
const Pool = orm.Pool(orm.Db, 4);
const Worker = struct {
    pool: *Pool,
    times: []i64,
    errors: usize = 0,
    gate: *std.atomic.Value(bool),

    fn read(db: orm.Db, _: void) !void {
        const Plan = struct {
            pub const sql = "SELECT ?";
            pub const Args = @Tuple(&.{[]const u8});
            pub const Row = struct { value: []const u8 };
        };
        var result = try db.fetchAll(std.heap.page_allocator, Plan, .{"stress"});
        defer result.deinit();
        if (result.rows.len != 1 or !std.mem.eql(u8, result.rows[0].value, "stress")) return error.WrongResult;
    }
    fn run(self: *Worker) void {
        const io = self.pool.io.?;
        while (!self.gate.load(.acquire)) std.Thread.yield() catch {};
        for (self.times) |*ns| {
            const start = std.Io.Timestamp.now(io, .awake);
            self.pool.withConnection({}, read) catch {
                self.errors += 1;
            };
            ns.* = @intCast(start.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds());
        }
    }
};
fn measure(io: std.Io, n: usize, iterations: usize) !void {
    var pool = try Pool.initManaged(io, ":memory:", 10000);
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
    for (workers[0..n]) |worker| errors += worker.errors;
    std.debug.print("workers={d} ops={d} ops/s={d} errors={d} p50/p95/p99 ns={d}/{d}/{d}\n", .{ n, samples.len, @divTrunc(@as(i96, samples.len) * 1_000_000_000, elapsed), errors, samples[(samples.len * 50 - 1) / 100], samples[(samples.len * 95 - 1) / 100], samples[(samples.len * 99 - 1) / 100] });
    if (errors != 0 or stats.acquired != samples.len or stats.active != 0 or stats.waiting != 0 or stats.failures != 0 or stats.rejected != 0) return error.InvalidStats;
}
pub fn main(init: std.process.Init) !void {
    const iters = try std.fmt.parseInt(u32, init.environ_map.get("ORM_ITERATIONS") orelse "1000", 10);
    if (iters == 0 or iters > 1_000_000) return error.InvalidIterations;
    for ([_]usize{ 1, 4, 16 }) |n| try measure(init.io, n, iters);
}
