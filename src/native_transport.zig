//! Stable storage for TLS and both layers of stream buffers.
const std = @import("std");
const Io = std.Io;
const Tls = @import("vendor/tls_client.zig");
const Link = @This();
const Session = @import("native_common.zig").Session;
// One server-side read statement per MySQL-family TLS session.
pub const ReadStatement = struct { sql: []const u8, id: [4]u8, params: usize, columns: usize };
pub const Config = struct {
    io: Io,
    allocator: std.mem.Allocator,
    host: []const u8,
    port: u16,
    user: []const u8,
    database: []const u8,
    password: []const u8 = "",
    iam: ?@import("native_iam.zig") = null,
    identity: ?@import("native_identity.zig") = null,
    /// Set MySQL and MariaDB sessions to UTC. Timestamp fields require it there.
    utc: bool = false,
    /// Deadline per SQL exchange, independent of the checkout wait. Zero disables it.
    query_timeout_ms: u32 = 0,
    /// Absolute PEM path. Defaults to the system trust store.
    ca_file: ?[]const u8 = null,
    /// Optional numeric destination. TLS always verifies host.
    address: ?[]const u8 = null,
};
stream: Io.net.Stream,
io: Io,
allocator: std.mem.Allocator,
raw_r: Io.net.Stream.Reader,
raw_w: Io.net.Stream.Writer,
tls: Tls,
rx: [32768]u8,
tx: [32768]u8,
plain_in: [65536]u8,
plain_out: [16384]u8,
query_timeout_ms: u32,
utc: bool,
gate: Io.Mutex = .init,
read_statement: ?ReadStatement = null,
broken: bool = false,
session: Session = .{},

pub fn validate(c: Config) !void {
    for ([_][]const u8{ c.host, c.user, c.database }) |v| if (v.len == 0 or std.mem.findScalar(u8, v, 0) != null) return error.InvalidConfig;
    if ((c.identity == null and c.iam == null and c.password.len == 0) or (c.iam != null and c.password.len != 0) or std.mem.findScalar(u8, c.password, 0) != null) return error.InvalidConfig;
    if (c.port == 0) return error.InvalidConfig;
    try Io.net.HostName.validate(c.host);
}
pub fn connect(c: Config) !*Link {
    const host = try Io.net.HostName.init(c.host);
    const p = try c.allocator.create(Link);
    errdefer c.allocator.destroy(p);
    p.io = c.io;
    p.allocator = c.allocator;
    p.query_timeout_ms = c.query_timeout_ms;
    p.utc = c.utc;
    p.gate = .init;
    p.read_statement = null;
    p.broken = false;
    p.session = .{};
    const options: Io.net.IpAddress.ConnectOptions = .{ .mode = .stream };
    p.stream = if (c.address) |ip| try (try Io.net.IpAddress.parse(ip, c.port)).connect(c.io, options) else try host.connect(c.io, c.port, options);
    p.raw_r = p.stream.reader(c.io, &p.rx);
    p.raw_w = p.stream.writer(c.io, &p.tx);
    return p;
}
pub fn upgrade(p: *Link, c: Config) !void {
    if (p.raw_r.interface.bufferedLen() != 0) return error.UnexpectedPlaintext;
    const now = Io.Timestamp.now(c.io, .real);
    var roots: std.crypto.Certificate.Bundle = .empty;
    defer roots.deinit(c.allocator);
    if (c.ca_file) |path| {
        if (!std.fs.path.isAbsolute(path)) return error.InvalidCaPath;
        try roots.addCertsFromFilePathAbsolute(c.allocator, c.io, now, path);
        if (roots.map.count() == 0) return error.EmptyCa;
    } else try roots.rescan(c.allocator, c.io, now);
    var lock: Io.RwLock = .init;
    var entropy: [Tls.Options.entropy_len]u8 = undefined;
    defer std.crypto.secureZero(u8, &entropy);
    try c.io.randomSecure(&entropy);
    p.tls = try Tls.init(&p.raw_r.interface, &p.raw_w.interface, .{
        .identity = c.identity,
        .entropy = &entropy,
        .realtime_now = now,
        .host = .{ .explicit = c.host },
        .ca = .{ .bundle = .{ .gpa = c.allocator, .io = c.io, .lock = &lock, .bundle = &roots } },
        .read_buffer = &p.plain_in,
        .write_buffer = &p.plain_out,
    });
}
/// Drop a stream on partial replies. Disconnect rolls back open transactions.
pub fn abort(p: *Link) void {
    if (!p.broken) p.stream.close(p.io);
    p.broken = true;
}
pub fn close(p: *Link) void {
    // A scheduled fetch reserves the gate before its worker starts.
    p.gate.lockUncancelable(p.io);
    const a = p.allocator;
    p.abort();
    std.crypto.secureZero(u8, std.mem.asBytes(p));
    a.destroy(p);
}

// Only the caller closes the socket, after joining the timer. This prevents
// a late shutdown from affecting a newly opened connection reusing its fd.
fn interrupt(io: Io, stream: Io.net.Stream, deadline: Io.Timeout) bool {
    deadline.sleep(io) catch return false;
    stream.shutdown(io, .both) catch {};
    return true;
}
pub fn timed(p: *Link, comptime Result: type, comptime operation: anytype, args: anytype) anyerror!Result {
    // The link outlives the caller's diagnostic.
    defer p.session.diagnostic = null;
    if (p.broken) return error.ConnectionLost;
    // A failed exchange (including a health probe) may leave unread bytes. Keep
    // the stream only if the operation reached the end of the response.
    // Join the timer before aborting so it cannot shut down a reused fd.
    p.session.settled = false;
    errdefer if (!p.session.settled) p.abort();
    if (p.query_timeout_ms == 0) return @call(.auto, operation, args);
    const timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(p.query_timeout_ms) } };
    var timer = try p.io.concurrent(interrupt, .{ p.io, p.stream, timeout.toDeadline(p.io) });
    const result = @call(.auto, operation, args);
    if (timer.cancel(p.io)) {
        p.session.settled = false;
        return error.QueryTimeout;
    }
    return result;
}
