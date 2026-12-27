const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const orm = b.addModule("orm", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize });
    const sqlite = b.option(bool, "sqlite", "Link SQLite and enable SQLite examples") orelse true;
    if (sqlite) {
        if (b.option([]const u8, "sqlite-source", "Path to sqlite3.c")) |path| {
            orm.addCSourceFile(.{ .file = .{ .cwd_relative = path } });
        } else orm.linkSystemLibrary("sqlite3", .{});
    }
    orm.link_libc = sqlite;
    if (b.option(bool, "postgres", "Enable system libpq") orelse false) {
        if (b.option([]const u8, "pq-lib", "Absolute libpq directory")) |dir| orm.addLibraryPath(.{ .cwd_relative = dir });
        orm.link_libc = true;
        orm.linkSystemLibrary("pq", .{});
        const pg = b.addExecutable(.{ .name = "pg-example", .root_module = b.createModule(.{ .root_source_file = b.path("examples/integration/postgres.zig"), .target = target, .optimize = optimize }) });
        pg.root_module.addImport("orm", orm);
        b.installArtifact(pg);
        const restart = b.addExecutable(.{ .name = "pg-restart", .root_module = b.createModule(.{ .root_source_file = b.path("examples/integration/restart.zig"), .target = target, .optimize = optimize }) });
        restart.root_module.addImport("orm", orm);
        b.step("pg-restart", "Build the PostgreSQL restart probe").dependOn(&b.addInstallArtifact(restart, .{}).step);
        const crdb = b.addExecutable(.{ .name = "cockroach-example", .root_module = b.createModule(.{ .root_source_file = b.path("examples/integration/cockroach.zig"), .target = target, .optimize = optimize }) });
        crdb.root_module.addImport("orm", orm);
        b.installArtifact(crdb);
    }
    inline for (.{ "mysql", "mariadb" }) |engine| {
        const sql = b.addExecutable(.{ .name = engine ++ "-plans", .root_module = b.createModule(.{ .root_source_file = b.path("examples/integration/" ++ engine ++ ".zig"), .target = target, .optimize = optimize }) });
        sql.root_module.addImport("orm", orm);
        b.step(engine ++ "-plans", "Build " ++ engine ++ " integration example").dependOn(&b.addInstallArtifact(sql, .{}).step);
    }
    if (b.option([]const u8, "mariadb-prefix", "MariaDB Connector/C installation prefix")) |prefix| {
        orm.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ prefix, "include", "mariadb" }) });
        orm.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ prefix, "lib" }) });
        orm.addCSourceFile(.{ .file = b.path("src/mysql_bind.c") });
        orm.link_libc = true;
        orm.linkSystemLibrary("mariadb", .{ .use_pkg_config = .no });
        const client = b.addExecutable(.{ .name = "mysql-client", .root_module = b.createModule(.{ .root_source_file = b.path("examples/integration/mysql_client.zig"), .target = target, .optimize = optimize }) });
        client.root_module.addImport("orm", orm);
        b.installArtifact(client);
    }
    if (b.option([]const u8, "duckdb-lib", "DuckDB shared library directory")) |dir| {
        orm.addLibraryPath(.{ .cwd_relative = dir });
        orm.addRPath(.{ .cwd_relative = dir });
        orm.link_libc = true;
        orm.linkSystemLibrary("duckdb", .{ .use_pkg_config = .no });
        const duck = b.addExecutable(.{ .name = "duckdb-example", .root_module = b.createModule(.{ .root_source_file = b.path("examples/integration/duckdb.zig"), .target = target, .optimize = optimize }) });
        duck.root_module.addImport("orm", orm);
        b.step("duckdb", "Run in-memory DuckDB checks").dependOn(&b.addRunArtifact(duck).step);
    }
    const redis = b.addExecutable(.{ .name = "redis-example", .root_module = b.createModule(.{ .root_source_file = b.path("examples/integration/redis.zig"), .target = target, .optimize = optimize }) });
    redis.root_module.addImport("orm", orm);
    b.step("redis-example", "Build the local Redis example").dependOn(&b.addInstallArtifact(redis, .{}).step);
    if (!sqlite) return;
    const board = b.addExecutable(.{ .name = "board", .root_module = b.createModule(.{ .root_source_file = b.path("examples/board/store.zig"), .target = target, .optimize = optimize }) });
    board.root_module.addImport("orm", orm);
    b.step("board", "Build the SQLite users and posts example").dependOn(&b.addInstallArtifact(board, .{}).step);
    const mixed = b.addExecutable(.{ .name = "orm-mixed", .root_module = b.createModule(.{ .root_source_file = b.path("examples/integration/mixed.zig"), .target = target, .optimize = optimize }) });
    mixed.root_module.addImport("orm", orm);
    b.step("mixed", "Build the persistent mixed workload").dependOn(&b.addInstallArtifact(mixed, .{}).step);
    const soak = b.addExecutable(.{ .name = "orm-soak", .root_module = b.createModule(.{ .root_source_file = b.path("examples/integration/soak.zig"), .target = target, .optimize = optimize }) });
    soak.root_module.addImport("orm", orm);
    b.step("soak", "Check SQLite resource cleanup").dependOn(&b.addRunArtifact(soak).step);
    const load = b.addExecutable(.{ .name = "orm-load", .root_module = b.createModule(.{ .root_source_file = b.path("examples/integration/load.zig"), .target = target, .optimize = optimize }) });
    load.root_module.addImport("orm", orm);
    b.step("load", "Measure contention and soak SQLite reads").dependOn(&b.addRunArtifact(load).step);
    const bench = b.addExecutable(.{ .name = "bench", .root_module = b.createModule(.{ .root_source_file = b.path("examples/integration/bench.zig"), .target = target, .optimize = optimize }) });
    bench.root_module.addImport("orm", orm);
    b.step("bench", "Compare raw and typed SQLite inserts").dependOn(&b.addRunArtifact(bench).step);
    b.step("bench-bin", "Install benchmark for profiling").dependOn(&b.addInstallArtifact(bench, .{}).step);
    const api = b.addObject(.{ .name = "orm", .root_module = orm });
    b.step("docs", "Generate API reference").dependOn(&b.addInstallDirectory(.{ .source_dir = api.getEmittedDocs(), .install_dir = .prefix, .install_subdir = "docs" }).step);
    const rest = b.addExecutable(.{ .name = "orm-rest", .root_module = b.createModule(.{ .root_source_file = b.path("examples/rest.zig"), .target = target, .optimize = optimize }) });
    rest.root_module.addImport("orm", orm);
    b.step("rest", "Install local REST example").dependOn(&b.addInstallArtifact(rest, .{}).step);
    const tests = b.addTest(.{ .root_module = orm });
    const test_step = b.step("test", "Run unit and SQLite integration tests");
    test_step.dependOn(&b.addRunArtifact(tests).step);
    const integration = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("examples/integration/users.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    integration.root_module.addImport("orm", orm);
    test_step.dependOn(&b.addRunArtifact(integration).step);
    const examples = b.step("example", "Run the standalone SQLite examples");
    inline for (.{ "users", "transfer", "filters", "batch", "lease", "types" }) |name| {
        const example = b.addExecutable(.{ .name = name, .root_module = b.createModule(.{ .root_source_file = b.path("examples/" ++ name ++ ".zig"), .target = target, .optimize = optimize }) });
        example.root_module.addImport("orm", orm);
        b.installArtifact(example);
        examples.dependOn(&b.addRunArtifact(example).step);
    }
}
