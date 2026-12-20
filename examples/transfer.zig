const std = @import("std");
const orm = @import("orm");

const Accounts = orm.Model("accounts", struct { id: i64, cents: i64 });
const Payment = struct { from: i64, to: i64, cents: i64 };

fn balance(db: orm.Db, id: i64) !i64 {
    var rows = try db.query(Accounts.select(.sqlite, &.{.cents}, .id), .{id});
    defer rows.close();
    return (try rows.next() orelse return error.MissingAccount).cents;
}

fn transfer(db: orm.Db, payment: Payment) !void {
    if (payment.cents <= 0 or payment.from == payment.to) return error.InvalidPayment;
    const source = try balance(db, payment.from);
    if (source < payment.cents) return error.InsufficientFunds;
    const Set = Accounts.update(.sqlite, .cents, .id);
    _ = try db.run(Set, .{ source - payment.cents, payment.from });
    const target = try balance(db, payment.to);
    _ = try db.run(Set, .{ try std.math.add(i64, target, payment.cents), payment.to });
}

pub fn main() !void {
    const db = try orm.Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE accounts(id INTEGER PRIMARY KEY, cents INTEGER NOT NULL CHECK(cents >= 0))");
    _ = try db.run(Accounts.insert(.sqlite), .{ 1, 1000 });
    _ = try db.run(Accounts.insert(.sqlite), .{ 2, 0 });
    try db.transaction(Payment{ .from = 1, .to = 2, .cents = 250 }, transfer);
    db.transaction(Payment{ .from = 1, .to = 99, .cents = 100 }, transfer) catch |err| switch (err) {
        error.MissingAccount => std.debug.print("Unknown recipient, debit rolled back.\n", .{}),
        else => return err,
    };
    std.debug.print("Balances in cents: {d}, {d}\n", .{ try balance(db, 1), try balance(db, 2) });
}
