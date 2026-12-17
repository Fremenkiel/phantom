const std = @import("std");

pub const Instance = @import("Instance.zig");
pub const Template = @import("Template.zig");

const testing = std.testing;

test {
    testing.refAllDecls(@This());
}
