const std = @import("std");

const Io = std.Io;
const net = Io.net;

pub var mutex: Io.Mutex = .init;

pub const GetFreePortError = net.IpAddress.ListenError;

pub fn getFreePort(io: Io) GetFreePortError!u16 {
    const addr: net.IpAddress = .{
        .ip4 = .loopback(0),
    };

    var server = try addr.listen(io, .{});
    defer server.deinit(io);

    return server.socket.address.getPort();
}
