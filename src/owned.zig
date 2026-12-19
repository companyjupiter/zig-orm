const Blob = @import("types.zig").Blob;
const std = @import("std");

pub fn Result(comptime Row: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        rows: []const Row,

        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
            self.* = undefined;
        }
    };
}

pub fn fetch(db: anytype, allocator: std.mem.Allocator, comptime P: type, args: P.Args, comptime one: bool) !Result(P.Row) {
    return collect(try db.query(P, args), allocator, P, one);
}

pub fn collect(rows_cursor: anytype, allocator: std.mem.Allocator, comptime P: type, comptime one: bool) !Result(P.Row) {
    var cursor = rows_cursor;
    defer cursor.close();
    var arena = std.heap.ArenaAllocator.init(allocator);
    errdefer arena.deinit();
    const a = arena.allocator();
    var rows: std.ArrayList(P.Row) = .empty;
    while (try cursor.next()) |value| {
        var row = value;
        inline for (comptime std.meta.fieldNames(P.Row)) |name| {
            const T = @FieldType(P.Row, name);
            if (T == Blob or T == ?Blob) {
                const maybe: ?Blob = @field(value, name);
                if (maybe) |v| @field(row, name) = Blob{ .bytes = try a.dupe(u8, v.bytes) };
            } else if (T == []const u8 or T == ?[]const u8) {
                const bytes: ?[]const u8 = @field(value, name);
                if (bytes) |text| @field(row, name) = try a.dupe(u8, text);
            }
        }
        try rows.append(a, row);
        if (one) break;
    }
    return .{ .arena = arena, .rows = rows.items };
}

pub fn into(cursor: anytype, comptime Plan: type, rows: []Plan.Row, text: []u8) ![]Plan.Row {
    var used: usize = 0;
    var count: usize = 0;
    while (try cursor.next()) |value| {
        if (count == rows.len) return error.RowBufferTooSmall;
        var row = value;
        inline for (comptime std.meta.fieldNames(Plan.Row)) |field| {
            const T = @FieldType(Plan.Row, field);
            if (T == Blob or T == ?Blob) {
                const maybe: ?Blob = @field(row, field);
                if (maybe) |v| {
                    if (v.bytes.len > text.len - used) return error.TextBufferTooSmall;
                    const dest = text[used..][0..v.bytes.len];
                    @memcpy(dest, v.bytes);
                    @field(row, field) = Blob{ .bytes = dest };
                    used += dest.len;
                }
            } else if (T == []const u8 or T == ?[]const u8) {
                const maybe: ?[]const u8 = @field(row, field);
                if (maybe) |bytes| {
                    if (bytes.len > text.len - used) return error.TextBufferTooSmall;
                    const dest = text[used..][0..bytes.len];
                    @memcpy(dest, bytes);
                    @field(row, field) = dest;
                    used += bytes.len;
                }
            }
        }
        rows[count] = row;
        count += 1;
    }
    return rows[0..count];
}
