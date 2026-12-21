const std = @import("std");
const mem = std.mem;

const Io = std.Io;
const Allocator = mem.Allocator;

const phantom = @import("phantom");

pub fn main(init: std.process.Init) !void {
    const allocator = init.arena.allocator();
    const io = init.io;

    var instance = try phantom.PostgresInstance.init(allocator, io, "./test/postgres/template.db", "/tmp", .{ .log_level = .err });
    defer instance.deinit();

    const socket_path = try Io.Dir.cwd().realPathFileAlloc(io, instance.socket_path, allocator);
    defer allocator.free(socket_path);

    try createTable(allocator, io, socket_path);

    var kill_time: i64 = 0;
    var spawn_time: i64 = 0;
    var insert_time: i64 = 0;

    var now = Io.Clock.real.now(io);

    for (0..99) |i| {
        try instance.kill(.TERM);

        const current_kill_time = now.untilNow(io, .real).toMilliseconds();
        now = Io.Clock.real.now(io);

        try instance.spawn();

        const current_spawn_time = now.untilNow(io, .real).toMilliseconds();

        now = Io.Clock.real.now(io);

        try insertRow(allocator, io, socket_path);

        const current_insert_time = now.untilNow(io, .real).toMilliseconds();

        now = Io.Clock.real.now(io);

        std.log.info("#{d} - kill: {d}, spawn: {d}, insert: {d}", .{ i, current_kill_time, current_spawn_time, current_insert_time });

        kill_time += current_kill_time;
        spawn_time += current_spawn_time;
        insert_time += current_insert_time;
    }

    std.log.info("kill: {d}, spawn: {d}, insert: {d}", .{ @divTrunc(kill_time, 99), @divTrunc(spawn_time, 99), @divTrunc(insert_time, 99) });
}

fn createTable(allocator: Allocator, io: Io, socket: []const u8) !void {
    var pg_argv = [_][]const u8{
        "psql",
        "-h", socket,
        "-U", "postgres",
        "-q", "-t", "-A",
        "-c", "CREATE TABLE users(id INTEGER GENERATED ALWAYS AS IDENTITY PRIMARY KEY, name VARCHAR(255) NOT NULL);",
    };
    const pg_result = try std.process.run(allocator, io, .{ 
        .argv = &pg_argv,
    });
    defer {
        allocator.free(pg_result.stdout);
        allocator.free(pg_result.stderr);
    }

    if (pg_result.term != .exited or pg_result.term.exited != 0 or pg_result.stderr.len > 0) {
        std.debug.print("Error: PSQL create failed: {s}\n", .{pg_result.stderr});
        return error.PsqlExecutionFailed;
    }
}

fn insertRow(allocator: Allocator, io: Io, socket: []const u8) !void {
    var pg_argv = [_][]const u8{
        "psql",
        "-h", socket,
        "-U", "postgres",
        "-q", "-t", "-A",
        "-c", "INSERT INTO users (name) VALUES ('kevin');",
    };
    const pg_result = try std.process.run(allocator, io, .{ 
        .argv = &pg_argv,
    });
    defer {
        allocator.free(pg_result.stdout);
        allocator.free(pg_result.stderr);
    }

    if (pg_result.term != .exited or pg_result.term.exited != 0 or pg_result.stderr.len > 0) {
        std.debug.print("Error: PSQL create failed: {s}\n", .{pg_result.stderr});
        return error.PsqlExecutionFailed;
    }
}

fn selectCount(allocator: Allocator, io: Io, socket: []const u8) ![]u8 {
    var pg_argv = [_][]const u8{ 
        "psql",
        "-h", socket,
        "-U", "postgres",
        "-q", "-t", "-A", // Formatting
        "-c", "SELECT COUNT(id) FROM users;",
    };
    const pg_result = try std.process.run(allocator, io, .{ 
        .argv = &pg_argv,
    });
    defer {
        allocator.free(pg_result.stdout);
        allocator.free(pg_result.stderr);
    }

    if (pg_result.term != .exited or pg_result.term.exited != 0 or pg_result.stderr.len > 0) {
        std.debug.print("Error: unable to select pg data: {s}\n", .{pg_result.stderr});
        return error.PgSelectError;
    }

    return try allocator.dupe(u8, pg_result.stdout);
}

