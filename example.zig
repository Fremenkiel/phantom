const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const fmt = std.fmt;

const phantom = @import("phantom");

pub fn runPostgresInstance(allocator: Allocator, io: Io) !void {
    var template = try phantom.PostgresUnixTemplate.init(allocator, io, "./test/postgres/template.db", "/tmp");
    defer template.deinit();

    const instance = try template.spawn(.{ .log_level = .err });
    defer instance.deinit();

    {
        var argv = [_][]const u8{
            "psql",
            "-h", instance.endpoint.unix_path,
            "-U", "postgres",
            "-q", "-t", "-A", // Formatting
            "-c", "CREATE TABLE users(id INTEGER GENERATED ALWAYS AS IDENTITY PRIMARY KEY, name VARCHAR(255) NOT NULL);",
        };

        const result = try std.process.run(allocator, io, .{ 
            .argv = &argv,
        });
        defer {
            allocator.free(result.stdout);
            allocator.free(result.stderr);
        }

        if (result.term != .exited or result.term.exited != 0 or result.stderr.len > 0) {
            std.debug.print("Error: PSQL create failed: {s}\n", .{result.stderr});
            return error.PsqlExecutionFailed;
        }
    }

    {
        var argv = [_][]const u8{
            "psql",
            "-h", instance.endpoint.unix_path,
            "-U", "postgres",
            "-q", "-t", "-A", // Formatting
            "-c", "INSERT INTO users (name) VALUES ('kevin');",
        };

        const result = try std.process.run(allocator, io, .{ 
            .argv = &argv,
        });
        defer {
            allocator.free(result.stdout);
            allocator.free(result.stderr);
        }

        if (result.term != .exited or result.term.exited != 0 or result.stderr.len > 0) {
            std.debug.print("Error: PSQL create failed: {s}\n", .{result.stderr});
            return error.PsqlExecutionFailed;
        }
    }
}

pub fn runClickhouseInstance(allocator: Allocator, io: Io) !void {
    var template = try phantom.ClickhouseTemplate.init(allocator, io, "./test/clickhouse/.clickhouse/servers/template", "/tmp");
    defer template.deinit();

    const instance = try template.spawn(.{ .log_level = .err });
    defer instance.deinit();

    const port = try allocator.print("{d}", .{ instance.endpoint.port });
    defer allocator.free(port);

    {
        var argv = [_][]const u8{
            "clickhouse",
            "client",
            "--host", "localhost",
            "--port", port,
            "--query", "CREATE TABLE IF NOT EXISTS users(id UUID DEFAULT generateUUIDv4(), name String) ENGINE = Memory;",
        };

        const result = try std.process.run(allocator, io, .{ 
            .argv = &argv,
        });
        defer {
            allocator.free(result.stdout);
            allocator.free(result.stderr);
        }

        if (result.term != .exited or result.term.exited != 0 or result.stderr.len > 0) {
            std.debug.print("Error: Clickhouse create failed: {s}\n", .{result.stderr});
            return error.ClickhouseExecutionFailed;
        }
    }

    {
        var argv = [_][]const u8{
            "clickhouse",
            "client",
            "--host", "localhost",
            "--port", port,
            "--query", "INSERT INTO users (name) VALUES ('kevin');",
        };

        const result = try std.process.run(allocator, io, .{ 
            .argv = &argv,
        });
        defer {
            allocator.free(result.stdout);
            allocator.free(result.stderr);
        }

        if (result.term != .exited or result.term.exited != 0 or result.stderr.len > 0) {
            std.debug.print("Error: Clickhouse insert failed: {s}\n", .{result.stderr});
            return error.ClickhouseExecutionFailed;
        }
    }
}

const testing = std.testing;

test "exapmle: run" {
    const allocator = testing.allocator;
    const io = testing.io;

    try runPostgresInstance(allocator, io);
    try runClickhouseInstance(allocator, io);
}
