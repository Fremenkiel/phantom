const builtin = @import("builtin");

const std = @import("std");
const fd_t = std.c.fd_t;
const posix = std.posix;

const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const Threaded = Io.Threaded;

const assert = std.debug.assert;

const types = @import("types.zig");

const FileStat = types.FileStat;
const FileStatError = types.FileStatError;

comptime {
    assert(builtin.os.tag.isDarwin()); // Prevent access of std.c symbols on wrong OS.
}

// consts from Darwin <sys/attr.h> and <sys/stat.h>
pub const ATTR_BIT_MAP_COUNT: u16 = 5;
pub const FSOPT_ATTR_CMN_EXTENDED: c_ulong = 0x00000020;

pub const ATTR_CMNEXT_PRIVATESIZE: u32 = 0x00000008;
pub const ATTR_CMNEXT_CLONEID: u32 = 0x00000100;
pub const ATTR_CMNEXT_EXT_FLAGS: u32 = 0x00000200;
pub const ATTR_CMNEXT_CLONE_REFCNT: u32 = 0x00001000;

pub const EF_MAY_SHARE_BLOCKS: u64 = 0x00000001;
pub const EF_SHARES_ALL_BLOCKS: u64 = 0x00000040;

pub const AttrList = extern struct {
    bitmapcount: u16 = ATTR_BIT_MAP_COUNT,
    reserved: u16 = 0,
    commonattr: u32 = 0,
    volattr: u32 = 0,
    dirattr: u32 = 0,
    fileattr: u32 = 0,
    forkattr: u32 = 0,
};

pub const CloneAttrBuf = extern struct {
    length: u32 align(4),
    private_size: i64 align(4),
    clone_id: u64 align(4),
    ext_flags: u64 align(4),
    clone_refcnt: u32 align(4),
};

comptime {
    assert(@sizeOf(AttrList) == 24);
    assert(@sizeOf(CloneAttrBuf) == 32);
}

pub const CloneError = error{
SourceFileUnavaliable,
} || Io.UnexpectedError || Dir.PathNameError;

pub fn clone(
source_parent: Dir,
source_path: []const u8,
dest_parent: Dir,
dest_path: []const u8,
io: Io,
) CloneError!void {
    const file = source_parent.openFile(io, source_path, .{ .mode = .read_only }) catch return CloneError.SourceFileUnavaliable;
    defer file.close(io);

    var dest_path_buffer: [posix.PATH_MAX]u8 = undefined;
    const dest_path_posix = try Threaded.pathToPosix(dest_path, &dest_path_buffer);

    const rc = fclonefileat(file.handle, dest_parent.handle, dest_path_posix, 0);
    switch (posix.errno(rc)) {
        .SUCCESS => {
            return;
        },
        else => |err| return posix.unexpectedErrno(err),
    }
}

pub extern "c" fn fclonefileat(src: fd_t, dest_dir: fd_t, dst: [*:0]const u8, flags: c_int) c_int;

pub extern "c" fn fgetattrlist(
    fd: fd_t,
    attrList: *const AttrList,
    attrBuf: *anyopaque,
    attrBufSize: usize,
    options: c_ulong,
) c_int;

fn fileStat(
dir: Dir,
path: []const u8,
io: Io,
) FileStatError!FileStat {
    const file = dir.openFile(io, path, .{ .mode = .read_only, }) catch return FileStatError.SourceFileUnavaliable;
    defer file.close(io);

    var attr_list = AttrList{
        .forkattr = ATTR_CMNEXT_PRIVATESIZE |
        ATTR_CMNEXT_CLONEID |
        ATTR_CMNEXT_EXT_FLAGS |
        ATTR_CMNEXT_CLONE_REFCNT,
    };

    var buf: CloneAttrBuf = undefined;

    switch (posix.errno(fgetattrlist(file.handle, &attr_list, &buf, @sizeOf(CloneAttrBuf), FSOPT_ATTR_CMN_EXTENDED))) {
        .SUCCESS => {
            return .{
                .size = @as(u64, @bitCast(buf.private_size)),
                .physical = buf.clone_id,
                .shared = (buf.ext_flags & EF_SHARES_ALL_BLOCKS) != 0,
            };
        },
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

const testing = std.testing;

test "reflink: copy on write" {
    const io = testing.io;
    var tmp_dir = testing.tmpDir(.{});
    defer tmp_dir.cleanup();

    const dir = tmp_dir.dir;
    const src_path = "src.bin";
    const dest_path = "cow.bin";

    {
        const f = try dir.createFile(io, src_path, .{ .truncate = true });
        defer f.close(io);
        const data: [64 * 1024]u8 = @splat('A');

        var buffer: [1024]u8 = undefined;
        var file_writer = f.writer(io, &buffer);

        var w = &file_writer.interface;

        try w.writeAll(&data);

        try file_writer.flush();

        try f.sync(io);
    }
    defer dir.deleteFile(io, src_path) catch {};

    try clone(dir, src_path, dir, dest_path, io);
    defer dir.deleteFile(io, dest_path) catch {};

    const src_info = try fileStat(dir, src_path, io);
    const cow_info = try fileStat(dir, dest_path, io);

    try testing.expectEqual(src_info.physical, cow_info.physical);
    try testing.expectEqual(cow_info.size, 0);

    try testing.expectEqual(cow_info.shared, true);
}
