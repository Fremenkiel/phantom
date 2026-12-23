const builtin = @import("builtin");
const std = @import("std");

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

const reflink = @import("../filesystem/reflink.zig");
const port_allocator = @import("../port_allocator.zig");
const transport = @import("transport.zig");

const LogMessage = @import("LogMessage.zig");
const TmpDir = @import("../filesystem/TmpDir.zig");

const ready_timeout_ms = 1_000;

const pg_ready_str = "database system is ready to accept connections";
const log_fmt = "[pg] {s} {s} [{s}]: {s}";

pub fn Instance(comptime protocol: transport.Transport) type {
    return struct {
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
        exited_event: Io.Event = .unset,

        sub_dir: TmpDir,
        data_path: []const u8,

        endpoint: switch (protocol) {
            .tcp => struct {
                port: u16,
            },
            .unix => struct {
                unix_path: []const u8,
            },
        },

        status: Status,
        term_result: ?process.Child.Term = null,
        wait_err: ?process.Child.WaitError = null,

        stderr_future: ?Io.Future(void) = null,
        monitor_future: ?Io.Future(void) = null,

        pub const Error = error{
        CreateDirError,
        FileCopyError,
        SockCreateError,
    } || Allocator.Error || SpawnError;


        /// Creates sub dirs for data and sockets, main temperary dir must exist.
        pub fn init(allocator: Allocator, io: Io, source_path: []const u8, dest_path: []const u8, options: Options) Error!*@This() {
            const instance = try allocator.create(@This());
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

            if (protocol == .unix) {
                const unix_path = try allocator.print("{s}/sock", .{ data_path });
                errdefer allocator.free(unix_path);

                sub_dir.dir.createDir(io, "data/sock", .default_dir ) catch return Error.SockCreateError;

                instance.endpoint.unix_path = unix_path;
            }

            try instance.spawn();

            return instance;
        }

        pub fn deinit(i: *@This()) void {
            if (i.status == .Running) 
            i.kill(.TERM) catch |err| if (err != KillError.ProcessNotFound) @panic("unable to kill process");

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

            if (protocol == .unix) i.allocator.free(i.endpoint.unix_path);

            i.sub_dir.deinit();

            i.allocator.destroy(i);
        }

        pub const SpawnError = error{
        ProcessAlreadyExist,
        UnexpectedStatus,
        UnexpectedError,
    } || process.SpawnError || Io.ConcurrentError || WaitUntilReadyError || port_allocator.GetFreePortError;

        pub fn spawn(i: *@This()) SpawnError!void {
            if (i.child != null) return error.ProcessAlreadyExist;
            if (i.status == .Running) return error.UnexpectedStatus;

            switch (protocol) {
                .unix => try i.spawnSocket(),
                .tcp => try i.spawnTcp(),
            }
        }

        fn spawnSocket(i: *@This()) SpawnError!void {
            try i.spawnProcess(&.{
                "postgres",
                "-D", i.data_path,
                "-k", "./sock",
                "-c", "listen_addresses=",
            });
        }

        fn spawnTcp(i: *@This()) SpawnError!void {
            try port_allocator.mutex.lock(i.io);
            defer port_allocator.mutex.unlock(i.io);

            i.endpoint.port = try port_allocator.getFreePort(i.io);

            const port_str = try i.allocator.print("{d}", .{i.endpoint.port});
            defer i.allocator.free(port_str);

            try i.spawnProcess(&.{
                "postgres",
                "-D", i.data_path,
                "-h", "127.0.0.1",
                "-k", "",
                "-p", port_str,
            });
        }

        fn spawnProcess(
        i: *@This(),
        argv: []const []const u8,
    ) SpawnError!void {
            i.child = try process.spawn(i.io, .{
                .argv = argv,
                .stdout = .ignore,
                .stderr = .pipe,
            });

            i.status = .Running;
            errdefer i.status = .Failed;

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

        fn drainStderr(i: *@This()) void {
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

                // ensure fatal entries are logged to the user
                const msg = LogMessage.parse(line) catch |err| {
                    log.err("parse failed: {t}", .{err});
                    break;
                };

                const log_args = .{ msg.timestamp, msg.timezone, msg.pid, msg.message };

                switch (msg.severity) {
                    .debug => if (i.log_level == .debug) log.debug(log_fmt, log_args),
                    .info => if (i.log_level == .info or i.log_level == .debug) log.info(log_fmt, log_args),
                    .warn => if (i.log_level != .err) log.warn(log_fmt, log_args),
                    .err => log.err(log_fmt, log_args),
                }

                if (!i.ready_event.isSet()) {
                    if (std.mem.indexOf(u8, line, pg_ready_str) != null) {
                        i.ready_event.set(i.io);
                    }
                }
            }
        }

        fn monitorLoop(i: *@This()) void {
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

        fn waitUntilReady(i: *@This()) WaitUntilReadyError!void {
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

        pub fn checkHealth(i: *@This()) CheckHealthError!void {
            if (i.child == null) return CheckHealthError.ProcessNotRunning;

            if (!i.ready_event.isSet()) return CheckHealthError.ProcessNotReady;

            try i.mutex.lock(i.io);
            defer i.mutex.unlock(i.io);

            if (i.status == .Stopped) return;
            if (i.wait_err) |err| return err;

            if (i.term_result) |term| {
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

        pub fn kill(i: *@This(), sig: posix.SIG) KillError!void {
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

            if (i.monitor_future) |*fut| {
                fut.await(i.io);
                i.monitor_future = null;
            }

            if (i.stderr_future) |*fut| {
                fut.await(i.io);
                i.stderr_future = null;
            }

            i.child = null;
        }
    };
}

const testing = std.testing;

test "Instance: init" {
    const allocator = testing.allocator;
    const io = testing.io;

    const UnixInstance = Instance(.unix);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dest_path = try allocator.print(".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer allocator.free(dest_path);

    var instance = try UnixInstance.init(allocator, io, "./test/postgres/template.db", dest_path, .{});
    defer instance.deinit();

    const cwd = Dir.cwd();
    var data_file = try cwd.openFile(io, instance.data_path, .{});
    defer data_file.close(io);
}

test "Instance: spawn and kill (socket)" {
    const allocator = testing.allocator;
    const io = testing.io;

    const UnixInstance = Instance(.unix);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dest_path = try allocator.print(".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer allocator.free(dest_path);

    var instance = try UnixInstance.init(allocator, io, "./test/postgres/template.db", dest_path, .{});
    defer instance.deinit();

    const unix_path = try Dir.cwd().realPathFileAlloc(io, instance.endpoint.unix_path, allocator);
    defer allocator.free(unix_path);

    try createTable(allocator, io, unix_path, "");

    try instance.kill(.TERM);
    try instance.spawn();
    try insertRow(allocator, io, unix_path, "");

    const count = try selectCount(allocator, io, unix_path, "");
    defer allocator.free(count);

    try testing.expectEqualSlices(u8, "1\n", count);
}

test "Instance: spawn and kill (tcp)" {
    const allocator = testing.allocator;
    const io = testing.io;

    const TcpInstance = Instance(.tcp);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dest_path = try allocator.print(".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer allocator.free(dest_path);

    var instance = try TcpInstance.init(allocator, io, "./test/postgres/template.db", dest_path, .{});
    defer instance.deinit();

    var port = try allocator.print("{d}", .{ instance.endpoint.port });
    defer allocator.free(port);

    try createTable(allocator, io, "127.0.0.1", port);

    try instance.kill(.TERM);
    allocator.free(port);

    try instance.spawn();

    port = try allocator.print("{d}", .{ instance.endpoint.port });

    try insertRow(allocator, io, "127.0.0.1", port);

    const count = try selectCount(allocator, io, "127.0.0.1", port);
    defer allocator.free(count);

    try testing.expectEqualSlices(u8, "1\n", count);
}

test "Instance: spawn multiple processes" {
    const allocator = testing.allocator;
    const io = testing.io;

    const UnixInstance = Instance(.unix);

    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dest_path = try allocator.print(".zig-cache/tmp/{s}", .{tmp_dir.sub_path});
    defer allocator.free(dest_path);

    var instance = try UnixInstance.init(allocator, io, "./test/postgres/template.db", dest_path, .{});
    defer instance.deinit();

    const err = instance.spawn();
    try testing.expectError(UnixInstance.SpawnError.ProcessAlreadyExist, err);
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
        std.debug.print("Error: PSQL create failed: {s}\n", .{pg_result.stderr});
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
        std.debug.print("Error: PSQL create failed: {s}\n", .{pg_result.stderr});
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
        std.debug.print("Error: unable to select pg data: {s}\n", .{pg_result.stderr});
        return error.PgSelectError;
    }

    return try allocator.dupe(u8, pg_result.stdout);
}

test "Instance: parse logged message PANIC" {
    const allocator = testing.allocator;
    const io = testing.io;
    const child_marker = "PHANTOM_POSTGRES_PANIC_TEST";
    const message = "we all got to panic";

    var environ = try testing.environ.createMap(allocator);
    defer environ.deinit();

    if (environ.get(child_marker) != null) {
        _ = try LogMessage.parse("2026-11-13 06:26:57.867 EET [35362] PANIC:  " ++ message);
        return error.ExpectedPanic;
    }
    try environ.put(child_marker, "1");

    const executable = try process.executablePathAlloc(io, allocator);
    defer allocator.free(executable);

    // Run only this test in the child using Zig's test-runner protocol.
    const test_index: u32 = for (builtin.test_functions, 0..) |test_fn, index| {
        if (mem.endsWith(u8, test_fn.name, ".Instance: parse logged message PANIC")) {
            break @intCast(index);
        }
    } else unreachable;

    var child = try process.spawn(io, .{
        .argv = &.{ executable, "--listen=-" },
        .environ_map = &environ,
        .stdin = .pipe,
        .stdout = .ignore,
        .stderr = .pipe,
    });
    defer child.kill(io);

    var request: [12]u8 = undefined;
    mem.writeInt(u32, request[0..4], @intFromEnum(std.zig.Client.Message.Tag.run_test), .little);
    mem.writeInt(u32, request[4..8], @sizeOf(u32), .little);
    mem.writeInt(u32, request[8..12], test_index, .little);
    try child.stdin.?.writeStreamingAll(io, &request);
    child.stdin.?.close(io);
    child.stdin = null;

    var buffer: [1024]u8 = undefined;
    var reader = child.stderr.?.reader(io, &buffer);
    const stderr = try reader.interface.allocRemaining(allocator, .limited(1024 * 1024));
    defer allocator.free(stderr);

    const term = try child.wait(io);
    switch (term) {
        .signal => |signal| try testing.expectEqual(posix.SIG.ABRT, signal),
        .exited => |code| try testing.expect(code != 0),
        else => return error.UnexpectedTermination,
    }
    try testing.expect(mem.indexOf(u8, stderr, "panic: " ++ message) != null);
}

test "Instance: parse logged message" {
    // PANIC is covered separately because it terminates the process.
    const levels = .{
        .{ "DEBUG1", log.Level.debug },
        .{ "DEBUG2", log.Level.debug },
        .{ "DEBUG3", log.Level.debug },
        .{ "DEBUG4", log.Level.debug },
        .{ "DEBUG5", log.Level.debug },
        .{ "INFO", log.Level.info },
        .{ "LOG", log.Level.info },
        .{ "NOTICE", log.Level.warn },
        .{ "WARNING", log.Level.warn },
        .{ "ERROR", log.Level.err },
        .{ "FATAL", log.Level.err },
    };

    inline for (levels) |level| {
        inline for (.{ "EET", "UTC" }) |timezone| {
            inline for (.{ " ", "  ", "\t", " \t " }) |whitespace| {
                const line = "2026-11-13 06:26:57.867 " ++ timezone ++ " [35362] " ++ level[0] ++ ":" ++ whitespace ++ "test message: with details";

                const msg = try LogMessage.parse(line);

                try testing.expectEqual(level[1], msg.severity);
                try testing.expectEqualSlices(u8, "2026-11-13 06:26:57.867", msg.timestamp);
                try testing.expectEqualSlices(u8, timezone, msg.timezone);
                try testing.expectEqualSlices(u8, "35362", msg.pid);
                try testing.expectEqualSlices(u8, "test message: with details", msg.message);
            }
        }
    }
}
