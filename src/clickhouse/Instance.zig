const builtin = @import("builtin");
const std = @import("std");

const native_os = builtin.os.tag;
const fmt = std.fmt;
const mem = std.mem;
const log = std.log;
const posix = std.posix;
const process = std.process;
const net = std.Io.net;

const Allocator = mem.Allocator;
const Io = std.Io;
const Dir = Io.Dir;
const Reader = Io.Reader;
const Thread = std.Thread;

const assert = std.debug.assert;
const is_darwin = native_os.isDarwin();
const is_linux = native_os == .linux;

const reflink = @import("../filesystem/reflink.zig");
const port_allocator = @import("../port_allocator.zig");

const TmpDir = @import("../filesystem/TmpDir.zig");

const ready_timeout_ms = 2_500;
const terminating_timeout_ms = 2_500;

const processing_str = "Processing configuration file";
const ready_str = "Ready for connections";
const terminating_str = "Waiting for current connections to close";

const log_fmt = "[ch] {s} [{s}] {{{s}}} {s}: {s}";

pub const Instance = @This();

const Status = enum(u8) {
    Initialized,
    Running,
    Stopped,
    Terminated,
    Failed
};

pub const Options = struct { 
    log_level: log.Level = .info,
};

allocator: Allocator,
io: Io,

log_level: log.Level,

child: ?process.Child = null,
mutex: Io.Mutex = .init,

ready_event: Io.Event = .unset,
terminating_event: Io.Event = .unset,
exited_event: Io.Event = .unset,

sub_dir: TmpDir,

data_path: []const u8,

endpoint:  struct {
    port: u16,
},

status: Status,
term_result: ?process.Child.Term = null,
wait_err: ?process.Child.WaitError = null,

stderr_future: ?Io.Future(void) = null,
monitor_future: ?Io.Future(void) = null,

pub const Error = error{
CreateDirError,
FileCopyError,
} || Allocator.Error || SpawnError;

/// Creates sub dirs for data, main temperary dir must exist.
pub fn init(allocator: Allocator, io: Io, source_path: []const u8, dest_path: []const u8, options: Options) Error!*Instance {
    const instance = try allocator.create(Instance);
    errdefer allocator.destroy(instance);

    const cwd = Dir.cwd();

    var sub_dir = TmpDir.init(io, dest_path) catch { return Error.CreateDirError; };
    errdefer sub_dir.deinit();

    reflink.clone(cwd, source_path, sub_dir.dir, "data", io) catch { return Error.FileCopyError; };

    const data_path = try allocator.print("{s}/{s}/data", .{ dest_path, sub_dir.sub_path });
    errdefer allocator.free(data_path);

    instance.* = .{
        .allocator = allocator,
        .io = io,
        .sub_dir = sub_dir,
        .data_path = data_path,
        .endpoint = undefined,
        .status = .Initialized,
        .log_level = options.log_level,
    };

    try instance.spawn();

    return instance;
}

pub fn deinit(i: *Instance) void {
    if (i.status == .Running) {
        i.kill(.TERM) catch |err| {
            // Assuming process is already killed
            if (err != KillError.ProcessNotFound) @panic("unable to kill process");
        };
    }

    i.status = .Stopped;

    if (i.stderr_future) |*stderr_future| {
        stderr_future.cancel(i.io);
        i.stderr_future = null;
    }

    if (i.monitor_future) |*monitor_future| {
        monitor_future.cancel(i.io);
        i.monitor_future = null;
    }

    i.allocator.free(i.data_path);

    i.sub_dir.deinit();

    i.allocator.destroy(i);
}

pub const SpawnError = error{
ProcessAlreadyExist,
UnexpectedStatus,
UnexpectedError,
} || process.SpawnError || Io.ConcurrentError || WaitUntilReadyError || Allocator.Error || port_allocator.GetFreePortError;

pub fn spawn(i: *Instance) SpawnError!void {
    if (i.child != null) return SpawnError.ProcessAlreadyExist;
    if (i.status == .Running) return SpawnError.UnexpectedStatus;

    const config_arg = try i.allocator.print(
    "--config-file={s}/config.xml",
    .{i.data_path},
    );
    defer i.allocator.free(config_arg);

    const path_arg = try i.allocator.print(
    "--path={s}",
    .{i.data_path},
    );
    defer i.allocator.free(path_arg);

    try port_allocator.mutex.lock(i.io);
    defer port_allocator.mutex.unlock(i.io);

    i.endpoint.port = try port_allocator.getFreePort(i.io);

    const port_arg = try i.allocator.print(
    "--tcp_port={d}",
    .{i.endpoint.port}
    );
    defer i.allocator.free(port_arg);

    const argv = &[_][]const u8{
         "env",
        "CLICKHOUSE_WATCHDOG_ENABLE=0",
        "clickhouse",
        "server",
        config_arg,
        "--",
        path_arg,
        port_arg,
    };

    i.child = try process.spawn(i.io, .{
        .argv = argv,
        .stdout = .ignore,
        .stderr = .pipe,
    });
    errdefer i.child.?.kill(i.io);

    i.status = .Running;
    i.term_result = null;
    i.wait_err = null;

    i.ready_event.reset();
    i.exited_event.reset();

    i.stderr_future = try i.io.concurrent(drainStderr, .{i});
    errdefer i.stderr_future.?.cancel(i.io);

    i.monitor_future = try i.io.concurrent(monitorLoop, .{i});
    errdefer i.monitor_future.?.cancel(i.io);

    try i.waitUntilReady();
}

fn drainStderr(i: *Instance) void {
    if (i.child == null) return;

    var buffer: [1024]u8 = undefined;
    var reader = i.child.?.stderr.?.reader(i.io, &buffer);
    var r = &reader.interface;

    while (true) {
        if (i.exited_event.isSet()) break;

        const maybe_line = r.takeDelimiter('\n') catch |err| switch (err) {
            error.StreamTooLong => {
                _ = r.discardDelimiterInclusive('\n') catch break;
                continue;
            },
            else => break,
        };

        const line = maybe_line orelse break;
        if (line.len == 0) continue;

        if (!i.ready_event.isSet()) if (mem.indexOf(u8, line, processing_str) != null) continue;

        // ensure fatal entries are logged to the user
        const msg = parseLoggedMessage(line) catch |err| {
            log.err("parse failed: {t}", .{err});
            break;
        };

        const log_args = .{ msg.timestamp, msg.tid, msg.query_id orelse "", msg.logger_name, msg.message };

        switch (msg.severity) {
            .debug => if (i.log_level == .debug) log.debug(log_fmt, log_args),
            .info => if (i.log_level == .info or i.log_level == .debug) log.info(log_fmt, log_args),
            .warn => if (i.log_level != .err) log.warn(log_fmt, log_args),
            .err => log.err(log_fmt, log_args),
        }

        if (!i.ready_event.isSet() and msg.severity == .info) {
            if (mem.indexOf(u8, msg.message, ready_str) != null) {
                i.ready_event.set(i.io);
            }
        }
        if (i.ready_event.isSet() and msg.severity == .debug) {
            if (mem.indexOf(u8, msg.message, terminating_str) != null) {
                i.terminating_event.set(i.io);
            }
        }
    }
}

fn monitorLoop(i: *Instance) void {
    if (i.child == null) return;
    const term_or_err = i.child.?.wait(i.io);

    i.mutex.lockUncancelable(i.io);
    defer i.mutex.unlock(i.io);

    if (term_or_err) |term| {
        i.status = .Terminated;
        i.term_result = term;
    } else |err| {
        i.status = .Failed;
        i.wait_err = err;
    }

    i.exited_event.set(i.io);
    i.ready_event.set(i.io);
}

pub const WaitUntilReadyError = error{
ReadinessTimeout,
} || CheckHealthError || Io.Cancelable;

fn waitUntilReady(i: *Instance) WaitUntilReadyError!void {
    if (i.child == null) return WaitUntilReadyError.ProcessNotRunning;

    const Result = union(enum) {
        ready: Io.Cancelable!void,
        timeout: Io.Cancelable!void,
    };

    var results: [2]Result = undefined;
    var select = Io.Select(Result).init(i.io, &results);

    defer select.cancelDiscard();

    select.async(.ready, Io.Event.wait, .{ &i.ready_event, i.io });
    select.async(.timeout, Io.sleep, .{ i.io, Io.Duration.fromMilliseconds(ready_timeout_ms), .awake });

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

    try i.checkHealth();
}

pub const CheckHealthError = error{
ExitedUnexpectedly,
Crashed,
AbnormalTermination,
ProcessNotRunning,
ProcessNotReady
} || process.Child.WaitError;

pub fn checkHealth(i: *Instance) CheckHealthError!void {
    if (i.child == null) return CheckHealthError.ProcessNotRunning;

    if (!i.ready_event.isSet()) return CheckHealthError.ProcessNotReady;

    try i.mutex.lock(i.io);
    defer i.mutex.unlock(i.io);

    if (i.status == .Stopped) return;
    if (i.wait_err) |err| return err;

    if (i.term_result) |term| {
        switch (term) {
            .exited => |code| {
                log.err("Clickhouse exited unexpectedly with code {d}", .{code});
                return CheckHealthError.ExitedUnexpectedly;
            },
            .signal => |sig| {
                log.err("Clickhouse crashed with signal {d}", .{sig});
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
Timeout,
};

pub fn kill(i: *Instance, sig: posix.SIG) KillError!void {
    if (i.child == null) return KillError.ProcessNotRunning;
    if (i.child.?.id == null) return KillError.ProcessNotRunning;

    {
        i.mutex.lockUncancelable(i.io);
        defer i.mutex.unlock(i.io);

        if (i.status == .Running)  {
            posix.kill(i.child.?.id.?, sig) catch |err| return switch (err) {
                posix.KillError.PermissionDenied => KillError.PermissionDenied,
                posix.KillError.ProcessNotFound => KillError.ProcessNotFound,
                else => KillError.UnexpectedError,
            };
        }
    }
    
    const Result = union(enum) {
        terminating: Io.Cancelable!void,
        timeout: Io.Cancelable!void,
    };

    var results: [2]Result = undefined;
    var select = Io.Select(Result).init(i.io, &results);

    defer select.cancelDiscard();

    select.async(.terminating, Io.Event.wait, .{ &i.terminating_event, i.io });
    select.async(.timeout, Io.sleep, .{ i.io, Io.Duration.fromMilliseconds(terminating_timeout_ms), .awake });

    const result = try select.await();

    switch (result) {
        .terminating => |read_result| {
            try read_result;
        },
        .timeout => |sleep_result| {
            try sleep_result;
            return KillError.Timeout;
        },
    }

    i.wakeListener();

    if (i.monitor_future) |*fut| {
        fut.await(i.io);
        i.monitor_future = null;
    }

    if (i.stderr_future) |*fut| {
        fut.await(i.io);
        i.stderr_future = null;
    }

    i.child = null;
    i.endpoint = undefined;
}

fn wakeListener(i: *Instance) void {
    const addr = net.IpAddress.parseIp4(
        "127.0.0.1",
        i.endpoint.port,
    ) catch unreachable;

    if (addr.connect(i.io, .{ .mode = .stream })) |stream| {
        stream.close(i.io);
    } else |_| {}
}

const LogMessage = struct {
    hostname: ?[]const u8,
    timestamp: []const u8,
    tid: []const u8,
    query_id: ?[]const u8,
    severity: log.Level,
    logger_name: []const u8,
    message: []const u8
};

const ParseLoggedMessageError = error{
InvalidSeverity,
} || Reader.DelimiterError;

// [c-azure-gk-72-server-tojnalg-0] 2024.08.13 21:31:28.508066 [ 1247 ] {3406aa56-20e8-44e0-b5de-8cb7715861f3} <Debug> executeQuery: (from 71.56.215.107:47946) SELECT * FROM db1.table1; (stage: Complete)
// 2026.12.20 07:14:20.274235 [ 19349837 ] {} <Information> Application: Starting ClickHouse 26.8.68.10 (revision: 54580, git hash: 82254529f99c9bc5c589218cfe137bfe94438d3a, build id: 998A3A285716307D92C8E08427B942FE), PID 42627
fn parseLoggedMessage(line: []const u8) ParseLoggedMessageError!LogMessage {
    assert(line.len > 0);

    var reader = Io.Reader.fixed(line);

    const hostname = switch (try reader.peekByte()) {
        '[' => blk: {
            _ = try reader.takeByte();
            const hst = try reader.takeDelimiterExclusive(']');
            _ = try reader.take(2);

            break :blk hst;
        },
        else => null,
    };

    const timestamp = try reader.take(26);

    // discard space and left bracket
    _ = try reader.take(3);

    const tid = try reader.takeDelimiterExclusive(' ');

    // discard right bracket, space and severity bracket
    //  ] {
    _ = try reader.take(4);

    const qid = switch (try reader.peekByte()) {
        '}' => null,
        else => try reader.takeDelimiterExclusive('}'),
    };

    // discard right bracket, space and severity bracket
    //  } <
    _ = try reader.take(3);

    const severity = try reader.takeDelimiterExclusive('>');
    assert(severity.len > 0);

    // discard bracket and space
    _ = try reader.take(2);

    const logger_name = try reader.takeDelimiterExclusive(':'); 

    // discard colon and space
    _ = try reader.take(2);

    const remaining = reader.end - reader.seek;

    assert(remaining > 0);

    const msg = try reader.take(remaining);

    return LogMessage{
        .hostname = hostname,
        .timestamp = timestamp,
        .tid = tid,
        .query_id = qid,
        .severity = switch (severity[0]) {
            'D' => .debug,
            'T' => .debug,
            'I' => .info,
            'W' => .warn,
            'N' => .warn,
            'E' => .err,
            'F' => .err,
            'C' => .err,
            else => return ParseLoggedMessageError.InvalidSeverity,
        },
        .logger_name = logger_name,
        .message = msg,
    };
}

const testing = std.testing;

test "Instance: init" {
    const allocator = testing.allocator;
    const io = testing.io;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dest_path = try allocator.print(".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer allocator.free(dest_path);

    var instance = try Instance.init(allocator, io, "./test/clickhouse/.clickhouse/servers/template/", dest_path, .{ .log_level = .err });
    defer instance.deinit();

    const cwd = Dir.cwd();
    var data_file = try cwd.openFile(io, instance.data_path, .{});
    defer data_file.close(io);
}

test "Instance: spawn and kill" {
    const allocator = testing.allocator;
    const io = testing.io;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dest_path = try allocator.print(".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer allocator.free(dest_path);

    var instance = try Instance.init(allocator, io, "./test/clickhouse/.clickhouse/servers/template/", dest_path, .{ .log_level = .err });
    defer instance.deinit();

    var port = try allocator.print("{d}", .{instance.endpoint.port});
    errdefer allocator.free(port);

    try createTable(allocator, io, port);
    allocator.free(port);

    try instance.kill(.TERM);
    try instance.spawn();

    port = try allocator.print("{d}", .{instance.endpoint.port});
    try insertRow(allocator, io, port);
    allocator.free(port);

    port = try allocator.print("{d}", .{instance.endpoint.port});

    const count = try selectCount(allocator, io, port);
    defer allocator.free(count);

    allocator.free(port);

    // Memory engine rows do not survive a restart.
    try testing.expectEqualSlices(u8, "1\n", count);
}

test "Instance: spawn multiple processes" {
    const allocator = testing.allocator;
    const io = testing.io;

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dest_path = try allocator.print(".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer allocator.free(dest_path);

    var instance = try Instance.init(allocator, io, "./test/clickhouse/.clickhouse/servers/template/", dest_path, .{ .log_level = .err });
    defer instance.deinit();

    const err = instance.spawn();
    try testing.expectError(SpawnError.ProcessAlreadyExist, err);
}

fn createTable(allocator: Allocator, io: Io, port: []const u8) !void {
    var ch_argv = [_][]const u8{
        "clickhouse",
        "client",
        "--host", "localhost",
        "--port", port,
        "--query", "CREATE TABLE IF NOT EXISTS users(id UUID DEFAULT generateUUIDv4(), name String) ENGINE = Memory;",
    };
    const ch_result = try std.process.run(allocator, io, .{ 
        .argv = &ch_argv,
    });
    defer {
        allocator.free(ch_result.stdout);
        allocator.free(ch_result.stderr);
    }

    if (ch_result.term != .exited or ch_result.term.exited != 0 or ch_result.stderr.len > 0) {
        return error.ClickhouseExecutionFailed;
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
        return error.ClickhouseExecutionFailed;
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
        return error.ClickhouseSelectError;
    }

    return try allocator.dupe(u8, ch_result.stdout);
}

test "Instance: parse logged message" {
    const levels = .{
        .{ "Fatal", log.Level.err },
        .{ "Critical", log.Level.err },
        .{ "Error", log.Level.err },
        .{ "Warning", log.Level.warn },
        .{ "Notice", log.Level.warn },
        .{ "Information", log.Level.info },
        .{ "Debug", log.Level.debug },
        .{ "Trace", log.Level.debug },
        .{ "Test", log.Level.debug },
    };
    const query_id = "3406aa56-20e8-44e0-b5de-8cb7715861f3";

    inline for (levels) |level| {
        inline for (.{ "[localhost] ", "" }) |hostname_prefix| {
            inline for (.{ query_id, "" }) |qid| {
                const line = hostname_prefix ++ "2024.08.13 21:31:28.508066 [ 1247 ] {" ++ qid ++ "} <" ++ level[0] ++ "> tester: test message: with details";

                const msg = try parseLoggedMessage(line);

                try testing.expectEqual(level[1], msg.severity);
                if (hostname_prefix.len > 0) {
                    try testing.expectEqualSlices(u8, "localhost", msg.hostname.?);
                } else {
                    try testing.expectEqual(null, msg.hostname);
                }
                try testing.expectEqualSlices(u8, "2024.08.13 21:31:28.508066", msg.timestamp);
                try testing.expectEqualSlices(u8, "1247", msg.tid);
                if (qid.len > 0) {
                    try testing.expectEqualSlices(u8, query_id, msg.query_id.?);
                } else {
                    try testing.expectEqual(null, msg.query_id);
                }
                try testing.expectEqualSlices(u8, "tester", msg.logger_name);
                try testing.expectEqualSlices(u8, "test message: with details", msg.message);
            }
        }
    }
}
