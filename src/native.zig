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
const owned = @import("owned.zig");
/// Read one value. Slices move to caller storage, everything else is decoded in place.
fn take(r: *Reader, comptime T: type, id: u32, n: usize, text: anytype) !T {
    if (comptime types.holdsSlice(T)) {
        const dest = try text.reserve(n);
        try r.readSliceAll(dest);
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
const Header = struct { tag: u8, len: usize };
fn header(r: *Reader) !Header {
    const tag = try r.takeByte();
    const n = try r.takeInt(u32, .big);
    if (n < 4 or n > 64 * 1024 * 1024) return error.InvalidPacket;
    return .{ .tag = tag, .len = n - 4 };
}
/// Any error during login ends the connection.
fn packet(r: *Reader) !Header {
    const p = try header(r);
    if (p.tag == 'E') return error.ServerError;
    return p;
}
/// Consume an ErrorResponse, record it and classify its SQLSTATE.
fn rejection(r: *Reader, len: usize, s: *common.Session) !struct { err: anyerror } {
    const kept = @min(len, 4096, r.buffer.len);
    var body = try r.take(kept);
    var state: []const u8 = "";
    var text: []const u8 = "";
    while (body.len > 1 and body[0] != 0) {
        const end = std.mem.findScalar(u8, body[1..], 0) orelse body.len - 1;
        const value = body[1..][0..end];
        switch (body[0]) {
            'C' => state = value,
            'M' => text = value,
            else => {},
        }
        body = body[@min(end + 2, body.len)..];
    }
    @import("diagnostic.zig").record(s.diagnostic, if (state.len == 5) .{ .postgres = state[0..5].* } else null, text);
    const err: anyerror = @import("server_errors.zig").postgres(state) orelse
        if (std.mem.startsWith(u8, state, "08") or std.mem.startsWith(u8, state, "57P")) error.ConnectionLost else error.ServerError;
    try r.discardAll(len - kept);
    return .{ .err = err };
}
/// The status byte of ReadyForQuery ends every exchange.
fn ready(r: *Reader, len: usize, s: *common.Session, tx: bool, rejected: bool) !void {
    if (len != 1) return error.InvalidPacket;
    const want: u8 = if (!tx) 'I' else if (rejected) 'E' else 'T';
    if (try r.takeByte() != want) return error.InvalidTransactionState;
    if (rejected and tx) s.failed = true;
    s.settled = true;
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
fn dataRow(r: *Reader, comptime Row: type, oids: Oids(Row), len: usize, text: anytype) !Row {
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
        var session: common.Session = .{};
        const result = try select(r, w, &session, P, args, rows, text);
        try frame(w, 'X', "");
        try w.flush();
        return result;
    }
    pub fn select(r: *Reader, w: *Writer, s: *common.Session, comptime P: type, args: P.Args, rows: []P.Row, text: []u8) ![]P.Row {
        var sink = common.Into(P.Row){ .rows = rows, .text = .{ .remaining = text } };
        try fetch(r, w, s, P, args, &sink);
        return rows[0..sink.count];
    }
    fn read(p: *Link, comptime P: type, args: P.Args, sink: anytype) !void {
        return fetch(&p.tls.reader, &p.tls.writer, &p.session, P, args, sink);
    }
    fn fetch(r: *Reader, w: *Writer, s: *common.Session, comptime P: type, args: P.Args, sink: anytype) !void {
        if (P.dialect != .postgres) @compileError("expected a PostgreSQL plan");
        comptime common.requireRows(P);
        try execute(w, s, P, args, true);
        return receive(r, s, P.Row, sink);
    }
    /// Read a whole response. Skip its remaining rows after the first local error.
    fn receive(r: *Reader, s: *common.Session, comptime Row: type, sink: anytype) !void {
        var skip: common.Skip = .{};
        var described: ?Oids(Row) = null;
        var complete = false;
        var rejected = false;
        while (true) {
            const p = header(r) catch |err| return skip.first orelse err;
            switch (p.tag) {
                '1', '2', 'N', 'S' => try r.discardAll(p.len),
                'E' => {
                    if (rejected) return error.InvalidPacket;
                    rejected = true;
                    try skip.note((try rejection(r, p.len, s)).err);
                },
                'T' => described = common.message(Oids(Row), r, p.len, description, .{ Row, p.len }) catch |err| none: {
                    try skip.note(err);
                    break :none null;
                },
                'D' => {
                    if (complete or (skip.first == null and described == null)) return error.InvalidPacket;
                    if (skip.first != null) {
                        try skip.discard(r, p.len);
                        continue;
                    }
                    const slot = sink.next() catch |err| {
                        try skip.note(err);
                        try skip.discard(r, p.len);
                        continue;
                    };
                    if (slot) |row| {
                        row.* = common.message(Row, r, p.len, dataRow, .{ Row, described.?, p.len, &sink.text }) catch |err| {
                            try skip.note(err);
                            continue;
                        };
                    } else try r.discardAll(p.len);
                },
                'C' => {
                    try r.discardAll(p.len);
                    complete = true;
                },
                'Z' => {
                    try ready(r, p.len, s, s.in_transaction, rejected);
                    if (skip.first) |err| return err;
                    if (described == null or !complete) {
                        s.settled = false;
                        return error.InvalidPacket;
                    }
                    return;
                },
                else => return skip.first orelse error.InvalidPacket,
            }
        }
    }
    /// Convert every argument before sending, so a bad one leaves the session untouched.
    fn execute(w: *Writer, s: *common.Session, comptime P: type, args: P.Args, comptime rows: bool) !void {
        @setEvalBranchQuota(types.branches(P.Args));
        const fields = comptime std.meta.fieldNames(P.Args);
        s.settled = true;
        var slots: codec.Slots(P.Args) = undefined;
        var values: [fields.len]?[]const u8 = undefined;
        var size: usize = 0;
        inline for (fields, 0..) |name, i| {
            const T = scalar(@FieldType(P.Args, name));
            const argument: ?T = @field(args, name);
            values[i] = if (argument) |value| try codec.encode(T, value, &slots[i]) else null;
            if (values[i]) |bytes| size += bytes.len;
        }
        // Unnamed portal and statement, formats, lengths, values and the result format.
        const bind = 2 + 2 + 2 * fields.len + 2 + 4 * fields.len + size + 4;
        if (bind > std.math.maxInt(i32) - 4) return error.ParameterTooLarge;
        s.settled = false;
        try w.writeByte('P');
        try w.writeInt(u32, @intCast(4 + 1 + P.sql.len + 1 + 2 + 4 * fields.len), .big);
        try w.writeByte(0);
        try w.writeAll(P.sql);
        try w.writeByte(0);
        try w.writeInt(u16, fields.len, .big);
        inline for (fields) |name| try w.writeInt(u32, codec.parameterOid(scalar(@FieldType(P.Args, name))), .big);
        try w.writeByte('B');
        try w.writeInt(u32, @intCast(4 + bind), .big);
        try w.writeAll("\x00\x00");
        try w.writeInt(u16, fields.len, .big);
        inline for (fields) |name| try w.writeInt(u16, codec.parameterFormat(scalar(@FieldType(P.Args, name))), .big);
        try w.writeInt(u16, fields.len, .big);
        for (values) |value| {
            const bytes = value orelse {
                try w.writeInt(i32, -1, .big);
                continue;
            };
            try w.writeInt(u32, @intCast(bytes.len), .big);
            try w.writeAll(bytes);
        }
        try w.writeAll("\x00\x01\x00\x01");
        if (rows) try frame(w, 'D', "P\x00");
        try frame(w, 'E', "\x00\x00\x00\x00\x00");
        try frame(w, 'S', "");
        try w.flush();
    }
    pub fn run(p: *Link, comptime P: type, args: P.Args) !usize {
        try execute(&p.tls.writer, &p.session, P, args, false);
        return finish(&p.tls.reader, &p.session, p.session.in_transaction, true);
    }
    fn finish(r: *Reader, s: *common.Session, tx: bool, comptime count_rows: bool) !usize {
        var count: ?usize = null;
        var rejected: ?anyerror = null;
        while (true) {
            const f = header(r) catch |err| return rejected orelse err;
            switch (f.tag) {
                '1', '2', 'S', 'N', 'T', 'D' => try r.discardAll(f.len),
                'E' => {
                    if (rejected != null) return error.InvalidPacket;
                    rejected = (try rejection(r, f.len, s)).err;
                },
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
                    try ready(r, f.len, s, tx, rejected != null);
                    if (rejected) |err| return err;
                    return count orelse {
                        s.settled = false;
                        return error.InvalidPacket;
                    };
                },
                else => return rejected orelse error.InvalidPacket,
            }
        }
    }
    pub fn control(p: *Link, comptime sql: []const u8, tx: bool) !void {
        try frame(&p.tls.writer, 'Q', sql ++ "\x00");
        try p.tls.writer.flush();
        _ = try finish(&p.tls.reader, &p.session, tx, false);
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
    var text: common.Text = .{ .remaining = &.{} };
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
        /// Receives the server code and message of rejected statements.
        diagnostic: ?*@import("diagnostic.zig") = null,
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
        /// Copy rows and text into caller-owned buffers.
        pub fn fetchInto(self: Self, comptime P: type, args: P.Args, rows: []P.Row, text: []u8) ![]P.Row {
            try self.reserve(P);
            return self.fetchReserved(P, args, rows, text);
        }
        /// Copy all rows and their text into one arena. The caller must deinit the result.
        pub fn fetchAll(self: Self, allocator: std.mem.Allocator, comptime P: type, args: P.Args) !owned.Result(P.Row) {
            return self.collect(allocator, P, args, false);
        }
        /// Copy the first row and skip the rest. The caller must deinit the result even when empty.
        pub fn fetchOne(self: Self, allocator: std.mem.Allocator, comptime P: type, args: P.Args) !owned.Result(P.Row) {
            return self.collect(allocator, P, args, true);
        }
        fn collect(self: Self, allocator: std.mem.Allocator, comptime P: type, args: P.Args, comptime one: bool) !owned.Result(P.Row) {
            try self.reserve(P);
            const p = self.link;
            defer p.gate.unlock(p.io);
            var arena = std.heap.ArenaAllocator.init(allocator);
            errdefer arena.deinit();
            var sink = common.Collect(P.Row, one){ .text = .{ .allocator = arena.allocator() } };
            p.session.diagnostic = self.diagnostic;
            try p.timed(void, Driver.read, .{ p, P, args, &sink });
            return .{ .arena = arena, .rows = sink.rows.items };
        }
        /// Take the gate for one exchange, or fail without sending anything.
        fn reserve(self: Self, comptime P: type) !void {
            if (P.dialect != dialect) @compileError("wrong dialect");
            if (dialect != .postgres) try MySql.requireUtc(P, self.link.utc);
            if (!self.link.gate.tryLock()) return error.ConnectionBusy;
            if (self.link.session.failed and !self.link.broken) {
                self.link.gate.unlock(self.link.io);
                return error.TransactionAborted;
            }
        }
        fn fetchReserved(self: Self, comptime P: type, args: P.Args, rows: []P.Row, text: []u8) ![]P.Row {
            const p = self.link;
            defer p.gate.unlock(p.io);
            var sink = common.Into(P.Row){ .rows = rows, .text = .{ .remaining = text } };
            p.session.diagnostic = self.diagnostic;
            try p.timed(void, Driver.read, .{ p, P, args, &sink });
            return rows[0..sink.count];
        }
        pub const PoolConfig = Config;
        pub fn healthy(self: Self) bool {
            if (!self.link.gate.tryLock()) return false;
            defer self.link.gate.unlock(self.link.io);
            if (self.link.broken or self.link.session.in_transaction) return false;
            self.restore(Driver.ping, .{self.link}) catch return false;
            return true;
        }
        pub fn resetSession(self: Self, c: Config) !void {
            if (!self.link.gate.tryLock()) return error.ConnectionBusy;
            defer self.link.gate.unlock(self.link.io);
            if (self.link.broken or self.link.session.in_transaction) return error.ResetFailed;
            try self.restore(Driver.reset, .{ self.link, c });
        }
        /// Run a command that must leave the session clean. Any failure closes
        /// it, even a rejection that was read to its end.
        fn restore(self: Self, comptime operation: anytype, args: anytype) !void {
            errdefer self.link.abort();
            try self.link.timed(void, operation, args);
        }
        /// A session with an open transaction must not survive, because the
        /// next BEGIN would commit it on MySQL and MariaDB.
        fn rollback(self: Self) !void {
            return self.restore(Driver.control, .{ self.link, "ROLLBACK", false });
        }
        pub fn run(self: Self, comptime P: type, args: P.Args) !usize {
            if (P.dialect != dialect or P.Row != void) @compileError("expected a matching write plan");
            switch (comptime orm.statementKind(P)) {
                .insert, .update, .delete => {},
                else => @compileError("expected INSERT, UPDATE or DELETE"),
            }
            try self.reserve(P);
            defer self.link.gate.unlock(self.link.io);
            self.link.session.diagnostic = self.diagnostic;
            return self.link.timed(usize, Driver.run, .{ self.link, P, args });
        }
        pub fn transaction(self: Self, context: anytype, comptime callback: anytype) !void {
            const p = self.link;
            {
                if (!p.gate.tryLock()) return error.ConnectionBusy;
                defer p.gate.unlock(p.io);
                if (p.broken) return error.ConnectionLost;
                if (p.session.in_transaction) return error.NestedTransaction;
                p.session.diagnostic = self.diagnostic;
                try p.timed(void, Driver.control, .{ p, "BEGIN", true });
                p.session.in_transaction = true;
            }
            const result = callback(self, context);
            p.gate.lockUncancelable(p.io);
            defer p.gate.unlock(p.io);
            defer {
                p.session.in_transaction = false;
                p.session.failed = false;
            }
            result catch |err| {
                if (!p.broken) self.rollback() catch return error.RollbackFailed;
                return err;
            };
            if (p.broken) return error.TransactionAborted;
            if (p.session.failed) {
                // The callback swallowed a rejected statement. Never commit the rest.
                self.rollback() catch return error.RollbackFailed;
                return error.TransactionAborted;
            }
            p.session.diagnostic = self.diagnostic;
            p.timed(void, Driver.control, .{ p, "COMMIT", false }) catch |err| {
                if (p.broken) return error.CommitOutcomeUnknown;
                // PostgreSQL has already ended the transaction here.
                if (dialect != .postgres) self.rollback() catch return error.CommitOutcomeUnknown;
                return if (err == error.ServerError) error.TransactionAborted else err;
            };
        }
        pub fn fetchAsync(self: Self, comptime P: type, args: P.Args, rows: []P.Row, text: []u8) !Io.Future(anyerror![]P.Row) {
            const Task = struct {
                fn run(client: Self, params: P.Args, out: []P.Row, buf: []u8) anyerror![]P.Row {
                    return client.fetchReserved(P, params, out, buf);
                }
            };
            try self.reserve(P);
            const p = self.link;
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
    var text: common.Text = .{ .remaining = &.{} };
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
    link.session = .{};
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

const TestRow = struct { id: i64, name: []const u8 };
fn testReply(comptime parts: []const []const u8) []const u8 {
    comptime var out: []const u8 = "";
    inline for (parts) |part| out = out ++ part[0..1] ++ &std.mem.toBytes(std.mem.nativeToBig(u32, part.len + 3)) ++ part[1..];
    return out;
}
const test_description = "T\x00\x02id\x00" ++ "\x00\x00\x00\x00\x00\x00" ++ "\x00\x00\x00\x14" ++ "\x00\x08\xff\xff\xff\xff\x00\x01" ++
    "name\x00" ++ "\x00\x00\x00\x00\x00\x00" ++ "\x00\x00\x00\x19" ++ "\xff\xff\xff\xff\xff\xff\x00\x01";
const test_row = "D\x00\x02\x00\x00\x00\x08\x00\x00\x00\x00\x00\x00\x00\x07\x00\x00\x00\x02hi";
fn testReceive(s: *common.Session, reply: []const u8, text: []u8, rest: []const u8) !usize {
    var rows: [2]TestRow = undefined;
    var sink = common.Into(TestRow){ .rows = &rows, .text = .{ .remaining = text } };
    var r = Reader.fixed(reply);
    const result = Postgres.receive(&r, s, TestRow, &sink);
    try std.testing.expectEqualStrings(rest, r.buffered());
    try result;
    return sink.count;
}

test "PostgreSQL responses settle only at ReadyForQuery" {
    const t = std.testing;
    var text: [8]u8 = undefined;
    var s: common.Session = .{};
    const good = comptime testReply(&.{ "1", "2", test_description, test_row, test_row, "CSELECT 2\x00", "ZI" });
    try t.expectEqual(2, try testReceive(&s, good ++ "next", &text, "next"));
    try t.expect(s.settled);
    // The second row does not fit. The reader still reaches the next response.
    s = .{};
    try t.expectError(error.TextBufferTooSmall, testReceive(&s, good ++ "next", text[0..3], "next"));
    try t.expect(s.settled and !s.failed);
    // Cut off after the local error.
    s = .{};
    try t.expectError(error.TextBufferTooSmall, testReceive(&s, good[0 .. good.len - 6], text[0..3], ""));
    try t.expect(!s.settled);
    // The server fails after one row.
    var detail: orm.Diagnostic = .{};
    const failure = "ESERROR\x00C23505\x00Mduplicate\x00\x00";
    s = .{ .in_transaction = true, .diagnostic = &detail };
    try t.expectError(error.UniqueViolation, testReceive(&s, comptime testReply(&.{ test_description, test_row, failure, "ZE" }), &text, ""));
    try t.expect(s.settled and s.failed);
    try t.expectEqualStrings("duplicate", detail.message());
    try t.expectEqualStrings("23505", &detail.code.?.postgres);
    // A transaction that ended without our command is not trusted.
    s = .{ .in_transaction = true };
    try t.expectError(error.InvalidTransactionState, testReceive(&s, comptime testReply(&.{ failure, "ZI" }), &text, ""));
    try t.expect(!s.settled);
    // The server closes after a fatal error.
    s = .{};
    try t.expectError(error.ConnectionLost, testReceive(&s, comptime testReply(&.{"ESFATAL\x00C57P01\x00Mbye\x00\x00"}), &text, ""));
    try t.expect(!s.settled);
}

test "PostgreSQL sends nothing when an argument is invalid" {
    const t = std.testing;
    const Items = orm.Model("items", struct { id: i64, name: []const u8 });
    var buffer: [256]u8 = undefined;
    var w = Writer.fixed(&buffer);
    var s: common.Session = .{};
    try t.expectError(error.InvalidText, Postgres.execute(&w, &s, Items.insert(.postgres), .{ 1, "a\x00b" }, false));
    try t.expect(s.settled);
    try t.expectEqual(0, w.end);
    try Postgres.execute(&w, &s, Items.insert(.postgres), .{ 1, "ab" }, false);
    // Each frame's length must land exactly on the next tag.
    var r = Reader.fixed(w.buffered());
    for ("PBES") |tag| {
        const p = try header(&r);
        try t.expectEqual(tag, p.tag);
        try r.discardAll(p.len);
    }
    try t.expectEqual(0, r.bufferedLen());
}
