const std = @import("std");

pub fn verify(db: anytype, comptime P: type, args: P.Args, name: []const u8) !void {
    var storage: [16384]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&storage);
    var result = try db.fetchAll(fba.allocator(), P, args);
    const high = fba.end_index;
    try std.testing.expect(high > 0);
    try std.testing.expectEqualStrings(name, result.rows[0].name);
    result.deinit();

    var rows: [1]P.Row = undefined;
    var bytes: [128]u8 = undefined;
    try std.testing.expectError(error.RowBufferTooSmall, db.fetchInto(P, args, rows[0..0], &bytes));
    try std.testing.expectError(error.TextBufferTooSmall, db.fetchInto(P, args, &rows, bytes[0..0]));
    const got = try db.fetchInto(P, args, &rows, &bytes);
    try std.testing.expectEqual(1, got.len);
    try std.testing.expectEqualStrings(name, got[0].name);
    try std.testing.expect(got[0].name.ptr == bytes[0..].ptr);
    if (@hasDecl(@TypeOf(db), "fetchWithScratch")) {
        var scratch: [2048]u8 align(16) = undefined;
        try std.testing.expectError(error.ScratchTooSmall, db.fetchWithScratch(P, args, &rows, &bytes, scratch[0..1]));
        const buffered = try db.fetchWithScratch(P, args, &rows, &bytes, &scratch);
        try std.testing.expectEqualStrings(name, buffered[0].name);
    }
    std.debug.print("Zig result storage {s} fetchAll={d} allocator bytes fetchInto=0 allocator bytes, {d} text bytes copied\n", .{ @tagName(P.dialect), high, name.len });
}
