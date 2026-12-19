const std = @import("std");
const Dialect = @import("root.zig").Dialect;
const Observer = @This();

io: std.Io,
context: ?*anyopaque = null,
emit: ?*const fn (?*anyopaque, Event) void = null,
slow_ms: ?u32 = null,
metrics: ?*Prometheus = null,
on_slow: ?*const fn (?*anyopaque, Event) void = null,

pub const Operation = enum { SELECT, INSERT, UPDATE, DELETE, OTHER };
pub const Event = struct {
    engine: Dialect,
    operation: Operation,
    start_ns: i96,
    elapsed_ns: i96,
    failed: bool,
    slow: bool,

    /// A standalone OTLP/HTTP JSON request. Caller owns the bytes.
    pub fn otlp(self: Event, io: std.Io, a: std.mem.Allocator) ![]u8 {
        var trace: [16]u8 = undefined;
        var span: [8]u8 = undefined;
        io.random(&trace);
        io.random(&span);
        const tid = std.fmt.bytesToHex(trace, .lower);
        const sid = std.fmt.bytesToHex(span, .lower);
        var start: [32]u8 = undefined;
        var end: [32]u8 = undefined;
        const engine = if (self.engine == .postgres) "postgresql" else @tagName(self.engine);
        const record = .{
            .traceId = @as([]const u8, &tid),
            .spanId = @as([]const u8, &sid),
            .name = @tagName(self.operation),
            .kind = @as(u8, 3),
            .startTimeUnixNano = try std.fmt.bufPrint(&start, "{d}", .{self.start_ns}),
            .endTimeUnixNano = try std.fmt.bufPrint(&end, "{d}", .{self.start_ns + self.elapsed_ns}),
            .attributes = .{ .{ .key = "db.system.name", .value = .{ .stringValue = engine } }, .{ .key = "db.operation.name", .value = .{ .stringValue = @tagName(self.operation) } } },
            .status = .{ .code = if (self.failed) @as(u8, 2) else @as(u8, 0) },
        };
        const scope = .{ .scope = .{ .name = "zig-orm" }, .spans = .{record} };
        return std.json.Stringify.valueAlloc(a, .{ .resourceSpans = .{.{ .scopeSpans = .{scope} }} }, .{});
    }
};

pub const Timer = struct {
    observer: *const Observer,
    instant: std.Io.Timestamp,
    start: i96,
    engine: Dialect,
    op: Operation,
    failed: bool = false,

    pub fn finish(self: ?Timer) void {
        const timer = self orelse return;
        const obs = timer.observer;
        const elapsed = timer.instant.durationTo(std.Io.Timestamp.now(obs.io, .awake)).toNanoseconds();
        const slow = if (obs.slow_ms) |ms| elapsed >= @as(i96, ms) * 1_000_000 else false;
        if (slow) std.log.warn("slow database operation {s} {s} {d} us", .{ @tagName(timer.engine), @tagName(timer.op), @divTrunc(elapsed, 1000) });
        const event: Event = .{ .engine = timer.engine, .operation = timer.op, .failed = timer.failed, .start_ns = timer.start, .elapsed_ns = elapsed, .slow = slow };
        if (obs.metrics) |m| m.record(event);
        if (slow) if (obs.on_slow) |cb| cb(obs.context, event);
        if (obs.emit) |emit| emit(obs.context, event);
    }
};

pub fn begin(observer: ?*const Observer, comptime d: Dialect, comptime sql: []const u8) ?Timer {
    const o = observer orelse return null;
    const op = comptime blk: {
        for (std.meta.tags(Operation)) |tag| if (std.mem.startsWith(u8, sql, @tagName(tag) ++ " ")) break :blk tag;
        break :blk Operation.OTHER;
    };
    return .{ .observer = o, .instant = std.Io.Timestamp.now(o.io, .awake), .start = std.Io.Timestamp.now(o.io, .real).toNanoseconds(), .engine = d, .op = op };
}
/// Bounded labels. Counters can be sampled concurrently with query execution.
pub const Prometheus = struct {
    const Counter = std.atomic.Value(usize);
    const Cell = struct {
        calls: Counter = .init(0),
        errors: Counter = .init(0),
        slow: Counter = .init(0),
        micros: Counter = .init(0),
    };
    cells: [std.meta.tags(Dialect).len][std.meta.tags(Operation).len]Cell = @splat(@splat(.{})),

    pub fn record(self: *Prometheus, event: Event) void {
        const cell = &self.cells[@backingInt(event.engine)][@backingInt(event.operation)];
        _ = cell.calls.fetchAdd(1, .monotonic);
        if (event.failed) _ = cell.errors.fetchAdd(1, .monotonic);
        if (event.slow) _ = cell.slow.fetchAdd(1, .monotonic);
        _ = cell.micros.fetchAdd(std.math.lossyCast(usize, @divTrunc(event.elapsed_ns, 1000)), .monotonic);
    }

    pub fn write(self: *const Prometheus, writer: *std.Io.Writer) !void {
        inline for (.{ "calls", "errors", "slow", "micros" }, .{ "queries_total", "query_errors_total", "slow_queries_total", "query_duration_seconds_total" }) |field, name| {
            try writer.writeAll("# TYPE zig_orm_" ++ name ++ " counter\n");
            for (std.meta.tags(Dialect), 0..) |engine, i| {
                for (std.meta.tags(Operation), 0..) |op, j| {
                    const cell = &self.cells[i][j];
                    if (cell.calls.load(.monotonic) == 0) continue;
                    const n = @field(cell, field).load(.monotonic);
                    try writer.print("zig_orm_" ++ name ++ "{{engine=\"{s}\",operation=\"{s}\"}} ", .{ @tagName(engine), @tagName(op) });
                    if (comptime std.mem.eql(u8, field, "micros")) {
                        try writer.print("{d}.{d:0>6}\n", .{ n / 1000000, n % 1000000 });
                    } else try writer.print("{d}\n", .{n});
                }
            }
        }
    }
    pub fn writePool(pool: anytype, writer: *std.Io.Writer) !void {
        const stats = pool.stats();
        inline for (comptime std.meta.fieldNames(@TypeOf(stats))) |name| {
            const gauge = comptime std.mem.eql(u8, name, "active") or std.mem.eql(u8, name, "waiting");
            const metric = "zig_orm_pool_" ++ name ++ (if (gauge) "" else "_total");
            try writer.print("# TYPE " ++ metric ++ (if (gauge) " gauge" else " counter") ++ "\n" ++ metric ++ " {d}\n", .{@field(stats, name)});
        }
        try writer.print("# TYPE zig_orm_pool_overdue gauge\nzig_orm_pool_overdue {d}\n", .{pool.overdue()});
    }
};

test "Prometheus durations, errors and slow events" {
    var m: Prometheus = .{};
    m.record(.{ .engine = .postgres, .operation = .SELECT, .elapsed_ns = 2345678000, .failed = true, .slow = true, .start_ns = 0 });
    var bytes: [2048]u8 = undefined;
    var w: std.Io.Writer = .fixed(&bytes);
    try m.write(&w);
    for ([_][]const u8{ "query_duration_seconds_total{engine=\"postgres\",operation=\"SELECT\"} 2.345678\n", "slow_queries_total{engine=\"postgres\",operation=\"SELECT\"} 1\n", "query_errors_total{engine=\"postgres\",operation=\"SELECT\"} 1\n" }) |needle| try std.testing.expect(std.mem.find(u8, w.buffered(), needle) != null);
    const Fake = struct {
        pub fn stats(_: @This()) struct { active: usize, acquired: usize } {
            return .{ .active = 1, .acquired = 4 };
        }
        pub fn overdue(_: @This()) usize {
            return 1;
        }
    };
    try Prometheus.writePool(Fake{}, &w);
    try std.testing.expect(std.mem.find(u8, w.buffered(), "zig_orm_pool_acquired_total 4\n") != null);
}
