const Blob = @import("types.zig").Blob;
const std = @import("std");

pub fn Result(comptime Row: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        rows: []const Row,

        /// Returns null for an empty result. Slices in the row borrow from
        /// this result and remain valid until deinit, even after cursor close.
        pub fn first(self: *const @This()) ?Row {
            return if (self.rows.len == 0) null else self.rows[0];
        }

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

fn copyBytes(remaining: *[]u8, bytes: []const u8) error{TextBufferTooSmall}![]const u8 {
    if (bytes.len > remaining.len) return error.TextBufferTooSmall;
    const dest = remaining.*[0..bytes.len];
    @memcpy(dest, bytes);
    remaining.* = remaining.*[bytes.len..];
    return dest;
}

pub fn into(cursor: anytype, comptime Plan: type, rows: []Plan.Row, text: []u8) ![]Plan.Row {
    var remaining = text;
    var count: usize = 0;
    while (try cursor.next()) |value| {
        if (count == rows.len) return error.RowBufferTooSmall;
        var row = value;
        inline for (comptime std.meta.fieldNames(Plan.Row)) |field| {
            const T = @FieldType(Plan.Row, field);
            if (T == Blob or T == ?Blob) {
                const maybe: ?Blob = @field(row, field);
                if (maybe) |v| @field(row, field) = Blob{ .bytes = try copyBytes(&remaining, v.bytes) };
            } else if (T == []const u8 or T == ?[]const u8) {
                const maybe: ?[]const u8 = @field(row, field);
                if (maybe) |bytes| @field(row, field) = try copyBytes(&remaining, bytes);
            }
        }
        rows[count] = row;
        count += 1;
    }
    return rows[0..count];
}
