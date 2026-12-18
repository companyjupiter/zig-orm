const std = @import("std");
const Dialect = @import("root.zig").Dialect;
const Observer = @This();

io: std.Io,
context: ?*anyopaque = null,
emit: ?*const fn (?*anyopaque, Event) void = null,
slow_ms: ?u32 = null,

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
        if (obs.emit) |emit| emit(obs.context, .{ .engine = timer.engine, .operation = timer.op, .failed = timer.failed, .start_ns = timer.start, .elapsed_ns = elapsed, .slow = slow });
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
