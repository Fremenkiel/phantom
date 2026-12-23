const std = @import("std");

const template = @import("template.zig");

pub const Template = template.Template; 

const testing = std.testing;

test {
    testing.refAllDecls(@This());

    _ = @import("instance.zig");
}
