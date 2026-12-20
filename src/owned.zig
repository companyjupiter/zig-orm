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
        const row = try copyRow(value, Arena{ .allocator = a });
        try rows.append(a, row);
        if (one) break;
    }
    return .{ .arena = arena, .rows = rows.items };
}

const Arena = struct {
    allocator: std.mem.Allocator,
    fn copy(self: Arena, bytes: []const u8) ![]const u8 {
        return self.allocator.dupe(u8, bytes);
    }
};
const Buffer = struct {
    remaining: []u8,
    fn copy(self: *Buffer, bytes: []const u8) error{TextBufferTooSmall}![]const u8 {
        if (bytes.len > self.remaining.len) return error.TextBufferTooSmall;
        const dest = self.remaining[0..bytes.len];
        @memcpy(dest, bytes);
        self.remaining = self.remaining[bytes.len..];
        return dest;
    }
};
fn copyRow(value: anytype, storage: anytype) !@TypeOf(value) {
    var row = value;
    inline for (comptime std.meta.fieldNames(@TypeOf(row))) |field| {
        const T = @FieldType(@TypeOf(row), field);
        if (T == Blob or T == ?Blob) {
            const maybe: ?Blob = @field(value, field);
            if (maybe) |v| @field(row, field) = Blob{ .bytes = try storage.copy(v.bytes) };
        } else if (T == []const u8 or T == ?[]const u8) {
            const maybe: ?[]const u8 = @field(value, field);
            if (maybe) |v| @field(row, field) = try storage.copy(v);
        }
    }
    return row;
}

pub fn into(cursor: anytype, comptime Plan: type, rows: []Plan.Row, text: []u8) ![]Plan.Row {
    var buffer = Buffer{ .remaining = text };
    var count: usize = 0;
    while (try cursor.next()) |value| {
        if (count == rows.len) return error.RowBufferTooSmall;
        rows[count] = try copyRow(value, &buffer);
        count += 1;
    }
    return rows[0..count];
}
