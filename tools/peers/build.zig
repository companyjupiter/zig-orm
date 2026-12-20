const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const opts = .{ .target = target, .optimize = std.builtin.OptimizeMode.ReleaseSafe };
    const mod = b.createModule(.{ .target = target, .optimize = opts.optimize, .root_source_file = b.path("read.zig"), .link_libc = true });
    inline for (.{ "pg", "sqlite" }) |key| mod.addImport(key, b.dependency(key, opts).module(key));
    const orm = b.createModule(.{ .target = target, .optimize = opts.optimize, .root_source_file = b.path("orm/src/root.zig") });
    mod.addImport("orm", orm);
    mod.linkSystemLibrary("pq", .{});
    const reads = b.createModule(.{ .target = target, .optimize = opts.optimize, .root_source_file = b.path("sqlite.zig"), .link_libc = true });
    reads.addImport("orm", orm);
    reads.addImport("sqlite", b.dependency("sqlite", opts).module("sqlite"));
    const bench = b.addExecutable(.{ .name = "sqlite-read", .root_module = reads });
    b.step("sqlite-read", "Run SQLite batch measurements").dependOn(&b.addRunArtifact(bench).step);
    b.installArtifact(b.addExecutable(.{ .name = "read", .root_module = mod }));
}
