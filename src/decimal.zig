//! Exact fixed-scale decimals. Values never pass through a float.
const std = @import("std");

pub fn Decimal(comptime p: comptime_int, comptime s: comptime_int) type {
    if (p < 1 or p > 38 or s < 0 or s > p) @compileError("invalid Decimal precision or scale");
    return struct {
        /// The value multiplied by 10^scale.
        unscaled: i128,

        const Self = @This();
        pub const is_orm_decimal = true;
        pub const precision: u8 = p;
        pub const scale: u8 = s;
        const limit: i128 = power(p);

        /// Reject values a literal can hold but DECIMAL(p, s) cannot.
        pub fn check(self: Self) error{DecimalOverflow}!void {
            if (self.unscaled <= -limit or self.unscaled >= limit) return error.DecimalOverflow;
        }

        /// Change the scale only when the value stays exact.
        pub fn fromScaled(value: i128, from: u16) error{ DecimalInexact, DecimalOverflow }!Self {
            if (value == 0) return .{ .unscaled = 0 };
            var out = value;
            if (from > scale) {
                if (from - scale > 38) return error.DecimalInexact;
                const factor = power(from - scale);
                if (@rem(out, factor) != 0) return error.DecimalInexact;
                out = @divExact(out, factor);
            } else out = std.math.mul(i128, out, power(scale - from)) catch return error.DecimalOverflow;
            const result: Self = .{ .unscaled = out };
            try result.check();
            return result;
        }

        /// Plain decimal notation only. Exponents are rejected.
        pub fn parse(text: []const u8) error{ InvalidDecimal, DecimalInexact, DecimalOverflow }!Self {
            var rest = text;
            const negative = rest.len > 0 and rest[0] == '-';
            if (rest.len > 0 and (rest[0] == '-' or rest[0] == '+')) rest = rest[1..];
            const point = std.mem.findScalar(u8, rest, '.') orelse rest.len;
            const whole = rest[0..point];
            const raw = if (point < rest.len) rest[point + 1 ..] else "";
            if (whole.len + raw.len == 0) return error.InvalidDecimal;
            for (whole) |c| if (!std.ascii.isDigit(c)) return error.InvalidDecimal;
            for (raw) |c| if (!std.ascii.isDigit(c)) return error.InvalidDecimal;
            const fraction = std.mem.trimEnd(u8, raw, "0");
            if (fraction.len > scale) return error.DecimalInexact;
            var value: i128 = 0;
            for ([_][]const u8{ whole, fraction }) |part| for (part) |c| {
                value = std.math.mul(i128, value, 10) catch return error.DecimalOverflow;
                value = std.math.add(i128, value, c - '0') catch return error.DecimalOverflow;
            };
            return fromScaled(if (negative) -value else value, @intCast(fraction.len));
        }

        /// Always print every fractional digit so equal values have equal text.
        pub fn write(self: Self, buf: *[41]u8) []const u8 {
            var n = @abs(self.unscaled);
            var i: usize = buf.len;
            var digits: usize = 0;
            while (n != 0 or digits <= scale) : (digits += 1) {
                if (scale != 0 and digits == scale) {
                    i -= 1;
                    buf[i] = '.';
                }
                i -= 1;
                buf[i] = @intCast('0' + n % 10);
                n /= 10;
            }
            if (self.unscaled < 0) {
                i -= 1;
                buf[i] = '-';
            }
            return buf[i..];
        }

        pub fn format(self: Self, w: *std.Io.Writer) std.Io.Writer.Error!void {
            if (self.check()) |_| {
                var buf: [41]u8 = undefined;
                try w.writeAll(self.write(&buf));
            } else |_| try w.writeAll("(overflow)");
        }
    };
}

pub fn power(n: usize) i128 {
    var out: i128 = 1;
    for (0..n) |_| out *= 10;
    return out;
}
