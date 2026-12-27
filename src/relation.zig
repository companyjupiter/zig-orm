const std = @import("std");
const orm = @import("root.zig");
const owned = @import("owned.zig");
const sql_builder = @import("sql.zig");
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
        pub const Options = struct {
            /// Select parents as in find. The limit counts parents, not joined rows.
            parents: Parent.Options = .{},
            /// Parents without a matching child keep an empty list.
            children: struct {
                filters: []const Child.Filter = &.{},
                combine: Child.Combine = .all,
                order_by: []const Child.Sort = &.{},
            } = .{},
        };
        /// Bind the parent plan's values, then the child filter values.
        pub fn planWhere(comptime d: orm.Dialect, comptime options: Options) type {
            const fields = std.meta.tags(Parent.Field);
            var parents = options.parents;
            const paged = parents.limit != null or parents.bind_limit;
            // Without an order the database may pick different parents each time.
            if (paged and parents.order_by == null) parents.order_by = pk;
            const selected = parents;
            // Also validates the options that the outer query repeats.
            var Source = Parent.find(d, fields, selected);
            if (!paged) Source = Parent.find(d, fields, .{ .filters = selected.filters, .combine = selected.combine });
            @setEvalBranchQuota(100000);
            // The parent key keeps rows of parents with equal sort values together.
            const keys = [_]?Parent.Field{ selected.order_by, selected.tie_breaker, if (selected.order_by == pk or selected.tie_breaker == pk) null else pk };
            var order: []const u8 = "";
            for (keys) |maybe| if (maybe) |key| {
                order = order ++ (if (order.len == 0) "" else ", ") ++ sql_builder.orderBy(d, Parent.Row, "l.", @tagName(key), selected.direction);
            };
            for (options.children.order_by, 0..) |sort, i| {
                for (options.children.order_by[0..i]) |previous| if (previous.field == sort.field) @compileError("duplicate order field");
                order = order ++ ", " ++ sql_builder.orderBy(d, Child.Row, "r.", @tagName(sort.field), sort.direction);
            }
            return Parent.joinPlan(d, Child, .left, pk, fk, fields, std.meta.tags(Child.Field), through, .{
                .source = if (paged or selected.filters.len != 0) .{ .sql = "(" ++ Source.sql ++ ")", .args = argTypes(Source.Args) } else null,
                .on = sql_builder.terms(Child.Row, "r.", options.children.filters),
                .on_combine = options.children.combine,
                .order_by = order,
            });
        }
        /// Load selected parents with their selected children in one query.
        pub fn loadWhere(db: anytype, allocator: std.mem.Allocator, comptime d: orm.Dialect, comptime options: Options, args: planWhere(d, options).Args) !owned.Result(Entry) {
            return group(try db.fetchAll(allocator, planWhere(d, options), args));
        }
        /// One ordered LEFT JOIN; rows and all text share a single arena.
        pub fn load(db: anytype, allocator: std.mem.Allocator, comptime d: orm.Dialect) !owned.Result(Entry) {
            return group(try db.fetchAll(allocator, plan(d), .{}));
        }
        /// Rows of one parent must be adjacent.
        fn group(result: anytype) !owned.Result(Entry) {
            var flat = result;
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
                const entry = &groups.items[groups.items.len - 1];
                if (kind == .one and entry.children.len > 0) return error.CardinalityViolation;
                inline for (comptime std.meta.fieldNames(Child.Row)) |name| {
                    const value = @field(row, "right_" ++ name);
                    @field(children[used], name) = if (@typeInfo(@FieldType(Child.Row, name)) == .optional) value else value orelse return error.UnexpectedNull;
                }
                used += 1;
                entry.children = children[used - entry.children.len - 1 .. used];
            }
            return .{ .arena = flat.arena, .rows = groups.items };
        }
    };
}

fn argTypes(comptime Args: type) []const type {
    const names = std.meta.fieldNames(Args);
    @setEvalBranchQuota(1000 + 100 * names.len);
    var out: [names.len]type = undefined;
    for (names, &out) |name, *T| T.* = @FieldType(Args, name);
    const result = out;
    return &result;
}
