//! Shared conventions for the Unix socket and TLS clients.
const std = @import("std");

/// Io.concurrent needs a concrete call signature. Capture the plan in the
/// task type so only runtime arguments cross the task boundary.
pub fn fetchAsync(io: std.Io, db: anytype, comptime Plan: type, args: Plan.Args, rows: []Plan.Row, text: []u8) !std.Io.Future(anyerror![]Plan.Row) {
    const Task = struct {
        fn run(client: @TypeOf(db), params: Plan.Args, out: []Plan.Row, buf: []u8) anyerror![]Plan.Row {
            return client.fetchInto(Plan, params, out, buf);
        }
    };
    return io.concurrent(Task.run, .{ db, args, rows, text });
}

const Reader = std.Io.Reader;

/// State of one connection between exchanges.
pub const Session = struct {
    in_transaction: bool = false,
    /// The server rejected a statement in this transaction. Only ROLLBACK may follow.
    failed: bool = false,
    /// Nothing of the last exchange is left unread, so an error keeps the connection.
    settled: bool = false,
    diagnostic: ?*@import("diagnostic.zig") = null,
};

/// Unread rows to skip after a local error. Beyond this a reconnect is cheaper.
pub const skip_limit = 1 << 20;

/// Errors that leave the position in the stream unknown.
pub fn fatal(err: anyerror) bool {
    return switch (err) {
        error.InvalidPacket, error.InvalidSequence, error.EndOfStream, error.ReadFailed, error.WriteFailed, error.StreamTooLong, error.Canceled => true,
        else => false,
    };
}

/// Longest message parsed from the connection buffer in place.
pub fn inPlace(r: *Reader) usize {
    return @min(r.buffer.len, 32768);
}

/// Run parse on exactly len bytes. Unless the error is fatal, the reader stops
/// at the end of the message whether or not parse succeeds.
pub fn message(comptime T: type, r: *Reader, len: usize, comptime parse: anytype, args: anytype) !T {
    if (len <= inPlace(r)) {
        var body = Reader.fixed(try r.take(len));
        const value: T = try @call(.auto, parse, .{&body} ++ args);
        if (body.bufferedLen() != 0) return error.InvalidPacket;
        return value;
    }
    var buffer: [4096]u8 = undefined;
    var body = r.limited(.limited(len), &buffer);
    const value: T = @call(.auto, parse, .{&body.interface} ++ args) catch |err| {
        if (!fatal(err)) try r.discardAll(body.remaining.toInt().?);
        return err;
    };
    if (body.interface.bufferedLen() != 0 or body.remaining != .nothing) return error.InvalidPacket;
    return value;
}

/// Caller-owned text storage.
pub const Text = struct {
    remaining: []u8,
    pub fn reserve(self: *Text, n: usize) error{TextBufferTooSmall}![]u8 {
        if (n > self.remaining.len) return error.TextBufferTooSmall;
        defer self.remaining = self.remaining[n..];
        return self.remaining[0..n];
    }
};
const Arena = struct {
    allocator: std.mem.Allocator,
    pub fn reserve(self: *Arena, n: usize) error{OutOfMemory}![]u8 {
        return self.allocator.alloc(u8, n);
    }
};

/// Rows and text in caller-owned buffers.
pub fn Into(comptime Row: type) type {
    return struct {
        rows: []Row,
        count: usize = 0,
        text: Text,
        /// Null skips the row.
        pub fn next(self: *@This()) error{RowBufferTooSmall}!?*Row {
            if (self.count == self.rows.len) return error.RowBufferTooSmall;
            defer self.count += 1;
            return &self.rows[self.count];
        }
    };
}
/// Rows and text in one arena, optionally only the first row.
pub fn Collect(comptime Row: type, comptime one: bool) type {
    return struct {
        rows: std.ArrayList(Row) = .empty,
        text: Arena,
        pub fn next(self: *@This()) error{OutOfMemory}!?*Row {
            if (one) {
                if (self.rows.items.len == 1) return null;
                try self.rows.ensureTotalCapacityPrecise(self.text.allocator, 1);
            }
            return try self.rows.addOne(self.text.allocator);
        }
    };
}

/// Skips the rest of a result after its first local error.
pub const Skip = struct {
    first: ?anyerror = null,
    left: usize = skip_limit,
    pub fn note(self: *Skip, err: anyerror) !void {
        if (fatal(err)) return self.first orelse err;
        if (self.first == null) self.first = err;
    }
    pub fn discard(self: *Skip, r: *Reader, n: usize) !void {
        if (self.first) |err| {
            if (n > self.left) return err;
            self.left -= n;
        }
        try r.discardAll(n);
    }
};

/// SELECT plans, and PostgreSQL writes with RETURNING.
pub fn requireRows(comptime P: type) void {
    if (comptime std.mem.startsWith(u8, P.sql, "SELECT ")) return;
    switch (comptime @import("sql.zig").statementKind(P)) {
        .insert, .update, .delete => if (P.dialect == .postgres and P.Row != void) return,
        else => {},
    }
    @compileError("expected SELECT or RETURNING");
}

test "a message ends at its boundary after a local error" {
    const t = std.testing;
    const Parse = struct {
        fn short(r: *Reader) !u8 {
            const first = try r.takeByte();
            return if (first == 'x') error.ColumnType else first;
        }
        fn all(r: *Reader, out: []u8) !void {
            try r.readSliceAll(out);
        }
    };
    var input = Reader.fixed("xyznext");
    try t.expectError(error.ColumnType, message(u8, &input, 3, Parse.short, .{}));
    try t.expectEqualStrings("next", input.buffered());
    // Trailing bytes mean the message was not understood.
    input = Reader.fixed("ab");
    try t.expectError(error.InvalidPacket, message(u8, &input, 2, Parse.short, .{}));

    // Longer than the connection buffer.
    const long = try t.allocator.alloc(u8, 40_004);
    defer t.allocator.free(long);
    @memset(long, 'x');
    @memcpy(long[40_000..], "next");
    const out = try t.allocator.alloc(u8, 40_000);
    defer t.allocator.free(out);
    input = Reader.fixed(long);
    try message(void, &input, 40_000, Parse.all, .{out});
    try t.expectEqualSlices(u8, long[0..40_000], out);
    try t.expectEqualStrings("next", input.buffered());
    input = Reader.fixed(long);
    try t.expectError(error.ColumnType, message(u8, &input, 40_000, Parse.short, .{}));
    try t.expectEqualStrings("next", input.buffered());
}
