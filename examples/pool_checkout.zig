//! Pool-only control. No SQL, result allocations, network or session reset.
const std = @import("std");
const Fake = struct {
    pub fn open(_: void) !Fake {
        return .{};
    }
    pub fn close(_: Fake) void {}
    fn noop(_: Fake, _: void) !void {}
};
const Pool = @import("pool").Pool(Fake, 4);
const Worker = struct {
    pool: *Pool,
    samples: []i64,
    start: *std.atomic.Value(bool),

    fn run(self: Worker) void {
        const io = self.pool.io.?;
        while (!self.start.load(.acquire)) std.Thread.yield() catch {};
        for (self.samples) |*ns| {
            const before = std.Io.Timestamp.now(io, .awake);
            self.pool.withConnection({}, Fake.noop) catch @panic("unexpected checkout failure");
            ns.* = @intCast(before.durationTo(std.Io.Timestamp.now(io, .awake)).toNanoseconds());
        }
    }
};

pub fn main(init: std.process.Init) !void {
    const iterations = 100_000;
    var pool = try Pool.initManaged(init.io, {}, 10_000);
    defer pool.deinit();
    var threads: [4]std.Thread = undefined;
    const samples = try std.heap.page_allocator.alloc(i64, threads.len * iterations);
    defer std.heap.page_allocator.free(samples);
    var start = std.atomic.Value(bool).init(false);
    var count: usize = 0;
    {
        defer {
            start.store(true, .release);
            for (threads[0..count]) |thread| thread.join();
        }
        for (&threads, 0..) |*thread, i| {
            const worker = Worker{ .pool = &pool, .samples = samples[i * iterations ..][0..iterations], .start = &start };
            thread.* = try std.Thread.spawn(.{}, Worker.run, .{worker});
            count += 1;
        }
    }
    const stats = pool.stats();
    if (stats.acquired != samples.len or stats.waiting != 0 or stats.active != 0 or stats.rejected != 0) return error.InvalidStats;
    std.mem.sort(i64, samples, {}, std.sort.asc(i64));
    std.debug.print("p99_ns={d}\n", .{samples[samples.len * 99 / 100 - 1]});
}
