//! Run against the disposable TLS fixture created by check-remote.sh.
const std = @import("std");
const orm = @import("orm");
const Items = orm.Model("native_items", struct { id: i64, name: []const u8 });

fn measure(comptime dialect: orm.Dialect, cfg: orm.Native.Config) !void {
    const Find = Items.select(dialect, &.{ .id, .name }, .id);
    const db = try orm.Native.Client(dialect).open(cfg);
    defer db.close();

    var rows: [1]Find.Row = undefined;
    var text: [128]u8 = undefined;
    const warmup = 100;
    var samples: [2000]i64 = undefined;
    for (0..warmup + samples.len) |i| {
        const start = std.Io.Timestamp.now(cfg.io, .awake);
        const result = try db.fetchInto(Find, .{42}, &rows, &text);
        const elapsed = start.durationTo(std.Io.Timestamp.now(cfg.io, .awake)).toNanoseconds();
        if (result.len != 1 or result[0].id != 42 or !std.mem.eql(u8, result[0].name, "hello"))
            return error.UnexpectedRow;
        if (i >= warmup) samples[i - warmup] = @intCast(elapsed);
    }
    std.mem.sort(i64, &samples, {}, std.sort.asc(i64));
    std.debug.print("{s} p50_ns={d} p99_ns={d}\n", .{ @tagName(dialect), samples[999], samples[1979] });
}

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    const engine = env.get("ORM_ENGINE") orelse return error.MissingEngine;
    const cfg: orm.Native.Config = .{
        .io = init.io,
        .allocator = init.gpa,
        .query_timeout_ms = try std.fmt.parseInt(u32, env.get("ORM_QUERY_TIMEOUT_MS") orelse "0", 10),
        .host = "localhost",
        .address = "127.0.0.1",
        .port = try std.fmt.parseInt(u16, env.get("ORM_PORT") orelse return error.MissingPort, 10),
        .user = "fixture",
        .database = "fixture",
        .password = env.get("ORM_PASSWORD") orelse return error.MissingPassword,
        .ca_file = env.get("ORM_CA") orelse return error.MissingCa,
    };
    inline for (.{ orm.Dialect.postgres, orm.Dialect.mysql, orm.Dialect.mariadb }) |dialect| {
        if (std.mem.eql(u8, engine, @tagName(dialect))) return measure(dialect, cfg);
    }
    return error.UnknownEngine;
}
