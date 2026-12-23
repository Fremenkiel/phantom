const std = @import("std");

pub const Template = @import("Template.zig");

const testing = std.testing;

test {
    testing.refAllDecls(@This());

    _ = @import("Instance.zig");
}
