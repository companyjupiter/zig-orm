//! Local one-shot socket queries and reusable TLS clients.
const std = @import("std");
const Io = std.Io;
const Reader = Io.Reader;
const Writer = Io.Writer;
const orm = @import("root.zig");

const common = @import("native_common.zig");
const codec = @import("pg_codec.zig");
const types = @import("types.zig");
const scalar = types.scalar;
fn put(w: *Writer, v: anytype) !void {
    const T = @TypeOf(v);
    if (@typeInfo(T) == .optional) {
        if (v) |value| return put(w, value);
        return w.writeInt(i32, -1, .big);
    }
    var slot: codec.Slot(T) = undefined;
    const bytes = try codec.encode(T, v, &slot);
    if (bytes.len > std.math.maxInt(i32)) return error.ParameterTooLarge;
    try w.writeInt(u32, @intCast(bytes.len), .big);
    try w.writeAll(bytes);
}
/// Read one value. Slices move to caller storage, everything else is decoded in place.
fn take(r: *Reader, comptime T: type, id: u32, n: usize, text: *[]u8) !T {
    if (comptime types.holdsSlice(T)) {
        if (n > text.len) return error.TextBufferTooSmall;
        const dest = text.*[0..n];
        try r.readSliceAll(dest);
        text.* = text.*[n..];
        return types.decode(T, try codec.read(T, id, dest));
    }
    // Longer than any valid value of these types.
    if (n > r.buffer.len) return error.ColumnType;
    return types.decode(T, try codec.read(T, id, try r.take(n)));
}
fn frame(w: *Writer, kind: u8, data: []const u8) !void {
    if (kind != 0) try w.writeByte(kind);
    try w.writeInt(u32, @intCast(data.len + 4), .big);
    try w.writeAll(data);
}
fn packet(r: *Reader) !struct { tag: u8, len: usize } {
    const tag = try r.takeByte();
    const n = try r.takeInt(u32, .big);
    if (n < 4 or n > 64 * 1024 * 1024) return error.InvalidPacket;
    if (tag == 'E') return error.ServerError;
    return .{ .tag = tag, .len = n - 4 };
}
fn Oids(comptime Row: type) type {
    return [std.meta.fieldNames(Row).len]u32;
}
fn description(r: *Reader, comptime Row: type, len: usize) !Oids(Row) {
    @setEvalBranchQuota(types.branches(Row));
    const fields = comptime std.meta.fieldNames(Row);
    if (len < 2) return error.InvalidPacket;
    if (try r.takeInt(u16, .big) != fields.len) return error.ColumnCount;
    var consumed: usize = 2;
    var oids: Oids(Row) = undefined;
    inline for (fields, 0..) |name, i| {
        if (len - consumed < 19) return error.InvalidPacket;
        const label = try r.takeSentinel(0);
        if (label.len > len - consumed - 19) return error.InvalidPacket;
        consumed += label.len + 19;
        try r.discardAll(6);
        const id = try r.takeInt(u32, .big);
        if (!codec.accepts(scalar(@FieldType(Row, name)), id)) return error.ColumnType;
        oids[i] = id;
        try r.discardAll(6);
        if (try r.takeInt(u16, .big) != 1) return error.InvalidPacket;
    }
    if (consumed != len) return error.InvalidPacket;
    return oids;
}
fn dataRow(r: *Reader, comptime Row: type, oids: Oids(Row), len: usize, text: *[]u8) !Row {
    @setEvalBranchQuota(types.branches(Row));
    const fields = comptime std.meta.fieldNames(Row);
    if (len < 2) return error.InvalidPacket;
    if (try r.takeInt(u16, .big) != fields.len) return error.ColumnCount;
    var row: Row = undefined;
    var consumed: usize = 2;
    inline for (fields, 0..) |name, i| {
        const T = @FieldType(Row, name);
        if (len - consumed < 4) return error.InvalidPacket;
        const size = try r.takeInt(i32, .big);
        consumed += 4;
        if (size == -1) {
            if (@typeInfo(T) != .optional) return error.UnexpectedNull;
            @field(row, name) = null;
        } else {
            if (size < 0) return error.InvalidPacket;
            const n: usize = @intCast(size);
            consumed += n;
            if (consumed > len) return error.InvalidPacket;
            @field(row, name) = try take(r, scalar(T), oids[i], n, text);
        }
    }
    if (consumed != len) return error.InvalidPacket;
    return row;
}

pub const Postgres = struct {
    io: Io,
    path: []const u8,
    user: []const u8,
    database: []const u8,

    pub fn fetchAsync(self: Postgres, comptime P: type, args: P.Args, rows: []P.Row, text: []u8) !Io.Future(anyerror![]P.Row) {
        return common.fetchAsync(self.io, self, P, args, rows, text);
    }

    pub fn fetchInto(self: Postgres, comptime P: type, args: P.Args, rows: []P.Row, text: []u8) ![]P.Row {
        if (P.dialect != .postgres or !comptime std.mem.startsWith(u8, P.sql, "SELECT ")) @compileError("expected a PostgreSQL SELECT");
        for ([_][]const u8{ self.user, self.database, self.path, P.sql }) |v| if (v.len == 0 or std.mem.findScalar(u8, v, 0) != null) return error.InvalidConfig;
        const addr = try Io.net.UnixAddress.init(self.path);
        const stream = try addr.connect(self.io);
        defer stream.close(self.io);
        var rb: [4096]u8 = undefined;
        var wb: [4096]u8 = undefined;
        var scratch: [32768]u8 = undefined;
        var input = stream.reader(self.io, &rb);
        var output = stream.writer(self.io, &wb);
        const r = &input.interface;
        const w = &output.interface;
        var msg = Writer.fixed(&scratch);
        try msg.writeInt(u32, 196608, .big);
        try msg.print("user\x00{s}\x00database\x00{s}\x00client_encoding\x00UTF8\x00\x00", .{ self.user, self.database });
        try frame(w, 0, msg.buffered());
        try w.flush();
        var authenticated = false;
        while (true) {
            const p = try packet(r);
            switch (p.tag) {
                'R' => {
                    if (p.len != 4 or try r.takeInt(u32, .big) != 0) return error.UnsupportedAuthentication;
                    authenticated = true;
                },
                'Z' => {
                    if (!authenticated or p.len != 1 or try r.takeByte() != 'I') return error.InvalidPacket;
                    break;
                },
                'K', 'S', 'N' => try r.discardAll(p.len),
                else => return error.InvalidPacket,
            }
        }
        const result = try select(r, w, P, args, rows, text, false);
        try frame(w, 'X', "");
        try w.flush();
        return result;
    }
    pub fn select(r: *Reader, w: *Writer, comptime P: type, args: P.Args, rows: []P.Row, text: []u8, tx: bool) ![]P.Row {
        if (P.dialect != .postgres or !comptime std.mem.startsWith(u8, P.sql, "SELECT ")) @compileError("expected PostgreSQL SELECT");
        try execute(w, P, args, true);
        var count: usize = 0;
        var remaining = text;
        var described: ?Oids(P.Row) = null;
        var complete = false;
        while (true) {
            const p = try packet(r);
            switch (p.tag) {
                '1', '2', 'N', 'S' => try r.discardAll(p.len),
                'T' => {
                    described = try description(r, P.Row, p.len);
                },
                'D' => {
                    const oids = described orelse return error.InvalidPacket;
                    if (complete) return error.InvalidPacket;
                    if (count == rows.len) return error.RowBufferTooSmall;
                    rows[count] = try dataRow(r, P.Row, oids, p.len, &remaining);
                    count += 1;
                },
                'C' => {
                    try r.discardAll(p.len);
                    complete = true;
                },
                'Z' => {
                    if (described == null or !complete or p.len != 1 or try r.takeByte() != @as(u8, if (tx) 'T' else 'I')) return error.InvalidPacket;
                    return rows[0..count];
                },
                else => return error.InvalidPacket,
            }
        }
    }
    fn execute(w: *Writer, comptime P: type, args: P.Args, comptime read: bool) !void {
        @setEvalBranchQuota(types.branches(P.Args));
        var scratch: [32768]u8 = undefined;
        var msg = Writer.fixed(&scratch);
        const fields = comptime std.meta.fieldNames(P.Args);
        msg.end = 0;
        try msg.writeByte(0);
        try msg.writeAll(P.sql);
        try msg.writeByte(0);
        try msg.writeInt(u16, fields.len, .big);
        inline for (fields) |name| try msg.writeInt(u32, codec.parameterOid(scalar(@FieldType(P.Args, name))), .big);
        try frame(w, 'P', msg.buffered());
        msg.end = 0;
        // Unnamed portal and statement, then one format per parameter.
        try msg.writeAll("\x00\x00");
        try msg.writeInt(u16, fields.len, .big);
        inline for (fields) |name| try msg.writeInt(u16, codec.parameterFormat(scalar(@FieldType(P.Args, name))), .big);
        try msg.writeInt(u16, fields.len, .big);
        inline for (fields) |name| try put(&msg, @field(args, name));
        try msg.writeAll("\x00\x01\x00\x01");
        try frame(w, 'B', msg.buffered());
        if (read) try frame(w, 'D', "P\x00");
        try frame(w, 'E', "\x00\x00\x00\x00\x00");
        try frame(w, 'S', "");
        try w.flush();
    }
    pub fn run(p: *Link, comptime P: type, args: P.Args) !usize {
        try execute(&p.tls.writer, P, args, false);
        return finish(&p.tls.reader, p.in_transaction, true);
    }
    fn finish(r: *Reader, tx: bool, comptime count_rows: bool) !usize {
        var count: ?usize = null;
        while (true) {
            const f = try packet(r);
            switch (f.tag) {
                '1', '2', 'S', 'N', 'T', 'D' => try r.discardAll(f.len),
                'C' => {
                    if (f.len < 2 or f.len > 128 or count != null) return error.InvalidPacket;
                    const tag = try r.take(f.len);
                    if (tag[tag.len - 1] != 0) return error.InvalidPacket;
                    if (count_rows) {
                        const i = std.mem.findScalarLast(u8, tag, ' ') orelse return error.InvalidPacket;
                        count = try std.fmt.parseInt(usize, tag[i + 1 .. tag.len - 1], 10);
                    } else count = 0;
                },
                'Z' => {
                    if (f.len != 1 or try r.takeByte() != @as(u8, if (tx) 'T' else 'I')) return error.InvalidTransactionState;
                    return count orelse error.InvalidPacket;
                },
                else => return error.InvalidPacket,
            }
        }
    }
    pub fn control(p: *Link, comptime sql: []const u8, tx: bool) !void {
        try frame(&p.tls.writer, 'Q', sql ++ "\x00");
        try p.tls.writer.flush();
        _ = try finish(&p.tls.reader, tx, false);
    }
    pub fn ping(p: *Link) !void {
        try control(p, "SELECT 1", false);
    }
    pub fn reset(p: *Link, _: Config) !void {
        try control(p, "DISCARD ALL", false);
    }
};

test "reject malformed wire lengths and unexpected null" {
    var r = Reader.fixed("D\x00\x00\x00\x03");
    try std.testing.expectError(error.InvalidPacket, packet(&r));
    var b: [0]u8 = .{};
    var text: []u8 = &b;
    r = Reader.fixed("\x00\x01\xff\xff\xff\xff");
    try std.testing.expectError(error.UnexpectedNull, dataRow(&r, struct { id: i64 }, .{20}, 6, &text));
}
pub const MySql = @import("native_mysql.zig");

const Link = @import("native_transport.zig");
const Auth = @import("native_auth.zig");
pub const Iam = @import("native_iam.zig");
pub const ClientIdentity = @import("native_identity.zig");
pub const Config = Link.Config;

fn login(p: *Link, c: Config) !void {
    try frame(&p.raw_w.interface, 0, "\x04\xd2\x16\x2f");
    try p.raw_w.interface.flush();
    if (try p.raw_r.interface.takeByte() != 'S') return error.TlsRequired;
    try p.upgrade(c);
    const w = &p.tls.writer;
    const r = &p.tls.reader;
    var buf: [8192]u8 = undefined;
    defer std.crypto.secureZero(u8, &buf);
    var msg = Writer.fixed(&buf);
    try msg.writeInt(u32, 196608, .big);
    try msg.print("user\x00{s}\x00database\x00{s}\x00client_encoding\x00UTF8\x00\x00", .{ c.user, c.database });
    try frame(w, 0, msg.buffered());
    try w.flush();
    var sasl: Auth.Scram = .{};
    var authenticated = false;
    var clear_sent = false;
    while (true) {
        const f = try packet(r);
        switch (f.tag) {
            'R' => {
                if (authenticated or f.len < 4 or f.len > 4096) return error.InvalidPacket;
                const method = try r.takeInt(u32, .big);
                const data = try r.take(f.len - 4);
                msg.end = 0;
                if (method != 0 and c.password.len == 0) return error.AuthenticationRequired;
                switch (method) {
                    0 => {
                        if (sasl.state != .verified and !clear_sent and !(c.identity != null and c.password.len == 0 and sasl.state == .initial)) return error.AuthenticationRequired;
                        authenticated = true;
                        continue;
                    },
                    3 => {
                        if (clear_sent or sasl.state != .initial) return error.AuthenticationFailed;
                        if (c.password.len > 65535) return error.PasswordTooLong;
                        try w.writeByte('p');
                        try w.writeInt(u32, @intCast(c.password.len + 5), .big);
                        try w.writeAll(c.password);
                        try w.writeByte(0);
                        try w.flush();
                        clear_sent = true;
                        continue;
                    },
                    10 => {
                        if (clear_sent) return error.AuthenticationFailed;
                        try sasl.start(c.io, data, &msg);
                    },
                    11 => try sasl.respond(c.password, data, &msg),
                    12 => {
                        try sasl.verify(data);
                        continue;
                    },
                    else => return error.UnsupportedAuthentication,
                }
                try frame(w, 'p', msg.buffered());
                try w.flush();
            },
            'Z' => {
                if (!authenticated or f.len != 1 or try r.takeByte() != 'I') return error.InvalidPacket;
                return;
            },
            'K', 'S', 'N' => try r.discardAll(f.len),
            else => return error.InvalidPacket,
        }
    }
}

/// A unique, single-owner remote session. All network clients require verified TLS.
pub fn Client(comptime dialect: orm.Dialect) type {
    if (dialect != .postgres and dialect != .mysql and dialect != .mariadb) @compileError("unsupported server");
    return struct {
        const Self = @This();
        const Driver = if (dialect == .postgres) Postgres else MySql;
        link: *Link,
        iam_session: ?Iam.SessionInfo = null,
        pub fn open(c: Config) !Self {
            try Link.validate(c);
            if (c.iam) |iam| {
                var credential = c;
                var info: ?Iam.SessionInfo = null;
                const token = try c.allocator.alloc(u8, 65535);
                defer c.allocator.free(token);
                defer std.crypto.secureZero(u8, token);
                credential.password = try iam.signTracked(c.io, c.allocator, c.host, c.port, c.user, token, &info);
                return connect(credential, info);
            }
            return connect(c, null);
        }

        fn connect(c: Config, info: ?Iam.SessionInfo) !Self {
            const p = try Link.connect(c);
            errdefer p.close();
            if (dialect == .postgres) try login(p, c) else try MySql.login(p, c);
            return .{ .link = p, .iam_session = info };
        }
        pub fn close(self: Self) void {
            self.link.close();
        }
        pub fn fetchInto(self: Self, comptime P: type, args: P.Args, rows: []P.Row, text: []u8) ![]P.Row {
            if (P.dialect != dialect) @compileError("wrong dialect");
            if (dialect != .postgres) try MySql.requireUtc(P, self.link.utc);
            if (!self.link.gate.tryLock()) return error.ConnectionBusy;
            return self.fetchReserved(P, args, rows, text);
        }
        fn fetchReserved(self: Self, comptime P: type, args: P.Args, rows: []P.Row, text: []u8) ![]P.Row {
            const p = self.link;
            defer p.gate.unlock(p.io);
            if (dialect != .postgres)
                return p.timed([]P.Row, Driver.selectCached, .{ p, P, args, rows, text });
            return p.timed([]P.Row, Driver.select, .{ &p.tls.reader, &p.tls.writer, P, args, rows, text, p.in_transaction });
        }
        pub const PoolConfig = Config;
        pub fn healthy(self: Self) bool {
            if (!self.link.gate.tryLock()) return false;
            defer self.link.gate.unlock(self.link.io);
            if (self.link.broken or self.link.in_transaction) return false;
            self.link.timed(void, Driver.ping, .{self.link}) catch return false;
            return true;
        }
        pub fn resetSession(self: Self, c: Config) !void {
            if (!self.link.gate.tryLock()) return error.ConnectionBusy;
            defer self.link.gate.unlock(self.link.io);
            if (self.link.broken or self.link.in_transaction) return error.ResetFailed;
            try self.link.timed(void, Driver.reset, .{ self.link, c });
        }
        pub fn run(self: Self, comptime P: type, args: P.Args) !usize {
            if (P.dialect != dialect or P.Row != void) @compileError("expected a matching write plan");
            switch (comptime orm.statementKind(P)) {
                .insert, .update, .delete => {},
                else => @compileError("expected INSERT, UPDATE or DELETE"),
            }
            if (dialect != .postgres) try MySql.requireUtc(P, self.link.utc);
            if (!self.link.gate.tryLock()) return error.ConnectionBusy;
            defer self.link.gate.unlock(self.link.io);
            return self.link.timed(usize, Driver.run, .{ self.link, P, args });
        }
        pub fn transaction(self: Self, context: anytype, comptime callback: anytype) !void {
            const p = self.link;
            {
                if (!p.gate.tryLock()) return error.ConnectionBusy;
                defer p.gate.unlock(p.io);
                if (p.broken) return error.ConnectionLost;
                if (p.in_transaction) return error.NestedTransaction;
                try p.timed(void, Driver.control, .{ p, "BEGIN", true });
                p.in_transaction = true;
            }
            const result = callback(self, context);
            p.gate.lockUncancelable(p.io);
            defer p.gate.unlock(p.io);
            defer p.in_transaction = false;
            result catch |err| {
                if (!p.broken) p.timed(void, Driver.control, .{ p, "ROLLBACK", false }) catch return error.RollbackFailed;
                return err;
            };
            if (p.broken) return error.TransactionAborted;
            p.timed(void, Driver.control, .{ p, "COMMIT", false }) catch |err| {
                if (err == error.ServerError) return error.TransactionAborted;
                return error.CommitOutcomeUnknown;
            };
        }
        pub fn fetchAsync(self: Self, comptime P: type, args: P.Args, rows: []P.Row, text: []u8) !Io.Future(anyerror![]P.Row) {
            if (P.dialect != dialect) @compileError("wrong dialect");
            if (dialect != .postgres) try MySql.requireUtc(P, self.link.utc);
            const Task = struct {
                fn run(client: Self, params: P.Args, out: []P.Row, buf: []u8) anyerror![]P.Row {
                    return client.fetchReserved(P, params, out, buf);
                }
            };
            const p = self.link;
            if (!p.gate.tryLock()) return error.ConnectionBusy;
            errdefer p.gate.unlock(p.io);
            return p.io.concurrent(Task.run, .{ self, args, rows, text });
        }
    };
}
test {
    _ = Iam;
    _ = ClientIdentity;
    _ = Auth;
    _ = MySql;
}

test "PostgreSQL does not read a field header past a short frame" {
    const Row = struct { id: ?i64 };
    var r = Reader.fixed("\x00\x01\xff\xff\xff\xff");
    var text: []u8 = &.{};
    try std.testing.expectError(error.InvalidPacket, dataRow(&r, Row, .{20}, 2, &text));
    try std.testing.expectEqual(4, r.bufferedLen());

    var desc = Reader.fixed("\x00\x01next");
    try std.testing.expectError(error.InvalidPacket, description(&desc, Row, 2));
    try std.testing.expectEqualStrings("next", desc.buffered());
}

test "reserved TLS session rejects a second operation without touching the socket" {
    var link: Link = undefined;
    link.io = std.testing.io;
    link.gate = .init;
    try std.testing.expect(link.gate.tryLock());
    defer link.gate.unlock(link.io);
    const db = Client(.postgres){ .link = &link };
    const Items = orm.Model("items", struct { id: i64 });
    const P = Items.select(.postgres, &.{.id}, .id);
    var rows: [1]P.Row = undefined;
    try std.testing.expectError(error.ConnectionBusy, db.fetchInto(P, .{1}, &rows, &.{}));
    try std.testing.expectError(error.ConnectionBusy, db.fetchAsync(P, .{1}, &rows, &.{}));
}

test "TLS client allocation failure happens before the network dial" {
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 0 });
    try std.testing.expectError(error.OutOfMemory, Client(.postgres).open(.{
        .io = std.testing.io,
        .allocator = failing.allocator(),
        .user = "test",
        .password = "test",
        .database = "test",
        .host = "localhost",
        .address = "invalid",
        .port = 5432,
    }));
}
