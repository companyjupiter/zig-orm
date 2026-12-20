// Local RESP2 adapter. Each operation owns one short-lived socket.
const std = @import("std");
const Redis = @This();
io: std.Io,
address: std.Io.net.UnixAddress,

/// The socket path must outlive this client.
pub fn init(io: std.Io, path: []const u8) !Redis {
    if (path.len == 0 or std.mem.findScalar(u8, path, 0) != null) return error.InvalidSocketPath;
    return .{ .io = io, .address = try .init(path) };
}
pub const Entry = struct { key: []const u8, value: []const u8 };
const Payload = union(enum) { args: []const []const u8, entries: []const Entry };

fn bulk(w: *std.Io.Writer, bytes: []const u8) !void {
    try w.print("${d}\r\n", .{bytes.len});
    try w.writeAll(bytes);
    try w.writeAll("\r\n");
}
fn encode(w: *std.Io.Writer, command: []const u8, payload: Payload) !void {
    const count = switch (payload) {
        .args => |args| args.len,
        .entries => |entries| entries.len * 2,
    };
    try w.print("*{d}\r\n", .{count + 1});
    try bulk(w, command);
    switch (payload) {
        .args => |args| for (args) |arg| try bulk(w, arg),
        .entries => |entries| for (entries) |entry| {
            try bulk(w, entry.key);
            try bulk(w, entry.value);
        },
    }
}
fn send(self: Redis, comptime command: []const u8, args: []const []const u8) !std.Io.net.Stream {
    return self.request(command, .{ .args = args });
}
fn request(self: Redis, command: []const u8, payload: Payload) !std.Io.net.Stream {
    const stream = try self.address.connect(self.io);
    errdefer stream.close(self.io);
    var buf: [512]u8 = undefined;
    var out = stream.writer(self.io, &buf);
    try encode(&out.interface, command, payload);
    try out.interface.flush();
    return stream;
}
fn header(reader: *std.Io.Reader) ![]const u8 {
    const line = try reader.takeDelimiterInclusive('\n');
    if (line.len < 3 or line[line.len - 2] != '\r') return error.InvalidResponse;
    if (line[0] == '-') return error.RedisError;
    return line[0 .. line.len - 2];
}
pub const SetOptions = struct {
    condition: enum { always, if_absent, if_present } = .always,
    expiry: union(enum) { persistent, keep, milliseconds: u32 } = .persistent,
};

pub fn set(self: Redis, key: []const u8, value: []const u8) !void {
    _ = try self.setWith(key, value, .{});
}

/// One atomic SET. False means the key condition was not satisfied.
pub fn setWith(self: Redis, key: []const u8, value: []const u8, options: SetOptions) !bool {
    var args = [_][]const u8{ key, value, undefined, undefined, undefined };
    var n: usize = 2;
    if (options.condition != .always) {
        args[n] = if (options.condition == .if_absent) "NX" else "XX";
        n += 1;
    }
    var digits: [10]u8 = undefined;
    switch (options.expiry) {
        .persistent => {},
        .keep => {
            args[n] = "KEEPTTL";
            n += 1;
        },
        .milliseconds => |ms| {
            if (ms == 0) return error.InvalidExpiry;
            args[n] = "PX";
            args[n + 1] = try std.fmt.bufPrint(&digits, "{d}", .{ms});
            n += 2;
        },
    }
    const stream = try self.send("SET", args[0..n]);
    defer stream.close(self.io);
    var buf: [512]u8 = undefined;
    var input = stream.reader(self.io, &buf);
    const reply = try header(&input.interface);
    if (std.mem.eql(u8, reply, "+OK")) return true;
    if (options.condition != .always and std.mem.eql(u8, reply, "$-1")) return false;
    return error.InvalidResponse;
}

pub const Lifetime = union(enum) { missing, persistent, milliseconds: u64 };
fn parseLifetime(line: []const u8) !Lifetime {
    if (std.mem.eql(u8, line, ":-2")) return .missing;
    if (std.mem.eql(u8, line, ":-1")) return .persistent;
    if (line.len < 2 or line[0] != ':') return error.InvalidResponse;
    for (line[1..]) |c| if (!std.ascii.isDigit(c)) return error.InvalidResponse;
    return .{ .milliseconds = std.fmt.parseInt(u63, line[1..], 10) catch return error.InvalidResponse };
}
pub fn ttl(self: Redis, key: []const u8) !Lifetime {
    const stream = try self.send("PTTL", &.{key});
    defer stream.close(self.io);
    var buf: [512]u8 = undefined;
    var input = stream.reader(self.io, &buf);
    return parseLifetime(try header(&input.interface));
}
test "PTTL distinguishes zero remaining from missing and persistent" {
    try std.testing.expect((try parseLifetime(":-2")) == .missing);
    try std.testing.expect((try parseLifetime(":-1")) == .persistent);
    try std.testing.expectEqual(0, (try parseLifetime(":0")).milliseconds);
    for ([_][]const u8{ ":-3", ":1_2", "$5", ":", ":9223372036854775808" }) |line| try std.testing.expectError(error.InvalidResponse, parseLifetime(line));
}
fn length(line: []const u8, marker: u8) !usize {
    if (line.len < 2 or line[0] != marker) return error.InvalidResponse;
    for (line[1..]) |c| if (!std.ascii.isDigit(c)) return error.InvalidResponse;
    return std.fmt.parseInt(usize, line[1..], 10) catch return error.InvalidResponse;
}
fn readBulk(reader: *std.Io.Reader, storage: []u8) !?[]const u8 {
    const line = try header(reader);
    if (std.mem.eql(u8, line, "$-1")) return null;
    const n = try length(line, '$');
    if (n > storage.len) return error.BufferTooSmall;
    try reader.readSliceAll(storage[0..n]);
    if (try reader.takeByte() != '\r' or try reader.takeByte() != '\n') return error.InvalidResponse;
    return storage[0..n];
}
pub fn get(self: Redis, key: []const u8, storage: []u8) !?[]const u8 {
    const stream = try self.send("GET", &.{key});
    defer stream.close(self.io);
    var buf: [512]u8 = undefined;
    var input = stream.reader(self.io, &buf);
    return readBulk(&input.interface, storage);
}
pub fn delete(self: Redis, key: []const u8) !bool {
    const stream = try self.send("DEL", &.{key});
    defer stream.close(self.io);
    var buf: [512]u8 = undefined;
    var input = stream.reader(self.io, &buf);
    const line = try header(&input.interface);
    if (std.mem.eql(u8, line, ":1")) return true;
    if (std.mem.eql(u8, line, ":0")) return false;
    return error.InvalidResponse;
}
test "bulk responses reject invalid lengths and broken framing" {
    var buf: [8]u8 = undefined;
    for ([_][]const u8{ "$-2\r\n", "$1\r\nx!!", "$1_2\r\n", "$3\n", "*0\r\n" }) |bad| {
        var r = std.Io.Reader.fixed(bad);
        try std.testing.expectError(error.InvalidResponse, readBulk(&r, &buf));
    }
    var truncated = std.Io.Reader.fixed("$4\r\nab");
    try std.testing.expectError(error.EndOfStream, readBulk(&truncated, &buf));
}

/// MGET returns one optional slice per key, preserving order and duplicates.
/// Values borrow storage. Discard both buffers after any error.
pub fn getMany(self: Redis, keys: []const []const u8, values: []?[]const u8, storage: []u8) !void {
    if (keys.len != values.len) return error.ResultCountMismatch;
    if (keys.len == 0) return;
    const stream = try self.send("MGET", keys);
    defer stream.close(self.io);
    var buf: [512]u8 = undefined;
    var input = stream.reader(self.io, &buf);
    try readMany(&input.interface, values, storage);
}
fn readMany(reader: *std.Io.Reader, values: []?[]const u8, storage: []u8) !void {
    const n = try length(try header(reader), '*');
    if (n != values.len) return error.ResultCountMismatch;
    var used: usize = 0;
    for (values) |*dest| {
        dest.* = try readBulk(reader, storage[used..]);
        if (dest.*) |value| used += value.len;
    }
}
test "MGET preserves binary values and validates count and aggregate capacity" {
    const data = "*3\r\n$2\r\na\x00\r\n$-1\r\n$1\r\nb\r\n";
    var buf: [3]u8 = undefined;
    var values: [3]?[]const u8 = undefined;
    var r = std.Io.Reader.fixed(data);
    try readMany(&r, &values, &buf);
    try std.testing.expectEqualStrings("a\x00", values[0].?);
    try std.testing.expect(values[1] == null);
    try std.testing.expectEqualStrings("b", values[2].?);
    try std.testing.expect(values[2].?.ptr == buf[2..].ptr);
    r = std.Io.Reader.fixed(data);
    try std.testing.expectError(error.BufferTooSmall, readMany(&r, &values, buf[0..2]));
    r = std.Io.Reader.fixed(data);
    try std.testing.expectError(error.ResultCountMismatch, readMany(&r, values[0..1], &buf));
    r = std.Io.Reader.fixed("*-1\r\n");
    try std.testing.expectError(error.InvalidResponse, readMany(&r, &values, &buf));
}

/// One atomic MSET or MSETNX. In if_absent mode every key must be absent.
pub fn setMany(self: Redis, entries: []const Entry, mode: enum { always, if_absent }) !bool {
    if (entries.len == 0) return error.EmptyBatch;
    const stream = try self.request(if (mode == .always) "MSET" else "MSETNX", .{ .entries = entries });
    defer stream.close(self.io);
    var buf: [512]u8 = undefined;
    var input = stream.reader(self.io, &buf);
    const reply = try header(&input.interface);
    if (std.mem.eql(u8, reply, if (mode == .always) "+OK" else ":1")) return true;
    if (mode == .if_absent and std.mem.eql(u8, reply, ":0")) return false;
    return error.InvalidResponse;
}

test "MSET uses byte lengths for binary keys, empty values and embedded CRLF" {
    var buffer: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try encode(&writer, "MSET", .{ .entries = &.{ .{ .key = "k\x00", .value = "" }, .{ .key = "별", .value = "a\r\nb" } } });
    try std.testing.expectEqualStrings("*5\r\n$4\r\nMSET\r\n$2\r\nk\x00\r\n$0\r\n\r\n$3\r\n별\r\n$4\r\na\r\nb\r\n", writer.buffered());
}

fn parseCounter(line: []const u8) !i64 {
    if (line.len < 2 or line[0] != ':') return error.InvalidResponse;
    const digits = if (line[1] == '-') line[2..] else line[1..];
    if (digits.len == 0) return error.InvalidResponse;
    for (digits) |ch| if (!std.ascii.isDigit(ch)) return error.InvalidResponse;
    return std.fmt.parseInt(i64, line[1..], 10) catch return error.InvalidResponse;
}

/// Apply one signed INCRBY and return the new value. Never replay on a lost reply.
pub fn incrementBy(self: Redis, key: []const u8, delta: i64) !i64 {
    var digits: [20]u8 = undefined;
    const amount = try std.fmt.bufPrint(&digits, "{d}", .{delta});
    const stream = try self.send("INCRBY", &.{ key, amount });
    defer stream.close(self.io);
    var buf: [512]u8 = undefined;
    var input = stream.reader(self.io, &buf);
    return parseCounter(try header(&input.interface));
}

test "Redis signed counters accept both limits and reject malformed replies" {
    try std.testing.expectEqual(std.math.minInt(i64), try parseCounter(":-9223372036854775808"));
    try std.testing.expectEqual(std.math.maxInt(i64), try parseCounter(":9223372036854775807"));
    for ([_][]const u8{ "", ":", ":-", ":1_0", "$5", ":9223372036854775808", ":-9223372036854775809" }) |bad|
        try std.testing.expectError(error.InvalidResponse, parseCounter(bad));
}
