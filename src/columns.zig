const std = @import("std");

pub fn compare(comptime Model: type, comptime dialect: @import("root.zig").Dialect, rows: anytype) !void {
    const names = comptime std.meta.fieldNames(Model.Row);
    var seen: [names.len]bool = @splat(false);
    var any = false;
    while (try rows.next()) |col| {
        any = true;
        inline for (names, 0..) |name, i| {
            if (std.mem.eql(u8, name, col.name)) {
                if (!std.ascii.eqlIgnoreCase(Model.columnType(dialect, name), col.decl)) return error.DeclaredTypeMismatch;
                if ((col.required != 0) != (@typeInfo(@FieldType(Model.Row, name)) != .optional)) return error.NullabilityMismatch;
                seen[i] = true;
                break;
            }
        } else return error.UnexpectedColumn;
    }
    if (!any) return error.NoVisibleColumns;
    for (seen) |present| if (!present) return error.MissingColumn;
}
