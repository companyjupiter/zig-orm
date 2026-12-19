// Local AWS Emulator fixture only. See docs/cloud.md.
const std = @import("std");
const orm = @import("orm");
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 3) return error.ExpectedEngineAndPort;
    const port = try std.fmt.parseInt(u16, args[2], 10);
    if (std.mem.eql(u8, args[1], "postgresql")) {
        var buf: [256]u8 = undefined;
        const db = try orm.Postgres.open(try std.fmt.bufPrintSentinel(&buf, "host=127.0.0.1 port={d} dbname=ormdb user=ormadmin password=OrmLocalPass432 connect_timeout=3", .{port}, 0));
        defer db.close();
        if (!db.healthy()) return error.ProbeFailed;
        try probe(db, .postgres, init.environ_map.contains("ORM_SERVER_PREPARED"));
    } else if (std.mem.eql(u8, args[1], "mysql")) {
        const db = try orm.MySql.open(.{ .host = "127.0.0.1", .port = port, .user = "ormadmin", .password = "OrmLocalPass432", .database = "ormdb" });
        defer db.close();
        try db.pingSql();
        try probe(db, .mysql, init.environ_map.contains("ORM_SERVER_PREPARED"));
    } else return error.InvalidEngine;
}
fn read(input: anytype, comptime engine: orm.Dialect) !void {
    var db = input;
    var diag: orm.Diagnostic = .{};
    db.diagnostic = &diag;
    errdefer std.debug.print("{s}\n", .{diag.message()});
    const P = struct {
        pub const dialect = engine;
        pub const sql: [:0]const u8 = "SELECT 1";
        pub const Args = @Tuple(&.{});
        pub const Row = struct { result: i64 };
    };
    var cur = try db.query(P, .{});
    defer cur.close();
    const row = try cur.next() orelse return error.MissingRow;
    if (row.result != 1 or try cur.next() != null) return error.InvalidResult;
}

fn probe(db: anytype, comptime d: orm.Dialect, strict: bool) !void {
    if (strict) return read(db, d);
    const P = struct {
        pub const dialect = d;
        pub const sql = if (d == .postgres) "SELECT $1, $2" else "SELECT ?, ?";
        pub const Args = @Tuple(&.{ i64, []const u8 });
        pub const Row = struct { id: i64, name: []const u8 };
    };
    const plan = orm.AwsEmulator.prepare(db, P);
    var rows: [1]P.Row = undefined;
    var text: [64]u8 = undefined;
    for ([_]i64{ 42, -7 }) |id| {
        const name = "O'Brien; 한글";
        const result = try plan.fetchInto(.{ id, name }, &rows, &text);
        if (result.len != 1 or result[0].id != id or !std.mem.eql(u8, name, result[0].name)) return error.InvalidResult;
    }
}
