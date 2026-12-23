const builtin = @import("builtin");
const std = @import("std");

const native_os = builtin.os.tag;
const mem = std.mem;

const Allocator = mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;

const assert = std.debug.assert;
const is_darwin = native_os.isDarwin();
const is_linux = native_os == .linux;

const transport = @import("transport.zig");

pub fn Template(comptime protocol: transport.Transport) type {
    const Instance = @import("instance.zig").Instance(protocol);

    return struct {
        allocator: Allocator,
        io: Io,

        source_path: []const u8,
        dest_path: []const u8,

        pub const Error = error{
        UnsupportedSystem,
        TemplateFileNotFound,
        UnexpectedError
    } || Allocator.Error;


        /// Creates sub dirs for data and sockets, main temperary dir must exist.
        pub fn init(allocator: Allocator, io: Io, source_path: []const u8, dest_path: []const u8) Error!@This() {
            assert(source_path.len > 0);
            assert(dest_path.len > 0);

            if (!is_darwin and !is_linux) {
                return Error.UnsupportedSystem;
            }

            var cwd = Dir.cwd();
            var file = cwd.openFile(io, source_path, .{
                .mode = .read_only
            }) catch |err| return switch (err) {
                Dir.OpenError.FileNotFound => Error.TemplateFileNotFound,
                else => Error.UnexpectedError,
            };
            file.close(io);

            return .{
                .allocator = allocator,
                .io = io,
                .source_path = try allocator.dupe(u8, source_path),
                .dest_path = try allocator.dupe(u8, dest_path),
            };
        }

        pub fn deinit(t: *@This()) void {
            t.allocator.free(t.source_path);
            t.allocator.free(t.dest_path);
        }

        pub const SpawnError = Instance.Error;

        pub fn spawn(self: *@This(), opts: Instance.Options) SpawnError!*Instance {
            return try Instance.init(
            self.allocator,
            self.io, 
            self.source_path,
            self.dest_path,
            opts
        );
        }
    };
}

const testing = std.testing;

test "Template: init" {
    const allocator = testing.allocator;
    const io = testing.io;

    const UnixTemplate = Template(.unix);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dest_path = try allocator.print(".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer allocator.free(dest_path);

    var template = try UnixTemplate.init(allocator, io, "./test/postgres/template.db", dest_path);
    defer template.deinit();
}

test "Template: spawn" {
    const allocator = testing.allocator;
    const io = testing.io;

    const UnixTemplate = Template(.unix);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dest_path = try allocator.print(".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer allocator.free(dest_path);

    var template = try UnixTemplate.init(allocator, io, "./test/postgres/template.db", dest_path);
    defer template.deinit();

    const instance = try template.spawn(.{});
    defer instance.deinit();
}

test "Template: spawn and kill (socket)" {
    const allocator = testing.allocator;
    const io = testing.io;

    const UnixTemplate = Template(.unix);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dest_path = try allocator.print(".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer allocator.free(dest_path);

    var template = try UnixTemplate.init(allocator, io, "./test/postgres/template.db", dest_path);
    defer template.deinit();

    const instance = try template.spawn(.{});
    defer instance.deinit();

    const unix_path = try Dir.cwd().realPathFileAlloc(io, instance.endpoint.unix_path, allocator);
    defer allocator.free(unix_path);

    try createTable(allocator, io, unix_path, "");
    try insertRow(allocator, io, unix_path, "");

    const count = try selectCount(allocator, io, unix_path, "");
    defer allocator.free(count);

    try testing.expectEqualSlices(u8, "1\n", count);

    try instance.kill(.TERM);
    try testing.expectError(error.PsqlExecutionFailed, insertRow(allocator, io, unix_path, ""));
}

test "Template: spawn and kill (tcp)" {
    const allocator = testing.allocator;
    const io = testing.io;

    const TcpTemplate = Template(.tcp);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dest_path = try allocator.print(".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer allocator.free(dest_path);

    var template = try TcpTemplate.init(allocator, io, "./test/postgres/template.db", dest_path);
    defer template.deinit();

    const instance = try template.spawn(.{});
    defer instance.deinit();

    const port = try allocator.print("{d}", .{ instance.endpoint.port });
    defer allocator.free(port);

    try createTable(allocator, io, "127.0.0.1", port);
    try insertRow(allocator, io, "127.0.0.1", port);

    const count = try selectCount(allocator, io, "127.0.0.1", port);
    defer allocator.free(count);

    try testing.expectEqualSlices(u8, "1\n", count);

    try instance.kill(.TERM);
    try testing.expectError(error.PsqlExecutionFailed, insertRow(allocator, io, "127.0.0.1", port));
}

test "Template: spawn multiple processes" {
    const allocator = testing.allocator;
    const io = testing.io;

    const UnixTemplate = Template(.unix);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dest_path = try allocator.print(".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer allocator.free(dest_path);

    var template = try UnixTemplate.init(allocator, io, "./test/postgres/template.db", dest_path);
    defer template.deinit();

    const instance_1 = try template.spawn(.{});
    defer instance_1.deinit();

    const instance_2 = try template.spawn(.{});
    defer instance_2.deinit();
}

fn createTable(allocator: Allocator, io: Io, host: []const u8, port: []const u8) !void {
    var pg_argv = [_][]const u8{
        "psql",
        "-h", host,
        "-p", port,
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
        return error.PsqlExecutionFailed;
    }
}

fn insertRow(allocator: Allocator, io: Io, host: []const u8, port: []const u8) !void {
    var pg_argv = [_][]const u8{
        "psql",
        "-h", host,
        "-p", port,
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
        return error.PsqlExecutionFailed;
    }
}

fn selectCount(allocator: Allocator, io: Io, host: []const u8, port: []const u8) ![]u8 {
    var pg_argv = [_][]const u8{ 
        "psql",
        "-h", host,
        "-p", port,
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
        return error.PgSelectError;
    }

    return try allocator.dupe(u8, pg_result.stdout);
}
