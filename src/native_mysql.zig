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
/// Set the session time zone to UTC. Timestamp fields require it.
utc: bool = false,

/// Longer payloads would continue in another packet.
const packet_limit = 0xffffff - 1;
const Wire = struct {
    r: *Reader,
    w: *Writer,
    seq: u8 = 0,
    session: ?*common.Session = null,
    fn begin(self: *Wire, len: usize) !void {
        if (len > packet_limit) return error.PacketTooLarge;
        try self.w.writeInt(u24, @intCast(len), .little);
        try self.w.writeByte(self.seq);
        self.seq +%= 1;
    }
    fn send(self: *Wire, body: []const u8) !void {
        try self.begin(body.len);
        try self.w.writeAll(body);
        try self.w.flush();
    }
    /// Payload length of the next packet. An empty packet is never valid here.
    fn header(self: *Wire) !usize {
        const n = try self.r.takeInt(u24, .little);
        if (n == 0) return error.InvalidPacket;
        if (try self.r.takeByte() != self.seq) return error.InvalidSequence;
        self.seq +%= 1;
        return n;
    }
    fn receive(self: *Wire) ![]const u8 {
        const n = try self.header();
        if (n > common.inPlace(self.r)) return error.InvalidPacket;
        if (try self.r.peekByte() == 0xff) return self.rejection(n);
        return self.r.take(n);
    }
    /// Consume an ERR packet, which always ends the response. Login has no session.
    fn rejection(self: *Wire, n: usize) anyerror {
        const s = self.session orelse return error.ServerError;
        const kept = @min(n, 4096, self.r.buffer.len);
        const body = try self.r.take(kept);
        if (body.len < 3) return error.InvalidPacket;
        const code = std.mem.readInt(u16, body[1..3], .little);
        // A marker and five SQLSTATE bytes precede the message.
        const text = if (body.len >= 9 and body[3] == '#') body[9..] else body[3..];
        @import("diagnostic.zig").record(s.diagnostic, .{ .mysql = code }, text);
        try self.r.discardAll(n - kept);
        switch (code) {
            // Shutdown, oversized packet, killed and idle sessions. The server hangs up.
            1053, 1927, 4031 => return error.ConnectionLost,
            1153 => return error.ServerError,
            else => {},
        }
        s.settled = true;
        if (s.in_transaction) s.failed = true;
        return @import("server_errors.zig").mysql(code) orelse error.ServerError;
    }
    fn settle(self: *Wire, value: bool) void {
        if (self.session) |s| s.settled = value;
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
const types = @import("types.zig");
const calendar = @import("calendar.zig");
const scalar = types.scalar;
/// Column type code and the unsigned flag from the result metadata.
const Meta = struct { code: u8, unsigned: bool = false };

/// Parameter type. A decimal sent as text would be compared as a double, and
/// bytes sent as text would be converted from the connection character set.
fn kind(comptime T: type) u8 {
    return switch (comptime types.family(T)) {
        .int => 8,
        .boolean => 1,
        .float => 5,
        .text, .tag, .json => 253,
        .blob, .uuid => 252,
        .date => 10,
        .timestamp => 12,
        .decimal => 246,
    };
}
fn accepts(comptime T: type, code: u8) bool {
    // MariaDB can label a text expression involving a user variable
    // as LONG_BLOB. All blob/string variants use length-coded bytes.
    const bytes = code == 15 or (code >= 249 and code <= 254);
    return switch (comptime types.family(T)) {
        .int => switch (code) {
            1, 2, 3, 8, 9, 13 => true,
            else => false,
        },
        .float => code == 4 or code == 5,
        .boolean => code == 1,
        .text, .tag, .blob, .uuid => bytes,
        .date => code == 10,
        .timestamp => code == 7 or code == 12,
        .decimal => code == 246,
        // MariaDB stores JSON as LONGTEXT.
        .json => code == 245 or bytes,
    };
}
fn putBytes(w: *Writer, bytes: []const u8) !void {
    if (bytes.len < 251) {
        try w.writeByte(@intCast(bytes.len));
    } else if (bytes.len <= 0xffff) {
        try w.writeByte(252);
        try w.writeInt(u16, @intCast(bytes.len), .little);
    } else if (bytes.len <= packet_limit) {
        try w.writeByte(253);
        try w.writeInt(u24, @intCast(bytes.len), .little);
    } else return error.ParameterTooLarge;
    try w.writeAll(bytes);
}
fn putDate(w: *Writer, date: calendar.Civil) !void {
    try w.writeInt(u16, try calendar.serverYear(date), .little);
    try w.writeByte(date.month);
    try w.writeByte(date.day);
}
fn put(w: *Writer, argument: anytype) !void {
    const T = @TypeOf(argument);
    if (@typeInfo(T) == .optional) {
        if (argument) |v| try put(w, v);
        return;
    }
    var buffer: types.Buffer(T) = undefined;
    const value = types.encode(T, argument, &buffer);
    switch (comptime types.family(T)) {
        .int, .float => try w.writeInt(u64, @bitCast(value), .little),
        .boolean => try w.writeByte(@intFromBool(value)),
        .text, .tag => try putBytes(w, value),
        .json => try putBytes(w, value.text),
        .blob => try putBytes(w, value.bytes),
        .uuid => try putBytes(w, &value),
        .decimal => {
            try value.check();
            var text: [41]u8 = undefined;
            try putBytes(w, value.write(&text));
        },
        .date => {
            try w.writeByte(4);
            try putDate(w, calendar.fromDays(value.days_since_epoch));
        },
        .timestamp => {
            const v = calendar.split(value.unix_micros);
            try w.writeByte(11);
            putDate(w, v.date) catch |err| return if (err == error.InvalidDate) error.InvalidTimestamp else err;
            try w.writeAll(&.{ v.hour, v.minute, v.second });
            try w.writeInt(u32, v.micros, .little);
        },
    }
}
fn validateField(bytes: []const u8, comptime T: type) !Meta {
    var r = Reader.fixed(bytes);
    for (0..6) |_| try r.discardAll(try number(&r));
    if (try number(&r) != 12) return error.InvalidPacket;
    try r.discardAll(6);
    const code = try r.takeByte();
    const flags = try r.takeInt(u16, .little);
    if (!accepts(scalar(T), code)) return error.ColumnType;
    return .{ .code = code, .unsigned = flags & 32 != 0 };
}
fn integer(r: *Reader, meta: Meta) !i64 {
    return switch (meta.code) {
        1 => if (meta.unsigned) try r.takeInt(u8, .little) else try r.takeInt(i8, .little),
        2, 13 => if (meta.unsigned) try r.takeInt(u16, .little) else try r.takeInt(i16, .little),
        3, 9 => if (meta.unsigned) try r.takeInt(u32, .little) else try r.takeInt(i32, .little),
        else => if (meta.unsigned)
            std.math.cast(i64, try r.takeInt(u64, .little)) orelse error.IntegerOutOfRange
        else
            try r.takeInt(i64, .little),
    };
}
fn instant(r: *Reader) !calendar.Instant {
    const len = try r.takeByte();
    // An empty value is the zero date, which has no month.
    if (len == 0) return .{ .date = .{ .year = 0, .month = 0, .day = 0 } };
    if (len != 4 and len != 7 and len != 11) return error.InvalidPacket;
    var out: calendar.Instant = .{ .date = .{ .year = try r.takeInt(u16, .little), .month = try r.takeByte(), .day = try r.takeByte() } };
    if (len >= 7) {
        out.hour = try r.takeByte();
        out.minute = try r.takeByte();
        out.second = try r.takeByte();
    }
    if (len == 11) out.micros = try r.takeInt(u32, .little);
    return out;
}
fn takeValue(r: *Reader, comptime T: type, meta: Meta, text: anytype) !types.Encoded(T) {
    switch (comptime types.family(T)) {
        .int => return integer(r, meta),
        .float => return if (meta.code == 4) @as(f32, @bitCast(try r.takeInt(u32, .little))) else @bitCast(try r.takeInt(u64, .little)),
        .boolean => return switch (try r.takeByte()) {
            0 => false,
            1 => true,
            else => error.ColumnType,
        },
        .date => {
            const days = calendar.toDays((try instant(r)).date) catch return error.InvalidDate;
            return .{ .days_since_epoch = @intCast(days) };
        },
        .timestamp => return .{ .unix_micros = try calendar.join(try instant(r)) },
        .text, .tag, .blob, .uuid, .decimal, .json => {},
    }
    const n = try number(r);
    var bytes: []const u8 = undefined;
    if (comptime types.holdsSlice(T)) {
        // The packet bounds every value, so never allocate more than that.
        if (n > packet_limit) return error.InvalidPacket;
        const dst = try text.reserve(n);
        try r.readSliceAll(dst);
        bytes = dst;
    } else {
        // Longer than any valid value of these types.
        if (n > r.buffer.len) return error.ColumnType;
        bytes = try r.take(n);
    }
    return switch (comptime types.family(T)) {
        .text, .tag => bytes,
        .blob => .{ .bytes = bytes },
        .json => .{ .text = bytes },
        .uuid => if (n == 16) bytes[0..16].* else error.ColumnType,
        .decimal => types.Encoded(T).parse(bytes),
        else => comptime unreachable,
    };
}
fn rowData(r: *Reader, comptime Row: type, meta: [std.meta.fieldNames(Row).len]Meta, text: anytype) !Row {
    @setEvalBranchQuota(types.branches(Row));
    if (try r.takeByte() != 0) return error.InvalidPacket;
    const fields = comptime std.meta.fieldNames(Row);
    var bits: [(fields.len + 9) / 8]u8 = undefined;
    try r.readSliceAll(&bits);
    var out: Row = undefined;
    inline for (fields, 0..) |name, i| {
        const T = @FieldType(Row, name);
        if (bits[(i + 2) / 8] & (@as(u8, 1) << ((i + 2) % 8)) != 0) {
            if (@typeInfo(T) != .optional) return error.UnexpectedNull;
            @field(out, name) = null;
        } else @field(out, name) = try types.decode(scalar(T), try takeValue(r, scalar(T), meta[i], text));
    }
    return out;
}
/// TIMESTAMP columns follow the session time zone, and the column type is
/// unknown when writing. Refuse before anything is sent.
pub fn requireUtc(comptime P: type, utc: bool) error{UtcSessionRequired}!void {
    if (comptime types.uses(P, .timestamp)) if (!utc) return error.UtcSessionRequired;
}
const set_utc = "SET time_zone = '+00:00'";

pub fn fetchAsync(self: Db, comptime P: type, args: P.Args, rows: []P.Row, text: []u8) !Io.Future(anyerror![]P.Row) {
    return common.fetchAsync(self.io, self, P, args, rows, text);
}
pub fn fetchInto(self: Db, comptime P: type, args: P.Args, rows: []P.Row, text: []u8) ![]P.Row {
    if ((P.dialect != .mysql and P.dialect != .mariadb) or !comptime std.mem.startsWith(u8, P.sql, "SELECT ")) @compileError("expected MySQL SELECT");
    for ([_][]const u8{ self.user, self.database, self.path, P.sql }) |v| if (v.len == 0 or std.mem.findScalar(u8, v, 0) != null) return error.InvalidConfig;
    try requireUtc(P, self.utc);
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
    try m.writeInt(u32, packet_limit, .little);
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
    if (self.utc) {
        wire.seq = 0;
        try wire.send("\x03" ++ set_utc);
        _ = try okPacket(try wire.receive(), false);
    }
    var session: common.Session = .{};
    var sink = common.Into(P.Row){ .rows = rows, .text = .{ .remaining = text } };
    try fetch(wire.r, wire.w, &session, P, args, &sink, null);
    wire.seq = 0;
    try wire.send("\x01");
    return rows[0..sink.count];
}
pub fn read(p: *Link, comptime P: type, args: P.Args, sink: anytype) !void {
    return fetch(&p.tls.reader, &p.tls.writer, &p.session, P, args, sink, &p.read_statement);
}

/// Without a cache the statement is closed after use.
fn fetch(r: *Reader, w: *Writer, s: *common.Session, comptime P: type, args: P.Args, sink: anytype, cache: ?*?Link.ReadStatement) !void {
    if (P.dialect != .mysql and P.dialect != .mariadb) @compileError("expected a MySQL plan");
    comptime common.requireRows(P);
    var wire = Wire{ .r = r, .w = w, .session = s };
    var id: ?[4]u8 = null;
    const result = exchange(&wire, P, args, sink, cache, &id);
    const failed = if (result) |_| false else |_| true;
    // An unsettled session is closed by the caller together with its statements.
    if (id) |handle| if (!failed or s.settled) if (failed or cache == null) {
        if (cache) |slot| slot.* = null;
        closeStatement(&wire, handle) catch |err| {
            s.settled = false;
            try result;
            return err;
        };
    };
    return result;
}

fn exchange(wire: *Wire, comptime P: type, args: P.Args, sink: anytype, cache: ?*?Link.ReadStatement, id: *?[4]u8) !void {
    @setEvalBranchQuota(types.branches(P.Row));
    const fields = comptime std.meta.fieldNames(P.Row);
    try execute(wire, P, args, fields.len, cache, id);
    var h = Reader.fixed(try wire.receive());
    if (try number(&h) != fields.len) return error.ColumnCount;
    var skip: common.Skip = .{};
    var meta: [fields.len]Meta = undefined;
    inline for (fields, 0..) |name, i| {
        const definition = wire.receive() catch |err| return skip.first orelse err;
        if (validateField(definition, @FieldType(P.Row, name))) |found| meta[i] = found else |err| try skip.note(err);
    }
    if (!eof(try wire.receive())) return error.InvalidPacket;
    while (true) {
        const n = wire.header() catch |err| return skip.first orelse err;
        const lead = wire.r.peekByte() catch |err| return skip.first orelse err;
        if (lead == 0xff) {
            const err = wire.rejection(n);
            return skip.first orelse err;
        }
        if (lead == 0xfe and n == 5) {
            const end = try wire.r.take(n);
            try status(std.mem.readInt(u16, end[3..5], .little), if (wire.session) |s| s.in_transaction else false);
            break;
        }
        if (n > packet_limit) return skip.first orelse error.PacketTooLarge;
        if (skip.first != null) {
            try skip.discard(wire.r, n);
            continue;
        }
        const slot = sink.next() catch |err| {
            try skip.note(err);
            try skip.discard(wire.r, n);
            continue;
        };
        if (slot) |row| {
            row.* = common.message(P.Row, wire.r, n, rowData, .{ P.Row, meta, &sink.text }) catch |err| {
                try skip.note(err);
                continue;
            };
        } else try wire.r.discardAll(n);
    }
    if (skip.first) |err| {
        wire.settle(true);
        return err;
    }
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
    try m.writeInt(u32, packet_limit, .little);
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
    if (c.utc) try control(p, set_utc, false);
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
    wire.seq = 0;
    try wire.begin(1 + sql.len);
    try wire.w.writeByte(22);
    try wire.w.writeAll(sql);
    try wire.w.flush();
    const ok = try wire.receive();
    if (ok.len < 12 or ok[0] != 0) return error.InvalidPacket;
    const id = ok[1..5].*;

    const found_columns = std.mem.readInt(u16, ok[5..7], .little);
    const found_params = std.mem.readInt(u16, ok[7..9], .little);
    try wire.fields(found_params);
    try wire.fields(found_columns);
    if (found_columns != columns or found_params != params) {
        try closeStatement(wire, id);
        wire.settle(true);
        return error.ColumnCount;
    }
    if (cache) |slot| slot.* = .{ .id = id, .sql = sql, .params = params, .columns = columns };
    return id;
}

/// One converted argument. Custom types may keep their bytes in buffer.
fn Bound(comptime T: type) type {
    return struct { buffer: types.Buffer(T), value: ?types.Encoded(T) };
}
fn BoundArgs(comptime Args: type) type {
    @setEvalBranchQuota(types.branches(Args));
    const names = std.meta.fieldNames(Args);
    var list: [names.len]type = undefined;
    for (names, 0..) |name, i| list[i] = Bound(scalar(@FieldType(Args, name)));
    return @Tuple(&list);
}

/// Convert every argument before sending, so a bad one leaves the session
/// untouched. id is set once the server holds a statement for this plan.
fn execute(wire: *Wire, comptime P: type, args: P.Args, comptime columns: usize, cache: ?*?Link.ReadStatement, id: *?[4]u8) !void {
    @setEvalBranchQuota(types.branches(P.Args));
    const names = comptime std.meta.fieldNames(P.Args);
    wire.settle(true);
    if (comptime P.sql.len >= packet_limit) return error.PacketTooLarge;
    var bound: BoundArgs(P.Args) = undefined;
    var nulls: [(names.len + 7) / 8]u8 = @splat(0);
    var unused: [64]u8 = undefined;
    var size: Writer.Discarding = .init(&unused);
    inline for (names, 0..) |name, i| {
        const T = scalar(@FieldType(P.Args, name));
        const argument: ?T = @field(args, name);
        const slot = &bound[i];
        if (argument) |value| {
            slot.value = types.encode(T, value, &slot.buffer);
            try put(&size.writer, slot.value.?);
        } else {
            slot.value = null;
            nulls[i / 8] |= @as(u8, 1) << (i % 8);
        }
    }
    const len = 10 + (if (names.len == 0) 0 else nulls.len + 1 + 2 * names.len) + size.fullCount();
    if (len > packet_limit) return error.ParameterTooLarge;
    wire.settle(false);
    id.* = try prepare(wire, P, columns, cache);
    wire.seq = 0;
    try wire.begin(@intCast(len));
    const w = wire.w;
    try w.writeByte(23);
    try w.writeAll(&id.*.?);
    try w.writeAll("\x00\x01\x00\x00\x00");
    if (names.len != 0) {
        try w.writeAll(&nulls);
        try w.writeByte(1);
        inline for (names) |name| try w.writeInt(u16, kind(scalar(@FieldType(P.Args, name))), .little);
        inline for (names, 0..) |_, i| if (bound[i].value) |value| try put(w, value);
    }
    try w.flush();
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
    var wire = Wire{ .r = &p.tls.reader, .w = &p.tls.writer, .session = &p.session };
    var id: ?[4]u8 = null;
    const result = write(&wire, P, args, &id);
    if (id) |handle| if (p.session.settled) closeStatement(&wire, handle) catch |err| {
        p.session.settled = false;
        _ = try result;
        return err;
    };
    return result;
}
fn write(wire: *Wire, comptime P: type, args: P.Args, id: *?[4]u8) !usize {
    try execute(wire, P, args, 0, null, id);
    const count = try okPacket(try wire.receive(), wire.session.?.in_transaction);
    wire.settle(true);
    return count;
}
fn simple(p: *Link, body: []const u8, tx: bool) !void {
    var wire = Wire{ .r = &p.tls.reader, .w = &p.tls.writer, .session = &p.session };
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
    if (c.utc) try control(p, set_utc, false);
    p.utc = c.utc;
}

test "MariaDB length-coded text accepts blob family but rejects numeric metadata" {
    var metadata: [19]u8 = @splat(0);
    metadata[6] = 12;
    for (249..255) |code| {
        metadata[13] = @intCast(code);
        _ = try validateField(&metadata, []const u8);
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

fn decodeOne(comptime T: type, meta: Meta, body: []const u8) !T {
    var packet: [128]u8 = undefined;
    @memcpy(packet[0..2], "\x00\x00");
    @memcpy(packet[2..][0..body.len], body);
    var r = Reader.fixed(packet[0 .. 2 + body.len]);
    var text: common.Text = .{ .remaining = &.{} };
    const Row = struct { v: T };
    return (try common.message(Row, &r, 2 + body.len, rowData, .{ Row, .{meta}, &text })).v;
}

test "integers widen from every column width and keep their sign" {
    const t = std.testing;
    try t.expectEqual(-2, try decodeOne(i64, .{ .code = 1 }, "\xfe"));
    try t.expectEqual(254, try decodeOne(i64, .{ .code = 1, .unsigned = true }, "\xfe"));
    try t.expectEqual(-2, try decodeOne(i32, .{ .code = 2 }, "\xfe\xff"));
    try t.expectEqual(4294967295, try decodeOne(u32, .{ .code = 3, .unsigned = true }, "\xff\xff\xff\xff"));
    try t.expectEqual(-2, try decodeOne(i64, .{ .code = 9 }, "\xfe\xff\xff\xff"));
    try t.expectEqual(2025, try decodeOne(i64, .{ .code = 13, .unsigned = true }, "\xe9\x07"));
    try t.expectError(error.IntegerOutOfRange, decodeOne(i64, .{ .code = 8, .unsigned = true }, "\xff\xff\xff\xff\xff\xff\xff\xff"));
    try t.expectEqual(1.5, try decodeOne(f64, .{ .code = 4 }, "\x00\x00\xc0\x3f"));
}

test "temporal values accept every documented length" {
    const t = std.testing;
    const Timestamp = types.Timestamp;
    try t.expectEqual(951_782_400_000_000, (try decodeOne(Timestamp, .{ .code = 12 }, "\x04\xd0\x07\x02\x1d")).unix_micros);
    try t.expectEqual(951_786_061_000_000, (try decodeOne(Timestamp, .{ .code = 7 }, "\x07\xd0\x07\x02\x1d\x01\x01\x01")).unix_micros);
    try t.expectEqual(951_786_061_000_002, (try decodeOne(Timestamp, .{ .code = 12 }, "\x0b\xd0\x07\x02\x1d\x01\x01\x01\x02\x00\x00\x00")).unix_micros);
    try t.expectEqual(11016, (try decodeOne(types.Date, .{ .code = 10 }, "\x04\xd0\x07\x02\x1d")).days_since_epoch);
    // 0000-00-00 is sent as an empty value or as zero fields.
    try t.expectError(error.InvalidDate, decodeOne(types.Date, .{ .code = 10 }, "\x00"));
    try t.expectError(error.InvalidDate, decodeOne(types.Date, .{ .code = 10 }, "\x04\x00\x00\x00\x00"));
    try t.expectError(error.InvalidTimestamp, decodeOne(Timestamp, .{ .code = 12 }, "\x00"));
    try t.expectError(error.InvalidPacket, decodeOne(Timestamp, .{ .code = 12 }, "\x05\xd0\x07\x02\x1d\x01"));
}

test "parameters carry their column type" {
    const t = std.testing;
    const D = types.Decimal(10, 2);
    try t.expectEqual(246, kind(D));
    try t.expectEqual(252, kind(types.Uuid));
    try t.expectEqual(253, kind(types.Json));
    try t.expectEqual(8, kind(i16));
    var buf: [64]u8 = undefined;
    var w = Writer.fixed(&buf);
    try put(&w, D{ .unscaled = -5 });
    try t.expectEqualStrings("\x05-0.05", w.buffered());
    w.end = 0;
    try put(&w, types.Timestamp{ .unix_micros = 951_786_061_000_002 });
    try t.expectEqualStrings("\x0b\xd0\x07\x02\x1d\x01\x01\x01\x02\x00\x00\x00", w.buffered());
    w.end = 0;
    try t.expectError(error.InvalidTimestamp, put(&w, types.Timestamp{ .unix_micros = std.math.maxInt(i64) }));
    try t.expectError(error.InvalidDate, put(&w, types.Date{ .days_since_epoch = std.math.minInt(i32) }));
    try t.expectError(error.DecimalOverflow, put(&w, D{ .unscaled = 10_000_000_000 }));
}

/// Number packets like a server answering one command.
fn testReply(comptime commands: []const []const []const u8) []const u8 {
    comptime var out: []const u8 = "";
    inline for (commands) |parts| {
        inline for (parts, 1..) |part, seq| out = out ++ [_]u8{ part.len, 0, 0, seq } ++ part;
    }
    return out;
}
const TestPlan = struct {
    pub const dialect = @import("sql.zig").Dialect.mysql;
    pub const sql = "SELECT id, name";
    pub const Args = @Tuple(&.{});
    pub const Row = struct { id: i64, name: []const u8 };
};
const test_eof = "\xfe\x00\x00\x02\x00";
fn testField(comptime code: u8) []const u8 {
    return "\x00\x00\x00\x00\x00\x00\x0c" ++ "\x2d\x00\xff\x00\x00\x00" ++ [_]u8{code} ++ "\x00\x00\x00\x00\x00";
}
const test_prepared = &[_][]const u8{ "\x00\x09\x00\x00\x00\x02\x00\x00\x00\x00\x00\x00", testField(8), testField(253), test_eof };
const test_row = "\x00\x00\x07\x00\x00\x00\x00\x00\x00\x00\x02hi";
const test_duplicate = "\xff\x26\x04#23000Duplicate entry";
fn testFetch(s: *common.Session, slot: *?Link.ReadStatement, reply: []const u8, text: []u8, sent: []u8) !struct { usize, []const u8 } {
    var rows: [2]TestPlan.Row = undefined;
    var sink = common.Into(TestPlan.Row){ .rows = &rows, .text = .{ .remaining = text } };
    var r = Reader.fixed(reply);
    var w = Writer.fixed(sent);
    try fetch(&r, &w, s, TestPlan, .{}, &sink, slot);
    return .{ sink.count, r.buffered() };
}

test "MySQL responses settle only at their last packet" {
    const t = std.testing;
    var text: [8]u8 = undefined;
    var sent: [256]u8 = undefined;
    var slot: ?Link.ReadStatement = null;
    var s: common.Session = .{};
    const result = comptime [_][]const u8{ "\x02", testField(8), testField(253), test_eof, test_row, test_row };
    const good = comptime testReply(&.{ test_prepared, &(result ++ [_][]const u8{test_eof}) });
    const ok = try testFetch(&s, &slot, good ++ "next", &text, &sent);
    try t.expectEqual(2, ok[0]);
    try t.expectEqualStrings("next", ok[1]);
    try t.expect(slot != null);
    // The second row does not fit. The statement is dropped, the session is not.
    slot = null;
    s = .{};
    try t.expectError(error.TextBufferTooSmall, testFetch(&s, &slot, good, text[0..3], &sent));
    try t.expect(s.settled and slot == null);
    slot = null;
    s = .{};
    try t.expectError(error.TextBufferTooSmall, testFetch(&s, &slot, good[0 .. good.len - 9], text[0..3], &sent));
    try t.expect(!s.settled);
    // Failing to prepare, and failing after a row inside a transaction.
    var detail: @import("diagnostic.zig") = .{};
    slot = null;
    s = .{ .diagnostic = &detail };
    try t.expectError(error.UniqueViolation, testFetch(&s, &slot, comptime testReply(&.{&.{test_duplicate}}), &text, &sent));
    try t.expect(s.settled and !s.failed and slot == null);
    try t.expectEqual(1062, detail.code.?.mysql);
    try t.expectEqualStrings("Duplicate entry", detail.message());
    s = .{ .in_transaction = true };
    try t.expectError(error.UniqueViolation, testFetch(&s, &slot, comptime testReply(&.{ test_prepared, &(result[0..5].* ++ [_][]const u8{test_duplicate}) }), &text, &sent));
    try t.expect(s.settled and s.failed and slot == null);
    // The server hangs up after a shutdown notice.
    s = .{};
    try t.expectError(error.ConnectionLost, testFetch(&s, &slot, comptime testReply(&.{&.{"\xff\x1d\x04#08S01Shutdown"}}), &text, &sent));
    try t.expect(!s.settled);
}

test "MySQL sends nothing when an argument is invalid" {
    const t = std.testing;
    const D = types.Decimal(4, 2);
    const Plan = struct {
        pub const dialect = TestPlan.dialect;
        pub const sql = "SELECT ?";
        pub const Args = @Tuple(&.{ i64, D });
    };
    var input = Reader.fixed("");
    var output = Writer.fixed(&.{});
    var s: common.Session = .{};
    var wire = Wire{ .r = &input, .w = &output, .session = &s };
    var id: ?[4]u8 = null;
    try t.expectError(error.DecimalOverflow, execute(&wire, Plan, .{ 1, .{ .unscaled = 10_000 } }, 1, null, &id));
    try t.expect(s.settled and id == null);
}

test "length prefixes cover every size" {
    const t = std.testing;
    const bytes = try t.allocator.alloc(u8, 70_000);
    defer t.allocator.free(bytes);
    @memset(bytes, 'x');
    const out = try t.allocator.alloc(u8, bytes.len + 4);
    defer t.allocator.free(out);
    for ([_]usize{ 0, 250, 251, 65_535, 65_536, 70_000 }) |n| {
        var w = Writer.fixed(out);
        try putBytes(&w, bytes[0..n]);
        var r = Reader.fixed(w.buffered());
        try t.expectEqual(n, try number(&r));
        try t.expectEqual(n, r.bufferedLen());
    }
}
