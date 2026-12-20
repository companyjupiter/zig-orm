const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const dep = b.dependency("zig_orm", .{ .target = target, .optimize = optimize });
    const exe = b.addExecutable(.{
        .name = "quickstart",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    exe.root_module.addImport("orm", dep.module("orm"));
    b.installArtifact(exe);
    const contract = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("src/compat.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    contract.root_module.addImport("orm", dep.module("orm"));
    b.step("test", "Run the 3.x compatibility contract").dependOn(&b.addRunArtifact(contract).step);
    b.step("run", "Read a user from SQLite").dependOn(&b.addRunArtifact(exe).step);
}
