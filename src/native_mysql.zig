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
        if (n == 0 or n > 32768 or n > self.r.buffer.len) return error.InvalidPacket;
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
        254 => std.math.cast(usize, try r.takeInt(u64, .little)) orelse return error.Overflow,
        else => error.InvalidPacket,
    };
}
const common = @import("native_common.zig");
const scalar = @import("types.zig").scalar;
fn kind(comptime T: type) u8 {
    return switch (scalar(T)) {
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
        else => @compileError("unsupported native MySQL type"),
    }
}
fn validateField(bytes: []const u8, comptime T: type) !void {
    var r = Reader.fixed(bytes);
    for (0..6) |_| try r.discardAll(try number(&r));
    if (try number(&r) != 12) return error.InvalidPacket;
    try r.discardAll(6);
    const code = try r.takeByte();
    const flags = try r.takeInt(u16, .little);
    if (scalar(T) == []const u8) {
        // MariaDB can label a text expression involving a user variable
        // as LONG_BLOB. All blob/string variants use length-coded bytes.
        if (code != 15 and (code < 249 or code > 254)) return error.ColumnType;
    } else if (code != kind(T) or (scalar(T) == i64 and flags & 32 != 0)) return error.ColumnType;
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
            @field(out, name) = switch (scalar(T)) {
                bool => switch (try r.takeByte()) {
                    0 => false,
                    1 => true,
                    else => return error.ColumnType,
                },
                i64, f64 => @as(scalar(T), @bitCast(try r.takeInt(u64, .little))),
                []const u8 => blk: {
                    const n = try number(&r);
                    if (n > remaining.len) return error.TextBufferTooSmall;
                    const dst = remaining.*[0..n];
                    @memcpy(dst, try r.take(n));
                    remaining.* = remaining.*[n..];
                    break :blk dst;
                },
                else => @compileError("unsupported native MySQL type"),
            };
        }
    }
    if (r.bufferedLen() != 0) return error.InvalidPacket;
    return out;
}

pub fn fetchAsync(self: Db, comptime P: type, args: P.Args, rows: []P.Row, text: []u8) !Io.Future(anyerror![]P.Row) {
    return common.fetchAsync(self.io, self, P, args, rows, text);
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
    const result = try select(wire.r, wire.w, P, args, rows, text, false);
    wire.seq = 0;
    try wire.send("\x01");
    return result;
}
pub fn select(r: *Reader, w: *Writer, comptime P: type, args: P.Args, rows: []P.Row, text: []u8, tx: bool) ![]P.Row {
    return read(r, w, P, args, rows, text, tx, null);
}

pub fn selectCached(p: *Link, comptime P: type, args: P.Args, rows: []P.Row, text: []u8) ![]P.Row {
    return read(&p.tls.reader, &p.tls.writer, P, args, rows, text, p.in_transaction, &p.read_statement);
}

fn read(r: *Reader, w: *Writer, comptime P: type, args: P.Args, rows: []P.Row, text: []u8, tx: bool, cache: ?*?Link.ReadStatement) ![]P.Row {
    if ((P.dialect != .mysql and P.dialect != .mariadb) or !comptime std.mem.startsWith(u8, P.sql, "SELECT ")) @compileError("expected MySQL SELECT");
    var wire = Wire{ .r = r, .w = w };
    const fields = comptime std.meta.fieldNames(P.Row);
    const id = try execute(&wire, P, args, fields.len, cache);
    var h = Reader.fixed(try wire.receive());
    if (try number(&h) != fields.len) return error.ColumnCount;
    inline for (fields) |name| try validateField(try wire.receive(), @FieldType(P.Row, name));
    if (!eof(try wire.receive())) return error.InvalidPacket;
    var count: usize = 0;
    var rest = text;
    while (true) {
        const packet = try wire.receive();
        if (eof(packet)) {
            try status(std.mem.readInt(u16, packet[3..5], .little), tx);
            break;
        }
        if (count == rows.len) return error.RowBufferTooSmall;
        rows[count] = try rowData(packet, P.Row, &rest);
        count += 1;
    }
    if (cache == null) try closeStatement(&wire, id);
    return rows[0..count];
}

const Link = @import("native_transport.zig");
pub fn login(p: *Link, c: Link.Config) !void {
    const auth = @import("native_auth.zig");
    var wire = Wire{ .r = &p.raw_r.interface, .w = &p.raw_w.interface };
    var hello = Reader.fixed(try wire.receive());
    if (try hello.takeByte() != 10) return error.UnsupportedProtocol;
    _ = try hello.takeSentinel(0);
    try hello.discardAll(4);
    var salt: [20]u8 = undefined;
    try hello.readSliceAll(salt[0..8]);
    try hello.discardAll(1);
    const low = try hello.takeInt(u16, .little);
    if (low & 0x800 == 0) return error.TlsRequired;
    try hello.discardAll(3);
    const high = try hello.takeInt(u16, .little);
    if (high & 8 == 0) return error.UnsupportedAuthentication;
    if (try hello.takeByte() != 21) return error.InvalidChallenge;
    try hello.discardAll(10);
    try hello.readSliceAll(salt[8..]);
    try hello.discardAll(1);
    const advertised = try hello.takeSentinel(0);
    const direct = c.iam != null and std.mem.eql(u8, advertised, "mysql_clear_password");
    // Keep a static name across the TLS upgrade, which reuses the input buffer.
    const plugin: []const u8 = blk: {
        if (direct) break :blk "mysql_clear_password";
        inline for (.{ "caching_sha2_password", "mysql_native_password" }) |name| {
            if (std.mem.eql(u8, advertised, name)) break :blk name;
        }
        return error.UnsupportedAuthentication;
    };
    const extended = direct and high & 32 != 0;
    if (direct and !extended and c.password.len >= 255) return error.UnsupportedAuthentication;
    var buf: [66560]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    var m = Writer.fixed(&buf);
    try m.writeInt(u32, if (extended) 0x00288a09 else 0x00088a09, .little);
    try m.writeInt(u32, 32768, .little);
    try m.writeByte(45);
    try m.writeAll(&@as([23]u8, @splat(0)));
    try wire.send(m.buffered());
    try p.upgrade(c);
    wire.r = &p.tls.reader;
    wire.w = &p.tls.writer;
    var proof: [32]u8 = undefined;
    defer std.crypto.secureZero(u8, &proof);
    try m.writeAll(c.user);
    try m.writeByte(0);
    if (direct) {
        const n = c.password.len + 1;
        if (extended and n >= 251) {
            if (n <= 65535) {
                try m.writeByte(252);
                try m.writeInt(u16, @intCast(n), .little);
            } else {
                try m.writeByte(253);
                try m.writeInt(u24, @intCast(n), .little);
            }
        } else try m.writeByte(@intCast(n));
        try m.writeAll(c.password);
        try m.writeByte(0);
    } else {
        const value = try auth.mysql(&proof, plugin, c.password, &salt);
        try m.writeByte(@intCast(value.len));
        try m.writeAll(value);
    }
    try m.print("{s}\x00{s}\x00", .{ c.database, plugin });
    try wire.send(m.buffered());
    var answer = try wire.receive();
    var caching = std.mem.eql(u8, plugin, "caching_sha2_password");
    if (answer[0] == 0xfe) {
        var switch_msg = Reader.fixed(answer[1..]);
        const name = try switch_msg.takeSentinel(0);
        caching = std.mem.eql(u8, name, "caching_sha2_password");
        if (c.iam != null and std.mem.eql(u8, name, "mysql_clear_password")) {
            m.end = 0;
            try m.writeAll(c.password);
            try m.writeByte(0);
            try wire.send(m.buffered());
        } else try wire.send(try auth.mysql(&proof, name, c.password, try switch_msg.take(20)));
        answer = try wire.receive();
    }
    if (caching and answer.len == 2 and answer[0] == 1) {
        switch (answer[1]) {
            3 => {},
            4 => {
                m.end = 0;
                try m.writeAll(c.password);
                try m.writeByte(0);
                try wire.send(m.buffered());
            },
            else => return error.UnsupportedAuthentication,
        }
        answer = try wire.receive();
    }
    if (answer[0] != 0) return error.AuthenticationFailed;
}

fn closeStatement(wire: *Wire, id: [4]u8) !void {
    wire.seq = 0;
    try wire.send(&([_]u8{25} ++ id));
}

fn prepare(wire: *Wire, comptime P: type, comptime columns: usize, cache: ?*?Link.ReadStatement) ![4]u8 {
    const sql: []const u8 = comptime P.sql;
    const params = comptime std.meta.fieldNames(P.Args).len;
    if (cache) |slot| {
        if (slot.*) |old| {
            if (std.mem.eql(u8, old.sql, sql)) {
                if (old.params != params or old.columns != columns) return error.ColumnCount;
                return old.id;
            }
            try closeStatement(wire, old.id);
            slot.* = null;
        }
    }
    // SQL is static. Avoid a second 32 KiB scratch buffer on cache misses.
    if (comptime P.sql.len >= 32768) return error.WriteFailed;
    wire.seq = 0;
    try wire.send("\x16" ++ P.sql);
    const ok = try wire.receive();
    if (ok.len < 12 or ok[0] != 0) return error.InvalidPacket;
    const id = ok[1..5].*;

    if (std.mem.readInt(u16, ok[5..7], .little) != columns or std.mem.readInt(u16, ok[7..9], .little) != params) return error.ColumnCount;
    try wire.fields(params);
    try wire.fields(columns);
    if (cache) |slot| slot.* = .{ .id = id, .sql = sql, .params = params, .columns = columns };
    return id;
}

fn execute(wire: *Wire, comptime P: type, args: P.Args, comptime columns: usize, cache: ?*?Link.ReadStatement) ![4]u8 {
    const id = try prepare(wire, P, columns, cache);
    const names = comptime std.meta.fieldNames(P.Args);
    var buf: [32768]u8 = undefined;
    var m = Writer.fixed(&buf);
    wire.seq = 0;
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

    return id;
}
fn status(flags: u16, tx: bool) !void {
    if ((flags & 1 != 0) != tx or flags & 8 != 0) return error.InvalidTransactionState;
}
fn okPacket(response: []const u8, tx: bool) !usize {
    var r = Reader.fixed(response);
    if (try r.takeByte() != 0) return error.InvalidPacket;
    const count = try number(&r);
    _ = try number(&r);
    try status(try r.takeInt(u16, .little), tx);
    return count;
}
pub fn run(p: *Link, comptime P: type, args: P.Args) !usize {
    var wire = Wire{ .r = &p.tls.reader, .w = &p.tls.writer };
    const id = try execute(&wire, P, args, 0, null);
    const count = try okPacket(try wire.receive(), p.in_transaction);
    try closeStatement(&wire, id);
    return count;
}
fn simple(p: *Link, body: []const u8, tx: bool) !void {
    var wire = Wire{ .r = &p.tls.reader, .w = &p.tls.writer };
    try wire.send(body);
    _ = try okPacket(try wire.receive(), tx);
}
pub fn control(p: *Link, comptime sql: []const u8, tx: bool) !void {
    try simple(p, "\x03" ++ sql, tx);
}
pub fn ping(p: *Link) !void {
    try simple(p, "\x0e", false);
}
pub fn reset(p: *Link, c: Link.Config) !void {
    // COM_RESET_CONNECTION deallocates every server-side statement.
    p.read_statement = null;
    try simple(p, "\x1f", false);
    var buf: [256]u8 = undefined;
    try simple(p, try std.fmt.bufPrint(&buf, "\x02{s}", .{c.database}), false);
    try control(p, "SET NAMES utf8mb4", false);
}

test "MariaDB length-coded text accepts blob family but rejects numeric metadata" {
    var metadata: [19]u8 = @splat(0);
    metadata[6] = 12;
    for (249..255) |code| {
        metadata[13] = @intCast(code);
        try validateField(&metadata, []const u8);
    }
    metadata[13] = 8;
    try std.testing.expectError(error.ColumnType, validateField(&metadata, []const u8));
}

test "cached SELECT validates arity before using a server handle" {
    const Plan = struct {
        pub const sql = "SELECT ?";
        pub const Args = @Tuple(&.{i64});
    };
    var input = Reader.fixed("");
    var output = Writer.fixed(&.{});
    var wire = Wire{ .r = &input, .w = &output };
    var slot: ?Link.ReadStatement = .{ .sql = Plan.sql, .id = .{ 1, 2, 3, 4 }, .params = 1, .columns = 1 };
    try std.testing.expectEqual(slot.?.id, try prepare(&wire, Plan, 1, &slot));
    try std.testing.expectError(error.ColumnCount, prepare(&wire, Plan, 2, &slot));
    slot.?.params = 2;
    try std.testing.expectError(error.ColumnCount, prepare(&wire, Plan, 1, &slot));
}
