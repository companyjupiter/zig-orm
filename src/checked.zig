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
    if (p.rest.len != 0) {
        p.keyword("WHERE");
        while (true) {
            var opens: usize = 0;
            while (p.take("(")) opens += 1;
            const col = p.field(M.Field);
            p.space();
            const Op = @FieldType(M.Filter, "op");
            const op: Op = if (p.rest.len > 0 and std.ascii.isAlphabetic(p.rest[0])) blk: {
                p.keyword("IS");
                const token = p.word();
                if (std.ascii.eqlIgnoreCase(token, "NULL")) break :blk .is_null;
                if (!std.ascii.eqlIgnoreCase(token, "NOT")) @compileError("expected NULL or NOT NULL");
                p.keyword("NULL");
                break :blk .is_not_null;
            } else blk: {
                const cmp: Op = if (p.take(">=")) .gte else if (p.take("<=")) .lte else if (p.take("<>")) .ne else if (p.take("=")) .eq else if (p.take(">")) .gt else if (p.take("<")) .lt else @compileError("unsupported SQL comparison");
                if (!p.take("?")) @compileError("expected SQL parameter ?");
                break :blk cmp;
            };
            var closes: usize = 0;
            while (p.take(")")) closes += 1;
            filters[used] = .{ .field = col, .op = op, .connector = connector, .open_groups = opens, .close_groups = closes };
            used += 1;
            p.space();
            if (p.rest.len == 0) break;
            const token = p.word();
            connector = if (std.ascii.eqlIgnoreCase(token, "AND")) .all else if (std.ascii.eqlIgnoreCase(token, "OR")) .any else @compileError("expected AND or OR");
        }
    }
    return M.find(d, cols[0..n], .{ .filters = filters[0..used] });
}
