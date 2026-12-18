const std = @import("std");
const Dialect = @import("root.zig").Dialect;

// Parse the entire input and lower to a typed plan. No SQL fragments are copied.
const Parser = struct {
    rest: []const u8,
    fn space(p: *Parser) void {
        p.rest = std.mem.trimStart(u8, p.rest, " \t\r\n");
    }
    fn take(p: *Parser, token: []const u8) bool {
        p.space();
        if (!std.mem.startsWith(u8, p.rest, token)) return false;
        p.rest = p.rest[token.len..];
        return true;
    }
    fn word(p: *Parser) []const u8 {
        p.space();
        var n: usize = 0;
        while (n < p.rest.len and (std.ascii.isAlphanumeric(p.rest[n]) or p.rest[n] == '_')) n += 1;
        if (n == 0) @compileError("expected SQL identifier");
        const value = p.rest[0..n];
        p.rest = p.rest[n..];
        return value;
    }
    fn accept(p: *Parser, comptime expected: []const u8) bool {
        p.space();
        if (p.rest.len < expected.len or !std.ascii.eqlIgnoreCase(p.rest[0..expected.len], expected)) return false;
        const tail = p.rest[expected.len..];
        if (tail.len != 0 and (std.ascii.isAlphanumeric(tail[0]) or tail[0] == '_')) return false;
        p.rest = tail;
        return true;
    }
    fn parameter(p: *Parser) void {
        if (!p.take("?")) @compileError("expected SQL parameter ?");
    }
    fn pageNumber(p: *Parser) u32 {
        const digits = p.word();
        for (digits) |c| if (!std.ascii.isDigit(c)) @compileError("expected unsigned decimal page value");
        return std.fmt.parseInt(u32, digits, 10) catch @compileError("page value exceeds u32");
    }
    fn keyword(p: *Parser, comptime expected: []const u8) void {
        if (!std.ascii.eqlIgnoreCase(p.word(), expected)) @compileError("expected SQL keyword " ++ expected);
    }
    fn field(p: *Parser, comptime F: type) F {
        const name = p.word();
        return std.meta.stringToEnum(F, name) orelse @compileError("unknown SQL field: " ++ name);
    }
};

pub fn select(comptime M: type, comptime d: Dialect, comptime sql: []const u8) type {
    @setEvalBranchQuota(20000 + sql.len * 100);
    var p = Parser{ .rest = sql };
    p.keyword("SELECT");
    // Preserve existing queries whose first model field is named distinct.
    const distinct = blk: {
        var probe = p;
        if (!probe.accept("DISTINCT")) break :blk false;
        var next = probe;
        if (next.take(",") or next.accept("FROM")) break :blk false;
        p = probe;
        break :blk true;
    };
    var cols: [std.meta.fieldNames(M.Row).len]M.Field = undefined;
    var n: usize = 0;
    while (true) {
        const col = p.field(M.Field);
        for (cols[0..n]) |prev| if (col == prev) @compileError("duplicate SQL field");
        cols[n] = col;
        n += 1;
        if (!p.take(",")) break;
    }
    p.keyword("FROM");
    if (!std.mem.eql(u8, p.word(), M.table_name)) @compileError("SQL table does not match model");
    // Each predicate consumes at least three bytes (x=?).
    var filters: [sql.len / 3]M.Filter = undefined;
    var used: usize = 0;
    var connector: ?M.Combine = null;
    p.space();
    if (p.accept("WHERE")) {
        while (true) {
            var opens: usize = 0;
            while (p.take("(")) opens += 1;
            const col = p.field(M.Field);
            p.space();
            const Op = @FieldType(M.Filter, "op");
            const negate = p.accept("NOT");
            var list_size: usize = 0;
            const op: Op = if (p.accept("IN")) blk: {
                if (!p.take("(")) @compileError("expected opening parenthesis after IN");
                while (true) {
                    p.parameter();
                    list_size += 1;
                    if (!p.take(",")) break;
                }
                if (!p.take(")")) @compileError("expected closing parenthesis after IN list");
                break :blk .in_list;
            } else if (p.accept("BETWEEN")) blk: {
                p.parameter();
                p.keyword("AND");
                p.parameter();
                break :blk .between;
            } else if (p.accept("LIKE")) blk: {
                p.parameter();
                break :blk .like;
            } else if (negate) @compileError("expected IN, BETWEEN or LIKE after NOT") else if (p.accept("IS")) blk: {
                const token = p.word();
                if (std.ascii.eqlIgnoreCase(token, "NULL")) break :blk .is_null;
                if (!std.ascii.eqlIgnoreCase(token, "NOT")) @compileError("expected NULL or NOT NULL");
                p.keyword("NULL");
                break :blk .is_not_null;
            } else blk: {
                const cmp: Op = if (p.take(">=")) .gte else if (p.take("<=")) .lte else if (p.take("<>")) .ne else if (p.take("=")) .eq else if (p.take(">")) .gt else if (p.take("<")) .lt else @compileError("unsupported SQL comparison");
                p.parameter();
                break :blk cmp;
            };
            var closes: usize = 0;
            while (p.take(")")) closes += 1;
            filters[used] = .{ .field = col, .op = op, .negate = negate, .list_size = list_size, .connector = connector, .open_groups = opens, .close_groups = closes };
            used += 1;
            p.space();
            if (p.rest.len == 0) break;
            connector = if (p.accept("AND")) .all else if (p.accept("OR")) .any else break;
        }
    }
    var options = M.Options{ .filters = filters[0..used] };
    if (p.accept("ORDER")) {
        p.keyword("BY");
        options.order_by = p.field(M.Field);
        if (p.accept("DESC")) options.direction = .desc else _ = p.accept("ASC");
    }
    if (p.accept("LIMIT")) {
        if (p.take("?")) options.bind_limit = true else options.limit = p.pageNumber();
        if (p.accept("OFFSET")) {
            if (options.order_by == null) @compileError("OFFSET requires ORDER BY");
            if (p.take("?")) options.bind_offset = true else options.offset = p.pageNumber();
        }
    }
    p.space();
    if (p.rest.len != 0) @compileError("unexpected trailing SELECT input");
    if (distinct) return M.findDistinct(d, cols[0..n], options);
    return M.find(d, cols[0..n], options);
}
