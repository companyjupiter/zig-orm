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
fn send(self: Redis, args: []const []const u8) !std.Io.net.Stream {
    const stream = try self.address.connect(self.io);
    errdefer stream.close(self.io);
    var buf: [512]u8 = undefined;
    var out = stream.writer(self.io, &buf);
    const w = &out.interface;
    try w.print("*{d}\r\n", .{args.len});
    for (args) |arg| {
        try w.print("${d}\r\n", .{arg.len});
        try w.writeAll(arg);
        try w.writeAll("\r\n");
    }
    try w.flush();
    return stream;
}
fn header(reader: *std.Io.Reader) ![]const u8 {
    const line = try reader.takeDelimiterInclusive('\n');
    if (line.len < 3 or line[line.len - 2] != '\r') return error.InvalidResponse;
    if (line[0] == '-') return error.RedisError;
    return line[0 .. line.len - 2];
}
pub fn set(self: Redis, key: []const u8, value: []const u8) !void {
    const stream = try self.send(&.{ "SET", key, value });
    defer stream.close(self.io);
    var buf: [512]u8 = undefined;
    var input = stream.reader(self.io, &buf);
    if (!std.mem.eql(u8, try header(&input.interface), "+OK")) return error.InvalidResponse;
}
fn readBulk(reader: *std.Io.Reader, storage: []u8) !?[]const u8 {
    const line = try header(reader);
    if (std.mem.eql(u8, line, "$-1")) return null;
    if (line[0] != '$' or line.len < 2) return error.InvalidResponse;
    for (line[1..]) |c| if (!std.ascii.isDigit(c)) return error.InvalidResponse;
    const n = std.fmt.parseInt(usize, line[1..], 10) catch return error.InvalidResponse;
    if (n > storage.len) return error.BufferTooSmall;
    try reader.readSliceAll(storage[0..n]);
    if (try reader.takeByte() != '\r' or try reader.takeByte() != '\n') return error.InvalidResponse;
    return storage[0..n];
}
pub fn get(self: Redis, key: []const u8, storage: []u8) !?[]const u8 {
    const stream = try self.send(&.{ "GET", key });
    defer stream.close(self.io);
    var buf: [512]u8 = undefined;
    var input = stream.reader(self.io, &buf);
    return readBulk(&input.interface, storage);
}
pub fn delete(self: Redis, key: []const u8) !bool {
    const stream = try self.send(&.{ "DEL", key });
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
