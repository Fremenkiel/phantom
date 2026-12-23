const std = @import("std");
const phantom = @import("phantom");
const testing = std.testing;
const allocator = testing.allocator;
const io = testing.io;

const Backend = enum {
    postgres,
    clickhouse,

    fn Template(comptime backend: Backend) type {
        return switch (backend) {
            .postgres => phantom.PostgresTemplate,
            .clickhouse => phantom.ClickhouseTemplate,
        };
    }

    fn Instance(comptime backend: Backend) type {
        return switch (backend) {
            .postgres => phantom.PostgresInstance,
            .clickhouse => phantom.ClickhouseInstance,
        };
    }

    fn sourcePath(backend: Backend) []const u8 {
        return switch (backend) {
            .postgres => "./test/postgres/template.db",
            .clickhouse => "./test/clickhouse/.clickhouse/servers/template/",
        };
    }

    fn createTableQuery(backend: Backend) []const u8 {
        return switch (backend) {
            .postgres => "CREATE TABLE users(id INTEGER GENERATED ALWAYS AS IDENTITY PRIMARY KEY, name VARCHAR(255) NOT NULL);",
            .clickhouse => "CREATE TABLE IF NOT EXISTS users(id UUID DEFAULT generateUUIDv4(), name String) ENGINE = Memory;",
        };
    }
};

const insert_query = "INSERT INTO users (name) VALUES ('kevin');";
const count_query = "SELECT COUNT(id) FROM users;";

fn query(comptime backend: Backend, instance: *backend.Instance(), sql: []const u8) ![]u8 {
    const endpoint = switch (backend) {
        .postgres => try std.Io.Dir.cwd().realPathFileAlloc(io, instance.endpoint.unix_path, allocator),
        .clickhouse => try allocator.print("{d}", .{instance.port}),
    };
    defer allocator.free(endpoint);

    const result = try std.process.run(allocator, io, .{
        .argv = switch (backend) {
            .postgres => &.{ "psql", "-h", endpoint, "-U", "postgres", "-q", "-t", "-A", "-c", sql },
            .clickhouse => &.{ "clickhouse", "client", "--host", "localhost", "--port", endpoint, "--query", sql },
        },
    });
    defer allocator.free(result.stderr);
    errdefer allocator.free(result.stdout);

    if (result.term != .exited or result.term.exited != 0 or result.stderr.len > 0) {
        return error.QueryFailed;
    }
    return result.stdout;
}

fn execute(comptime backend: Backend, instance: *backend.Instance(), sql: []const u8) !void {
    const output = try query(backend, instance, sql);
    defer allocator.free(output);
}

fn expectCount(comptime backend: Backend, instance: *backend.Instance(), expected: []const u8) !void {
    const count = try query(backend, instance, count_query);
    defer allocator.free(count);
    try testing.expectEqualSlices(u8, expected, count);
}

fn stressTemplate(comptime backend: Backend) !void {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dest_path = try allocator.print(".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer allocator.free(dest_path);

    var template = try backend.Template().init(allocator, io, backend.sourcePath(), dest_path);
    defer template.deinit();

    for (0..99) |_| {
        const instance = try template.spawn(.{ .log_level = .err });
        defer instance.deinit();

        try execute(backend, instance, backend.createTableQuery());
        try execute(backend, instance, insert_query);
        try expectCount(backend, instance, "1\n");

        try instance.kill(.TERM);
        try testing.expectError(error.QueryFailed, execute(backend, instance, insert_query));
    }
}

fn stressInstance(comptime backend: Backend) !void {
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dest_path = try allocator.print(".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer allocator.free(dest_path);

    const instance = try backend.Instance().init(allocator, io, backend.sourcePath(), dest_path, .{ .log_level = .err });
    defer instance.deinit();

    try execute(backend, instance, backend.createTableQuery());
    for (0..99) |_| {
        try instance.kill(.TERM);
        try instance.spawn();
        try execute(backend, instance, insert_query);
    }

    // PostgreSQL persists all rows; ClickHouse's Memory engine loses rows on restart.
    try expectCount(backend, instance, switch (backend) {
        .postgres => "99\n",
        .clickhouse => "1\n",
    });
}

test "stress: PostgreSQL template spawn and kill 99 times" {
    try stressTemplate(.postgres);
}

test "stress: PostgreSQL instance restart 99 times" {
    try stressInstance(.postgres);
}

test "stress: ClickHouse template spawn and kill 99 times" {
    try stressTemplate(.clickhouse);
}

test "stress: ClickHouse instance restart 99 times" {
    try stressInstance(.clickhouse);
}
