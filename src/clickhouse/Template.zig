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

const Instance = @import("Instance.zig");

pub const Template = @This();

allocator: Allocator,
io: Io,

source_path: []const u8,
dest_path: []const u8,

pub const Error = error{
UnsupportedSystem,
TemplateFileNotFound,
UnexpectedError
} || Allocator.Error;


/// Creates sub dirs for data, main temperary dir must exist.
pub fn init(allocator: Allocator, io: Io, source_path: []const u8, dest_path: []const u8) Error!Template {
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

pub fn deinit(self: *@This()) void {
    self.allocator.free(self.source_path);
    self.allocator.free(self.dest_path);
}

pub const SpawnError = Instance.Error;

pub fn spawn(t: *Template, opts: Instance.Options) SpawnError!*Instance {
    return Instance.init(
    t.allocator,
    t.io,
    t.source_path,
    t.dest_path,
    opts
    );
}

const testing = std.testing;

test "Template: init" {
    const allocator = testing.allocator;
    const io = testing.io;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dest_path = try allocator.print(".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer allocator.free(dest_path);

    var template = try Template.init(allocator, io, "./test/clickhouse/.clickhouse/servers/template/", dest_path);
    defer template.deinit();
}

test "Template: spawn" {
    const allocator = testing.allocator;
    const io = testing.io;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dest_path = try allocator.print(".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer allocator.free(dest_path);

    var template = try Template.init(allocator, io, "./test/clickhouse/.clickhouse/servers/template/", dest_path);
    defer template.deinit();

    const instance = try template.spawn(.{ .log_level = .err });
    defer instance.deinit();
}

test "Template: spawn and kill" {
    const allocator = testing.allocator;
    const io = testing.io;

    const tmp_dir = testing.tmpDir(.{});

    const dest_path = try allocator.print(".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer allocator.free(dest_path);

    var template = try Template.init(allocator, io, "./test/clickhouse/.clickhouse/servers/template/", dest_path);
    defer template.deinit();

    for (0..99) |_| {
    const instance = try template.spawn(.{ .log_level = .err });
        defer instance.deinit();

        const port = try allocator.print("{d}", .{instance.port});
        defer allocator.free(port);

        try createTable(allocator, io, port);

        try insertRow(allocator, io, port);

        const count = try selectCount(allocator, io, port);
        defer allocator.free(count);

        try testing.expectEqualSlices(u8, "1\n", count);

        try instance.kill(.TERM);

        try testing.expectError(error.ClickhousectlExecutionFailed, insertRow(allocator, io, port));
    }
}

test "Template: spawn multiple processes" {
    const allocator = testing.allocator;
    const io = testing.io;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dest_path = try allocator.print(".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer allocator.free(dest_path);

    var template = try Template.init(allocator, io, "./test/clickhouse/.clickhouse/servers/template/", dest_path);
    defer template.deinit();

    const instance_1 = try template.spawn(.{ .log_level = .err });
    defer instance_1.deinit();

    const instance_2 = try template.spawn(.{ .log_level = .err });
    defer instance_2.deinit();
}

fn createTable(allocator: Allocator, io: Io, port: []const u8) !void {
    var ch_argv = [_][]const u8{
        "clickhouse",
        "client",
        "--host", "localhost",
        "--port", port,
        "--query", "CREATE TABLE IF NOT EXISTS users(id UUID DEFAULT generateUUIDv4(), name String) ENGINE = MergeTree ORDER BY id;",
    };
    const ch_result = try std.process.run(allocator, io, .{ 
        .argv = &ch_argv,
    });
    defer {
        allocator.free(ch_result.stdout);
        allocator.free(ch_result.stderr);
    }

    if (ch_result.term != .exited or ch_result.term.exited != 0 or ch_result.stderr.len > 0) {
        return error.ClickhousectlExecutionFailed;
    }
}

fn insertRow(allocator: Allocator, io: Io, port: []const u8) !void {
    var ch_argv = [_][]const u8{
        "clickhouse",
        "client",
        "--host", "localhost",
        "--port", port,
        "--query", "INSERT INTO users (name) VALUES ('kevin');",
    };
    const ch_result = try std.process.run(allocator, io, .{ 
        .argv = &ch_argv,
    });
    defer {
        allocator.free(ch_result.stdout);
        allocator.free(ch_result.stderr);
    }

    if (ch_result.term != .exited or ch_result.term.exited != 0 or ch_result.stderr.len > 0) {
        return error.ClickhousectlExecutionFailed;
    }
}

fn selectCount(allocator: Allocator, io: Io, port: []const u8) ![]u8 {
    var ch_argv = [_][]const u8{ 
        "clickhouse",
        "client",
        "--host", "localhost",
        "--port", port,
        "--query", "SELECT COUNT(id) FROM users;",
    };
    const ch_result = try std.process.run(allocator, io, .{ 
        .argv = &ch_argv,
    });
    defer {
        allocator.free(ch_result.stdout);
        allocator.free(ch_result.stderr);
    }

    if (ch_result.term != .exited or ch_result.term.exited != 0 or ch_result.stderr.len > 0) {
        return error.ClickhousectlSelectError;
    }

    return try allocator.dupe(u8, ch_result.stdout);
}
