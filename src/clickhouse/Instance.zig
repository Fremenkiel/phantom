const builtin = @import("builtin");
const std = @import("std");

const native_os = builtin.os.tag;
const mem = std.mem;
const log = std.log;
const posix = std.posix;
const process = std.process;

const Allocator = mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const Reader = Io.Reader;
const Thread = std.Thread;

const assert = std.debug.assert;
const is_darwin = native_os.isDarwin();
const is_linux = native_os == .linux;

const TmpDir = @import("../filesystem/TmpDir.zig");
const reflink = @import("../filesystem/reflink.zig");

const ready_timeout_ms = 1_000;

const pg_ready_str = "database system is ready to accept connections";
const log_fmt = "[pg] {s} {s} [{s}]: {s}";

pub const Instance = @This();

const Status = enum(u8) {
    Initialized,
    Running,
    Stopped,
    Terminated,
    Failed
};

const LogLevel = struct {
    debug: log.Level = .debug,
    info: log.Level = .info,
    notice: log.Level = .warn,
    warning: log.Level = .warn,
    err: log.Level = .err,
    log: log.Level = .info,
    fatal: log.Level = .err,
    panic: ?log.Level = null,
};

pub const Options = struct { 
    log_level: LogLevel = .{},
};

allocator: Allocator,
io: Io,

log_level: LogLevel,

child: ?process.Child = null,
mutex: Io.Mutex = .init,

ready_event: Io.Event = .unset,
exited_event: Io.Event = .unset,

sub_dir: TmpDir,
data_path: []const u8,

status: Status,
term_result: ?process.Child.Term = null,
wait_err: ?process.Child.WaitError = null,

stderr_future: ?Io.Future(void) = null,
monitor_future: ?Io.Future(void) = null,

pub const Error = error{
CreateDirError,
FileCopyError,
} || Allocator.Error;


/// Creates sub dirs for data and sockets, main temperary dir must exist.
pub fn init(allocator: Allocator, io: Io, source_path: []const u8, dest_path: []const u8, options: Options) Error!*Instance {
    const instance = try allocator.create(Instance);
    errdefer allocator.destroy(instance);

    const cwd = Dir.cwd();

    const sub_dir = TmpDir.init(io, dest_path) catch { return Error.CreateDirError; };
    errdefer sub_dir.deinit();

    reflink.copyOnWrite(cwd, source_path, sub_dir.dir, "data", io, .{}) catch { return Error.FileCopyError; };

    const data_path = try allocator.print("{s}/{s}/data", .{ dest_path, sub_dir.sub_path });
    errdefer allocator.free(data_path);

    instance.* = .{
        .allocator = allocator,
        .io = io,
        .sub_dir = sub_dir,
        .data_path = data_path,
        .status = .Initialized,
        .log_level = options.log_level,
    };

    try instance.spawn();

    return instance;
}

pub fn deinit(self: *@This()) void {
    if (self.status == .Running) {
        self.kill(.TERM) catch |err| {
            // Assuming process is already killed
            if (err == KillError.ProcessNotFound) {
                self.status = .Stopped;
                return;
            }

            @panic("unable to kill process");
        };
    }

    self.allocator.free(self.data_path);

    self.sub_dir.deinit();

    self.allocator.destroy(self);
}

pub const SpawnError = error{
ProcessAlreadyExist,
UnexpectedStatus,
UnexpectedError,
} || process.SpawnError || Io.ConcurrentError || WaitUntilReadyError;

pub fn spawn(self: *@This()) SpawnError!void {
    if (self.child != null) return SpawnError.ProcessAlreadyExist;
    if (self.status == .Running) return SpawnError.UnexpectedStatus;

    const argv = &[_][]const u8{ "postgres", "-D", self.data_path, "-k", "./sock", "-c", "listen_addresses=", };

    self.child = try process.spawn(self.io, .{
        .argv = argv,
        .stdout = .ignore,
        .stderr = .pipe,
    });

    self.status = .Running;
    self.term_result = null;
    self.wait_err = null;

    self.ready_event.reset();
    self.exited_event.reset();

    self.stderr_future = try self.io.concurrent(drainStderr, .{self});
    self.monitor_future = try self.io.concurrent(monitorLoop, .{self});

    try self.waitUntilReady();
}

fn drainStderr(self: *@This()) void {
    if (self.child == null) return;

    var buffer: [1024]u8 = undefined;
    var reader = self.child.?.stderr.?.reader(self.io, &buffer);
    var r = &reader.interface;

    while (true) {
        const maybe_line = r.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                _ = r.discardDelimiterInclusive('\n') catch break;
                continue;
            },
            else => break,
        };

        const line = maybe_line orelse break;

        // ensure fatal entries are logged to the user
        const msg = parseLoggedMessage(line, self.log_level) catch break;

        const log_args = .{ msg.timestamp, msg.timezone, msg.pid, msg.message };

        switch (msg.severity) {
            .debug => log.debug(log_fmt, log_args),
            .info => log.info(log_fmt, log_args),
            .warn => log.warn(log_fmt, log_args),
            .err => log.err(log_fmt, log_args),
        }

        if (!self.ready_event.isSet()) {
            if (std.mem.indexOf(u8, line, pg_ready_str) != null) {
                self.ready_event.set(self.io);
            }
        }
    }
}

fn monitorLoop(self: *@This()) void {
    if (self.child == null) return;
    const term_or_err = self.child.?.wait(self.io);

    self.mutex.lockUncancelable(self.io);
    defer self.mutex.unlock(self.io);

    if (term_or_err) |term| {
        self.status = .Terminated;
        self.term_result = term;
    } else |err| {
        self.status = .Failed;
        self.wait_err = err;
    }

    self.exited_event.set(self.io);
    self.ready_event.set(self.io);
}

pub const WaitUntilReadyError = error{
ReadinessTimeout,
} || CheckHealthError || Io.Cancelable;

fn waitUntilReady(self: *@This()) WaitUntilReadyError!void {
    if (self.child == null) return WaitUntilReadyError.ProcessNotRunning;

    const Result = union(enum) {
        ready: Io.Cancelable!void,
        timeout: Io.Cancelable!void,
    };

    var results: [2]Result = undefined;
    var select = Io.Select(Result).init(self.io, &results);

    defer select.cancelDiscard();

    select.async(.ready, Io.Event.wait, .{ &self.ready_event, self.io });
    select.async(.timeout, Io.sleep, .{ self.io, Io.Duration.fromMilliseconds(ready_timeout_ms), .awake });

    const result = try select.await();

    switch (result) {
        .ready => |read_result| {
            try read_result;
        },
        .timeout => |sleep_result| {
            try sleep_result;
            return WaitUntilReadyError.ReadinessTimeout;
        },
    }

    try self.checkHealth();
}

pub const CheckHealthError = error{
ExitedUnexpectedly,
Crashed,
AbnormalTermination,
ProcessNotRunning,
ProcessNotReady
} || process.Child.WaitError;

pub fn checkHealth(self: *@This()) CheckHealthError!void {
    if (self.child == null) return CheckHealthError.ProcessNotRunning;

    if (!self.ready_event.isSet()) return CheckHealthError.ProcessNotReady;

    try self.mutex.lock(self.io);
    defer self.mutex.unlock(self.io);

    if (self.status == .Stopped) return;
    if (self.wait_err) |err| return err;

    if (self.term_result) |term| {
        switch (term) {
            .exited => |code| {
                log.err("Postgres exited unexpectedly with code {d}", .{code});
                return CheckHealthError.ExitedUnexpectedly;
            },
            .signal => |sig| {
                log.err("Postgres crashed with signal {d}", .{sig});
                return CheckHealthError.Crashed;
            },
            else => return CheckHealthError.AbnormalTermination,
        }
    }
}

pub const KillError = error{
ProcessNotFound,
ProcessNotRunning,
PermissionDenied,
AccessDenied,
Canceled,
UnexpectedError,
};

pub fn kill(self: *@This(), sig: posix.SIG) KillError!void {
    if (self.child == null) return KillError.ProcessNotRunning;
    if (self.child.?.id == null) return KillError.ProcessNotRunning;

{
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);

        if (self.status == .Running)  {
            posix.kill(self.child.?.id.?, sig) catch |err| return switch (err) {
                posix.KillError.PermissionDenied => KillError.PermissionDenied,
                posix.KillError.ProcessNotFound => KillError.ProcessNotFound,
                else => KillError.UnexpectedError,
            };
        }
    }

    if (self.monitor_future) |*fut| {
        fut.await(self.io);
        self.monitor_future = null;
    }

    if (self.stderr_future) |*fut| {
        fut.await(self.io);
        self.stderr_future = null;
    }

    self.child = null;
}

const LogMessage = struct {
    timestamp: []const u8,
    timezone: []const u8,
    pid: []const u8,
    severity: log.Level,
    message: []const u8
};

const ParseLoggedMessageError = error{
InvalidSeverity,
} || Reader.DelimiterError;

// assuming standard logging prefix ('%m [%p] ').
// 2026-11-13 04:07:13.091 UTC [31011] FATAL:  empty password returned by client
fn parseLoggedMessage(line: []const u8, log_level: LogLevel) ParseLoggedMessageError!LogMessage {
    assert(line.len > 0);

    var reader = Io.Reader.fixed(line);
    const timestamp = try reader.take(23);

    // discard space
    _ = try reader.take(1);

    const timezone = try reader.takeDelimiterExclusive(' ');

    // discard space and left bracket
    _ = try reader.take(2);

    const pid = try reader.takeDelimiterExclusive(']');

    // discard right bracket and space
    _ = try reader.take(2);

    const severity = try reader.takeDelimiterExclusive(':');
    assert(severity.len > 0);

    // discard colon 
    _ = try reader.take(1);

    while (true) {
        const char = try reader.peekByte();
        switch (char) {
            '\t', ' ' => {},
            else => break,
        }

        _ = try reader.takeByte();
    }

    const remaining = reader.end - reader.seek;

    assert(remaining > 0);

    const msg = try reader.take(remaining);

    return LogMessage{
        .timestamp = timestamp,
        .timezone = timezone,
        .pid = pid,
        .severity = switch (severity[0]) {
            'D' => log_level.debug,
            'I' => log_level.info,
            'L' => log_level.log,
            'W' => log_level.warning,
            'N' => log_level.notice,
            'E' => log_level.err,
            'F' => log_level.fatal,
            'P' => if (log_level.panic) |p| p else @panic(msg),
            else => return ParseLoggedMessageError.InvalidSeverity,
        },
        .message = msg,
    };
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

