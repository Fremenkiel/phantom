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


/// Creates sub dirs for data and sockets, main temperary dir must exist.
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

// test "Postgres: init" {
//     const allocator = testing.allocator;
//     const io = testing.io;
//
//     var tmp_dir = testing.tmpDir(.{});
//     defer tmp_dir.cleanup();
//
//     const dest_path = try fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
//     defer allocator.free(dest_path);
//
//     var postgres = try Postgres.init(allocator, io, "./test/template.db", dest_path, .{});
//     defer postgres.deinit();
//
//     const cwd = Dir.cwd();
//     var data_file = try cwd.openFile(io, postgres.data_path, .{});
//     defer data_file.close(io);
// }
//
// test "Postgres: spawn" {
//     const allocator = testing.allocator;
//     const io = testing.io;
//
//     var tmp_dir = testing.tmpDir(.{});
//     defer tmp_dir.cleanup();
//
//     const dest_path = try fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
//     defer allocator.free(dest_path);
//
//     var postgres = try Postgres.init(allocator, io, "./test/template.db", dest_path, .{});
//     defer postgres.deinit();
//
//     try postgres.spawn();
// }
//
// test "Postgres: spawn and kill" {
//     const allocator = testing.allocator;
//     const io = testing.io;
//
//     const tmp_dir = testing.tmpDir(.{});
//
//     const dest_path = try fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
//     defer allocator.free(dest_path);
//
//     var postgres = try Postgres.init(allocator, io, "./test/template.db", dest_path, .{});
//     defer postgres.deinit();
//
//     try postgres.spawn();
//
//     const socket_path = try Dir.cwd().realPathFileAlloc(io, postgres.socket_path, allocator);
//     defer allocator.free(socket_path);
//
//     try createTable(allocator, io, socket_path);
//
//     for (0..99) |_| {
//         try postgres.kill(.TERM);
//         try postgres.spawn();
//
//         try insertRow(allocator, io, socket_path);
//     }
//
//     const count = try selectCount(allocator, io, socket_path);
//     defer allocator.free(count);
//
//     try testing.expectEqualSlices(u8, "99\n", count);
// }
//
// test "Postgres: spawn multiple processes" {
//     const allocator = testing.allocator;
//     const io = testing.io;
//
//     var tmp_dir = testing.tmpDir(.{});
//     defer tmp_dir.cleanup();
//
//     const dest_path = try fmt.allocPrint(allocator, ".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
//     defer allocator.free(dest_path);
//
//     var postgres = try Postgres.init(allocator, io, "./test/template.db", dest_path, .{});
//     defer postgres.deinit();
//
//     try postgres.spawn();
//
//     const err = postgres.spawn();
//     try testing.expectError(SpawnError.ProcessAlreadyExist, err);
// }
//
// fn createTable(allocator: Allocator, io: Io, socket: []const u8) !void {
//     var pg_argv = [_][]const u8{
//         "psql",
//         "-h", socket,
//         "-U", "postgres",
//         "-q", "-t", "-A",
//         "-c", "CREATE TABLE users(id INTEGER GENERATED ALWAYS AS IDENTITY PRIMARY KEY, name VARCHAR(255) NOT NULL);",
//     };
//     const pg_result = try std.process.run(allocator, io, .{ 
//         .argv = &pg_argv,
//     });
//     defer {
//         allocator.free(pg_result.stdout);
//         allocator.free(pg_result.stderr);
//     }
//
//     if (pg_result.term != .exited or pg_result.term.exited != 0 or pg_result.stderr.len > 0) {
//         std.debug.print("Error: PSQL create failed: {s}\n", .{pg_result.stderr});
//         return error.PsqlExecutionFailed;
//     }
// }
//
// fn insertRow(allocator: Allocator, io: Io, socket: []const u8) !void {
//     var pg_argv = [_][]const u8{
//         "psql",
//         "-h", socket,
//         "-U", "postgres",
//         "-q", "-t", "-A",
//         "-c", "INSERT INTO users (name) VALUES ('kevin');",
//     };
//     const pg_result = try std.process.run(allocator, io, .{ 
//         .argv = &pg_argv,
//     });
//     defer {
//         allocator.free(pg_result.stdout);
//         allocator.free(pg_result.stderr);
//     }
//
//     if (pg_result.term != .exited or pg_result.term.exited != 0 or pg_result.stderr.len > 0) {
//         std.debug.print("Error: PSQL create failed: {s}\n", .{pg_result.stderr});
//         return error.PsqlExecutionFailed;
//     }
// }
//
// fn selectCount(allocator: Allocator, io: Io, socket: []const u8) ![]u8 {
//     var pg_argv = [_][]const u8{ 
//         "psql",
//         "-h", socket,
//         "-U", "postgres",
//         "-q", "-t", "-A", // Formatting
//         "-c", "SELECT COUNT(id) FROM users;",
//     };
//     const pg_result = try std.process.run(allocator, io, .{ 
//         .argv = &pg_argv,
//     });
//     defer {
//         allocator.free(pg_result.stdout);
//         allocator.free(pg_result.stderr);
//     }
//
//     if (pg_result.term != .exited or pg_result.term.exited != 0 or pg_result.stderr.len > 0) {
//         std.debug.print("Error: unable to select pg data: {s}\n", .{pg_result.stderr});
//         return error.PgSelectError;
//     }
//
//     return try allocator.dupe(u8, pg_result.stdout);
// }
//
// test "Postgres: parse logged message" {
//     {
//         const line = "2026-11-13 06:26:57.867 EET [35362] DEBUG1:  test message";
//
//         const msg = try parseLoggedMessage(line, .{});
//
//         try testing.expectEqual(.debug, msg.severity);
//         try testing.expectEqualSlices(u8, "2026-11-13 06:26:57.867", msg.timestamp);
//         try testing.expectEqualSlices(u8, "EET", msg.timezone);
//         try testing.expectEqualSlices(u8, "35362", msg.pid);
//         try testing.expectEqualSlices(u8, "test message", msg.message);
//     }
//
//     {
//         const line = "2026-11-13 06:26:57.867 EET [35362] DEBUG2:  test message";
//
//         const msg = try parseLoggedMessage(line, .{});
//
//         try testing.expectEqual(.debug, msg.severity);
//         try testing.expectEqualSlices(u8, "2026-11-13 06:26:57.867", msg.timestamp);
//         try testing.expectEqualSlices(u8, "EET", msg.timezone);
//         try testing.expectEqualSlices(u8, "35362", msg.pid);
//         try testing.expectEqualSlices(u8, "test message", msg.message);
//     }
//
//     {
//         const line = "2026-11-13 06:26:57.867 EET [35362] DEBUG3:  test message";
//
//         const msg = try parseLoggedMessage(line, .{});
//
//         try testing.expectEqual(.debug, msg.severity);
//         try testing.expectEqualSlices(u8, "2026-11-13 06:26:57.867", msg.timestamp);
//         try testing.expectEqualSlices(u8, "EET", msg.timezone);
//         try testing.expectEqualSlices(u8, "35362", msg.pid);
//         try testing.expectEqualSlices(u8, "test message", msg.message);
//     }
//
//     {
//         const line = "2026-11-13 06:26:57.867 EET [35362] DEBUG4:  test message";
//
//         const msg = try parseLoggedMessage(line, .{});
//
//         try testing.expectEqual(.debug, msg.severity);
//         try testing.expectEqualSlices(u8, "2026-11-13 06:26:57.867", msg.timestamp);
//         try testing.expectEqualSlices(u8, "EET", msg.timezone);
//         try testing.expectEqualSlices(u8, "35362", msg.pid);
//         try testing.expectEqualSlices(u8, "test message", msg.message);
//     }
//
//     {
//         const line = "2026-11-13 06:26:57.867 EET [35362] DEBUG5:  test message";
//
//         const msg = try parseLoggedMessage(line, .{});
//
//         try testing.expectEqual(.debug, msg.severity);
//         try testing.expectEqualSlices(u8, "2026-11-13 06:26:57.867", msg.timestamp);
//         try testing.expectEqualSlices(u8, "EET", msg.timezone);
//         try testing.expectEqualSlices(u8, "35362", msg.pid);
//         try testing.expectEqualSlices(u8, "test message", msg.message);
//     }
//
//     {
//         const line = "2026-11-13 06:26:57.867 EET [35362] INFO:  test message";
//
//         const msg = try parseLoggedMessage(line, .{});
//
//         try testing.expectEqual(.info, msg.severity);
//         try testing.expectEqualSlices(u8, "2026-11-13 06:26:57.867", msg.timestamp);
//         try testing.expectEqualSlices(u8, "EET", msg.timezone);
//         try testing.expectEqualSlices(u8, "35362", msg.pid);
//         try testing.expectEqualSlices(u8, "test message", msg.message);
//     }
//
//     {
//         const line = "2026-11-13 06:26:57.867 EET [35362] NOTICE:  test message";
//
//         const msg = try parseLoggedMessage(line, .{});
//
//         try testing.expectEqual(.warn, msg.severity);
//         try testing.expectEqualSlices(u8, "2026-11-13 06:26:57.867", msg.timestamp);
//         try testing.expectEqualSlices(u8, "EET", msg.timezone);
//         try testing.expectEqualSlices(u8, "35362", msg.pid);
//         try testing.expectEqualSlices(u8, "test message", msg.message);
//     }
//
//     {
//         const line = "2026-11-13 06:26:57.867 EET [35362] WARNING:  test message";
//
//         const msg = try parseLoggedMessage(line, .{});
//
//         try testing.expectEqual(.warn, msg.severity);
//         try testing.expectEqualSlices(u8, "2026-11-13 06:26:57.867", msg.timestamp);
//         try testing.expectEqualSlices(u8, "EET", msg.timezone);
//         try testing.expectEqualSlices(u8, "35362", msg.pid);
//         try testing.expectEqualSlices(u8, "test message", msg.message);
//     }
//
//     {
//         const line = "2026-11-13 06:26:57.867 UTC [35362] ERROR:  everything went wrong, run!";
//
//         const msg = try parseLoggedMessage(line, .{});
//
//         try testing.expectEqual(.err, msg.severity);
//         try testing.expectEqualSlices(u8, "2026-11-13 06:26:57.867", msg.timestamp);
//         try testing.expectEqualSlices(u8, "UTC", msg.timezone);
//         try testing.expectEqualSlices(u8, "35362", msg.pid);
//         try testing.expectEqualSlices(u8, "everything went wrong, run!", msg.message);
//     }
//
//     {
//         const line = "2026-11-13 06:26:57.867 EET [35362] LOG:  test message";
//
//         const msg = try parseLoggedMessage(line, .{});
//
//         try testing.expectEqual(.info, msg.severity);
//         try testing.expectEqualSlices(u8, "2026-11-13 06:26:57.867", msg.timestamp);
//         try testing.expectEqualSlices(u8, "EET", msg.timezone);
//         try testing.expectEqualSlices(u8, "35362", msg.pid);
//         try testing.expectEqualSlices(u8, "test message", msg.message);
//     }
//
//     {
//         const line = "2026-11-13 06:26:57.867 EET [35362] FATAL:  empty password returned by client";
//
//         const msg = try parseLoggedMessage(line, .{});
//
//         try testing.expectEqual(.err, msg.severity);
//         try testing.expectEqualSlices(u8, "2026-11-13 06:26:57.867", msg.timestamp);
//         try testing.expectEqualSlices(u8, "EET", msg.timezone);
//         try testing.expectEqualSlices(u8, "35362", msg.pid);
//         try testing.expectEqualSlices(u8, "empty password returned by client", msg.message);
//     }
//
//     {
//         const line = "2026-11-13 06:26:57.867 EET [35362] PANIC:  we all got to panic";
//
//         const msg = try parseLoggedMessage(line, .{
//             .panic = .err
//         });
//
//         try testing.expectEqual(.err, msg.severity);
//         try testing.expectEqualSlices(u8, "2026-11-13 06:26:57.867", msg.timestamp);
//         try testing.expectEqualSlices(u8, "EET", msg.timezone);
//         try testing.expectEqualSlices(u8, "35362", msg.pid);
//         try testing.expectEqualSlices(u8, "we all got to panic", msg.message);
//     }
// }
