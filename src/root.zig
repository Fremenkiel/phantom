const std = @import("std");

const clickhouse = @import("clickhouse/root.zig");
const postgres = @import("postgres/root.zig");

test "test:main:beforeAll" {
    std.testing.refAllDecls(@This());

    _ = @import("filesystem/TmpDir.zig");
    _ = @import("filesystem/darwin.zig");
    _ = @import("filesystem/linux.zig");
    _ = @import("filesystem/reflink.zig");
}
