const std = @import("std");
const orm = @import("root.zig");
const owned = @import("owned.zig");
const isKey = @import("types.zig").isKey;

pub const Kind = enum { one, many };

/// A direct relation uses a unique parent key and a child foreign key.
/// A through relation uses a link model referencing both primary keys.
pub fn Relation(comptime Parent: type, comptime pk: Parent.Field, comptime Child: type, comptime fk: Child.Field, comptime kind: Kind) type {
    return build(Parent, pk, Child, fk, kind, null);
}

pub fn ManyToMany(comptime Parent: type, comptime pk: Parent.Field, comptime Link: type, comptime left: Link.Field, comptime right: Link.Field, comptime Child: type, comptime ck: Child.Field) type {
    if (left == right) @compileError("distinct link keys required");
    if (@FieldType(Link.Row, @tagName(left)) != @FieldType(Parent.Row, @tagName(pk)) or @FieldType(Link.Row, @tagName(right)) != @FieldType(Child.Row, @tagName(ck))) @compileError("link keys must match the related keys");
    return build(Parent, pk, Child, ck, .many, .{ .model = Link, .left = left, .right = right });
}

fn build(comptime Parent: type, comptime pk: Parent.Field, comptime Child: type, comptime fk: Child.Field, comptime kind: Kind, comptime through: anytype) type {
    const L = @FieldType(Parent.Row, @tagName(pk));
    const R = @FieldType(Child.Row, @tagName(fk));
    // Both ends of a through relation are primary keys and may differ.
    if (!isKey(L) or !isKey(R) or (@TypeOf(through) == @TypeOf(null) and L != R)) @compileError("eager loading requires i64 keys, or matching integer or Uuid keys");
    return struct {
        pub const Entry = struct { parent: Parent.Row, children: []const Child.Row };
        pub fn plan(comptime d: orm.Dialect) type {
            @setEvalBranchQuota(100000);
            const Flat = Parent.joinVia(d, Child, .left, pk, fk, std.meta.tags(Parent.Field), std.meta.tags(Child.Field), through);
            return struct {
                pub const Row = Flat.Row;
                pub const Args = Flat.Args;
                pub const dialect = d;
                pub const sql = Flat.sql ++ " ORDER BY l." ++ d.quote(@tagName(pk));
            };
        }
        /// One ordered LEFT JOIN; rows and all text share a single arena.
        pub fn load(db: anytype, allocator: std.mem.Allocator, comptime d: orm.Dialect) !owned.Result(Entry) {
            var flat = try db.fetchAll(allocator, plan(d), .{});
            errdefer flat.deinit();
            const arena = flat.arena.allocator();
            var groups: std.ArrayList(Entry) = .empty;
            const children = try arena.alloc(Child.Row, flat.rows.len);
            var used: usize = 0;
            for (flat.rows) |row| {
                if (groups.items.len == 0 or !std.meta.eql(@field(groups.items[groups.items.len - 1].parent, @tagName(pk)), @field(row, "left_" ++ @tagName(pk)))) {
                    var parent: Parent.Row = undefined;
                    inline for (comptime std.meta.fieldNames(Parent.Row)) |name| @field(parent, name) = @field(row, "left_" ++ name);
                    try groups.append(arena, .{ .parent = parent, .children = children[used..used] });
                }
                if (@field(row, "right_" ++ @tagName(fk)) == null) continue;
                const group = &groups.items[groups.items.len - 1];
                if (kind == .one and group.children.len > 0) return error.CardinalityViolation;
                inline for (comptime std.meta.fieldNames(Child.Row)) |name| {
                    const value = @field(row, "right_" ++ name);
                    @field(children[used], name) = if (@typeInfo(@FieldType(Child.Row, name)) == .optional) value else value orelse return error.UnexpectedNull;
                }
                used += 1;
                group.children = children[used - group.children.len - 1 .. used];
            }
            return .{ .arena = flat.arena, .rows = groups.items };
        }
    };
}
