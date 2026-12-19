// Local AWS Emulator only. Use its generated access keys via the environment.
const std = @import("std");
const orm = @import("orm");
pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const env = init.environ_map;
    const cfg: orm.Native.Config = .{
        .io = init.io,
        .allocator = init.gpa,
        .host = "localhost",
        .address = "127.0.0.1",
        .port = try std.fmt.parseInt(u16, args[2], 10),
        .user = "ormadmin",
        .database = "ormdb",
        .ca_file = env.get("AWS_CA_BUNDLE").?,
        .password = "OrmLocalPass432",
    };
    const creds = try orm.Native.Iam.Credentials.fromEnv(env);
    if (std.mem.eql(u8, args[1], "postgresql")) return verify(.postgres, cfg, creds);
    return verify(.mysql, cfg, creds);
}
fn verify(comptime d: orm.Dialect, cfg: orm.Native.Config, keys: orm.Native.Iam.Credentials) !void {
    const Client = orm.Native.Client(d);
    const control = try Client.open(cfg);
    control.close();
    var c = cfg;
    c.user = "iamuser";
    c.host = "127.0.0.1";
    c.query_timeout_ms = 1000;
    c.password = "";
    c.iam = .{ .region = "us-east-1", .source = .{ .credentials = keys } };
    var wrong = c;
    wrong.iam.?.region = "us-west-2";
    if (Client.open(wrong)) |unexpected| {
        unexpected.close();
        return error.UnexpectedLogin;
    } else |err| if (err != error.ServerError) return err;
    const db = try Client.open(c);
    defer db.close();
    if (!db.healthy()) return error.PingFailed;
    std.debug.print("{s} IAM login accepted\n", .{@tagName(d)});
}
