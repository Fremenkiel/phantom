const builtin = @import("builtin");

const std = @import("std");

const Io = std.Io;
const Dir = Io.Dir;

const assert = std.debug.assert;

const types = @import("types.zig");

const Impl = switch (builtin.os.tag) {
    .linux => @import("linux.zig"),
    .macos => @import("darwin.zig"),
    else => @compileError("Unimplemented"),
};

pub const CloneError = Impl.CloneError;
pub const clone = Impl.clone;

test {
    _ = comptime switch (builtin.os.tag) {
        .linux => @import("linux.zig"),
        .macos => @import("darwin.zig"),
        else => @compileError("Unimplemented"),
    };
}
