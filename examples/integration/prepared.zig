const std = @import("std");
const orm = @import("orm");
const Items = orm.Model("order", struct { id: i64, select: []const u8, score: ?i64 });

// Emit a fixed test fixture. Runtime data belongs in bind variables.
pub fn write(io: std.Io, comptime d: orm.Dialect) !void {
    const sql = comptime "CREATE TEMPORARY TABLE `order` (id BIGINT PRIMARY KEY, `select` TEXT, score BIGINT);\n" ++
        "SET @id=7,@name='O''Brien',@missing=NULL,@score=42,@replacement='updated';\n" ++
        "PREPARE ins FROM '" ++ Items.insert(d).sql ++ "'; EXECUTE ins USING @id,@name,@missing;\n" ++
        "PREPARE lookup FROM '" ++ Items.select(d, &.{ .select, .score }, .id).sql ++ "'; EXECUTE lookup USING @id;\n" ++
        "PREPARE up FROM '" ++ Items.onDuplicateUpdate(d, .select).sql ++ "'; EXECUTE up USING @id,@name,@score,@replacement; EXECUTE lookup USING @id;\n" ++
        "PREPARE change_row FROM '" ++ Items.update(d, .score, .id).sql ++ "'; EXECUTE change_row USING @score,@id; EXECUTE lookup USING @id;\n" ++
        "PREPARE del FROM '" ++ Items.delete(d, .id).sql ++ "'; EXECUTE del USING @id;\n" ++
        "PREPARE totals FROM '" ++ Items.count(d, .{}).sql ++ "'; EXECUTE totals;\n";
    try std.Io.File.stdout().writeStreamingAll(io, sql);
}
