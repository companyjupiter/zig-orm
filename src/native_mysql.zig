//! Local MySQL/MariaDB prepared SELECT over Unix sockets.
const std = @import("std");
const Io = std.Io;
const Reader = Io.Reader;
const Writer = Io.Writer;
const Db = @This();
io: Io,
path: []const u8,
user: []const u8,
database: []const u8,

const Wire = struct {
    r: *Reader,
    w: *Writer,
    seq: u8 = 0,
    fn send(self: *Wire, body: []const u8) !void {
        if (body.len >= 0xffffff) return error.PacketTooLarge;
        try self.w.writeInt(u24, @intCast(body.len), .little);
        try self.w.writeByte(self.seq);
        self.seq +%= 1;
        try self.w.writeAll(body);
        try self.w.flush();
    }
    fn receive(self: *Wire) ![]const u8 {
        const n = try self.r.takeInt(u24, .little);
        if (n == 0 or n > self.r.buffer.len) return error.InvalidPacket;
        if (try self.r.takeByte() != self.seq) return error.InvalidSequence;
        self.seq +%= 1;
        const bytes = try self.r.take(n);
        if (bytes[0] == 0xff) return error.ServerError;
        return bytes;
    }
    fn fields(self: *Wire, count: usize) !void {
        if (count == 0) return;
        for (0..count) |_| _ = try self.receive();
        if (!eof(try self.receive())) return error.InvalidPacket;
    }
};
fn eof(p: []const u8) bool {
    return p.len == 5 and p[0] == 0xfe;
}
fn number(r: *Reader) !usize {
    return switch (try r.takeByte()) {
        0...250 => |n| n,
        252 => try r.takeInt(u16, .little),
        253 => try r.takeInt(u24, .little),
        else => error.InvalidPacket,
    };
}
fn base(comptime T: type) type {
    return if (@typeInfo(T) == .optional) @typeInfo(T).optional.child else T;
}
fn kind(comptime T: type) u8 {
    return switch (base(T)) {
        i64 => 8,
        bool => 1,
        f64 => 5,
        []const u8 => 253,
        else => @compileError("unsupported native MySQL type"),
    };
}
fn put(w: *Writer, value: anytype) !void {
    const T = @TypeOf(value);
    if (@typeInfo(T) == .optional) {
        if (value) |v| try put(w, v);
        return;
    }
    switch (T) {
        i64, f64 => try w.writeInt(u64, @bitCast(value), .little),
        bool => try w.writeByte(@intFromBool(value)),
        []const u8 => {
            if (value.len < 251) try w.writeByte(@intCast(value.len)) else {
                if (value.len > 65535) return error.ParameterTooLarge;
                try w.writeByte(252);
                try w.writeInt(u16, @intCast(value.len), .little);
            }
            try w.writeAll(value);
        },
        else => unreachable,
    }
}
fn validateField(bytes: []const u8, comptime T: type) !void {
    var r = Reader.fixed(bytes);
    for (0..6) |_| try r.discardAll(try number(&r));
    if (try number(&r) != 12) return error.InvalidPacket;
    try r.discardAll(6);
    const code = try r.takeByte();
    const flags = try r.takeInt(u16, .little);
    if (base(T) == []const u8) {
        if (code != 253 and code != 254 and code != 252 and code != 15) return error.ColumnType;
    } else if (code != kind(T) or (base(T) == i64 and flags & 32 != 0)) return error.ColumnType;
}
fn rowData(bytes: []const u8, comptime Row: type, remaining: *[]u8) !Row {
    var r = Reader.fixed(bytes);
    if (try r.takeByte() != 0) return error.InvalidPacket;
    const fields = comptime std.meta.fieldNames(Row);
    const bits = try r.take((fields.len + 9) / 8);
    var out: Row = undefined;
    inline for (fields, 0..) |name, i| {
        const T = @FieldType(Row, name);
        if (bits[(i + 2) / 8] & (@as(u8, 1) << ((i + 2) % 8)) != 0) {
            if (@typeInfo(T) != .optional) return error.UnexpectedNull;
            @field(out, name) = null;
        } else {
            @field(out, name) = switch (base(T)) {
                bool => switch (try r.takeByte()) {
                    0 => false,
                    1 => true,
                    else => return error.ColumnType,
                },
                i64, f64 => @as(base(T), @bitCast(try r.takeInt(u64, .little))),
                []const u8 => blk: {
                    const n = try number(&r);
                    if (n > remaining.len) return error.TextBufferTooSmall;
                    const dst = remaining.*[0..n];
                    @memcpy(dst, try r.take(n));
                    remaining.* = remaining.*[n..];
                    break :blk dst;
                },
                else => unreachable,
            };
        }
    }
    if (r.bufferedLen() != 0) return error.InvalidPacket;
    return out;
}

pub fn fetchAsync(self: Db, comptime P: type, args: P.Args, rows: []P.Row, text: []u8) !Io.Future(anyerror![]P.Row) {
    const Task = struct {
        fn run(db: Db, a: P.Args, out: []P.Row, buf: []u8) anyerror![]P.Row {
            return db.fetchInto(P, a, out, buf);
        }
    };
    return self.io.concurrent(Task.run, .{ self, args, rows, text });
}
pub fn fetchInto(self: Db, comptime P: type, args: P.Args, rows: []P.Row, text: []u8) ![]P.Row {
    if ((P.dialect != .mysql and P.dialect != .mariadb) or !comptime std.mem.startsWith(u8, P.sql, "SELECT ")) @compileError("expected MySQL SELECT");
    for ([_][]const u8{ self.user, self.database, self.path, P.sql }) |v| if (v.len == 0 or std.mem.findScalar(u8, v, 0) != null) return error.InvalidConfig;
    const addr = try Io.net.UnixAddress.init(self.path);
    const stream = try addr.connect(self.io);
    defer stream.close(self.io);
    var rb: [32768]u8 = undefined;
    var wb: [4096]u8 = undefined;
    var buf: [32768]u8 = undefined;
    var input = stream.reader(self.io, &rb);
    var output = stream.writer(self.io, &wb);
    var wire = Wire{ .r = &input.interface, .w = &output.interface };
    const hello = try wire.receive();
    if (hello[0] != 10) return error.UnsupportedProtocol;
    var m = Writer.fixed(&buf);
    try m.writeInt(u32, 0x00088209, .little);
    try m.writeInt(u32, rb.len, .little);
    try m.writeByte(45);
    try m.writeAll(&@as([23]u8, @splat(0)));
    try m.print("{s}\x00\x00{s}\x00{s}\x00", .{ self.user, self.database, if (std.mem.find(u8, hello, "caching_sha2_password") != null) @as([]const u8, "caching_sha2_password") else "mysql_native_password" });
    try wire.send(m.buffered());
    var auth = try wire.receive();
    if (auth[0] == 0xfe) {
        try wire.send("");
        auth = try wire.receive();
    }
    if (auth[0] != 0) return error.UnsupportedAuthentication;
    wire.seq = 0;
    m.end = 0;
    try m.writeByte(22);
    try m.writeAll(P.sql);
    try wire.send(m.buffered());
    const ok = try wire.receive();
    if (ok.len < 12 or ok[0] != 0) return error.InvalidPacket;
    const id = ok[1..5].*;
    const fields = comptime std.meta.fieldNames(P.Row);
    const names = comptime std.meta.fieldNames(P.Args);
    if (std.mem.readInt(u16, ok[5..7], .little) != fields.len or std.mem.readInt(u16, ok[7..9], .little) != names.len) return error.ColumnCount;
    try wire.fields(names.len);
    try wire.fields(fields.len);
    wire.seq = 0;
    m.end = 0;
    try m.writeByte(23);
    try m.writeAll(&id);
    try m.writeAll("\x00\x01\x00\x00\x00");
    if (names.len != 0) {
        var nulls: [(names.len + 7) / 8]u8 = @splat(0);
        inline for (names, 0..) |name, i| {
            if (@typeInfo(@FieldType(P.Args, name)) == .optional and @field(args, name) == null) nulls[i / 8] |= @as(u8, 1) << (i % 8);
        }
        try m.writeAll(&nulls);
        try m.writeByte(1);
        inline for (names) |name| try m.writeInt(u16, kind(@FieldType(P.Args, name)), .little);
        inline for (names) |name| try put(&m, @field(args, name));
    }
    try wire.send(m.buffered());
    var h = Reader.fixed(try wire.receive());
    if (try number(&h) != fields.len) return error.ColumnCount;
    inline for (fields) |name| try validateField(try wire.receive(), @FieldType(P.Row, name));
    if (!eof(try wire.receive())) return error.InvalidPacket;
    var count: usize = 0;
    var rest = text;
    while (true) {
        const packet = try wire.receive();
        if (eof(packet)) break;
        if (count == rows.len) return error.RowBufferTooSmall;
        rows[count] = try rowData(packet, P.Row, &rest);
        count += 1;
    }
    wire.seq = 0;
    try wire.send("\x01");
    return rows[0..count];
}
