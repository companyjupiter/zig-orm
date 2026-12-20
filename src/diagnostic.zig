// Caller-owned snapshot. Never retain a pointer into a driver result.
const Diagnostic = @This();
pub const Code = union(enum) {
    sqlite: c_int,
    postgres: [5]u8,
    mysql: c_uint,
    duckdb: c_int,
};
code: ?Code = null,
buffer: [512]u8 = @splat(0),
len: usize = 0,
truncated: bool = false,

/// Clear a previous driver failure before starting another operation.
pub fn clear(self: *Diagnostic) void {
    self.* = .{};
}

pub fn message(self: *const Diagnostic) []const u8 {
    return self.buffer[0..self.len];
}

pub fn record(dest: ?*Diagnostic, code: ?Code, text: []const u8) void {
    const self = dest orelse return;
    self.code = code;
    self.len = @min(text.len, self.buffer.len);
    self.truncated = self.len < text.len;
    @memcpy(self.buffer[0..self.len], text[0..self.len]);
}

test "diagnostic bounds and replaces messages" {
    const t = @import("std").testing;
    var d: Diagnostic = .{};
    record(&d, null, &@as([513]u8, @splat(97)));
    try t.expect(d.truncated and d.message().len == 512);
    record(&d, .{ .sqlite = 1 }, "new");
    try t.expect(!d.truncated);
    try t.expectEqualStrings("new", d.message());
}
