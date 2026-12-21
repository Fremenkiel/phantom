const builtin = @import("builtin");
const std = @import("std");

const clickhouse = @import("clickhouse/root.zig");
const postgres = @import("postgres/root.zig");

pub const ClickhouseInstance = clickhouse.Instance;
pub const ClickhouseTemplate = clickhouse.Template;

pub const PostgresInstance = postgres.Instance;
pub const PostgresTemplate = postgres.Template;

test "test:main:beforeAll" {
    std.testing.refAllDecls(@This());

    _ = @import("filesystem/TmpDir.zig");
    _ = @import("filesystem/reflink.zig");

    if (builtin.os.tag.isDarwin()) {
        _ = @import("filesystem/darwin.zig");
    }
    if (builtin.os.tag == .linux) {
        _ = @import("filesystem/linux.zig");
    }
}
