const types = @import("types.zig");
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
    if (one) {
        const first = try cursor.next() orelse return .{ .arena = arena, .rows = &.{} };
        const dest = try a.alloc(P.Row, 1);
        dest[0] = try copyRow(first, Arena{ .allocator = a });
        return .{ .arena = arena, .rows = dest };
    }
    var rows: std.ArrayList(P.Row) = .empty;
    // Materialized drivers already know the exact row count.
    if (@hasDecl(@TypeOf(cursor), "remainingRows"))
        try rows.ensureTotalCapacityPrecise(a, cursor.remainingRows());
    while (try cursor.next()) |value| {
        const row = try copyRow(value, Arena{ .allocator = a });
        try rows.append(a, row);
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
    @setEvalBranchQuota(types.branches(@TypeOf(value)));
    var row = value;
    inline for (comptime std.meta.fieldNames(@TypeOf(row))) |field| {
        const T = @FieldType(@TypeOf(row), field);
        const F = types.scalar(T);
        if (comptime types.holdsSlice(F)) {
            const maybe: ?F = @field(value, field);
            if (maybe) |v| @field(row, field) = try copyValue(F, v, storage);
        }
    }
    return row;
}

fn copyValue(comptime T: type, value: T, storage: anytype) !T {
    // A custom type decides what its slices mean, so rebuild it from a copy.
    if (comptime types.isCustom(T)) return T.fromSql(try copyValue(T.Sql, value.toSql(), storage));
    return switch (T) {
        []const u8 => try storage.copy(value),
        types.Blob => .{ .bytes = try storage.copy(value.bytes) },
        types.Json => .{ .text = try storage.copy(value.text) },
        else => value,
    };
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
