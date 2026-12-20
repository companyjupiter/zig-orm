const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const opts = .{ .target = target, .optimize = std.builtin.OptimizeMode.ReleaseSafe };
    const mod = b.createModule(.{ .target = target, .optimize = opts.optimize, .root_source_file = b.path("read.zig"), .link_libc = true });
    inline for (.{ "pg", "sqlite" }) |key| mod.addImport(key, b.dependency(key, opts).module(key));
    mod.addImport("orm", b.createModule(.{ .target = target, .optimize = opts.optimize, .root_source_file = b.path("orm/src/root.zig") }));
    mod.linkSystemLibrary("pq", .{});
    b.installArtifact(b.addExecutable(.{ .name = "read", .root_module = mod }));
}
