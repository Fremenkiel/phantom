const std = @import("std");
const log = std.log;

const Io = std.Io;
const Reader = Io.Reader;

const assert = std.debug.assert;

const LogMessage = @This();

timestamp: []const u8,
timezone: []const u8,
pid: []const u8,
severity: log.Level,
message: []const u8,

const Error = error{
InvalidSeverity,
} || Reader.DelimiterError;

// assuming standard logging prefix ('%m [%p] ').
// 2026-11-13 04:07:13.091 UTC [31011] FATAL:  empty password returned by client
pub fn parse(line: []const u8) Error!LogMessage {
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
            'D' => .debug,  // debug
            'I' => .info,   // information
            'L' => .info,   // log
            'W' => .warn,   // warning
            'N' => .warn,   // notice
            'E' => .err,    // error
            'F' => .err,    // fatal
            'P' => @panic(msg),
            else => return Error.InvalidSeverity,
        },
        .message = msg,
    };
}

