const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const orm = b.addModule("orm", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    orm.linkSystemLibrary("sqlite3", .{});
    orm.link_libc = true;
    const tests = b.addTest(.{ .root_module = orm });
    b.step("test", "Run tests").dependOn(&b.addRunArtifact(tests).step);
    const example = b.addExecutable(.{ .name = "users", .root_module = b.createModule(.{ .root_source_file = b.path("examples/users.zig"), .target = target, .optimize = optimize }) });
    example.root_module.addImport("orm", orm);
    b.installArtifact(example);
    b.step("example", "Run users example").dependOn(&b.addRunArtifact(example).step);
}
