const std = @import("std");
pub fn main(init: std.process.Init) !void {
    try @import("prepared.zig").write(init.io, .mariadb);
}
