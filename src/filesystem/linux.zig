const builtin = @import("builtin");

const std = @import("std");
const posix = std.posix;

const Io = std.Io;
const Dir = Io.Dir;
const File = Io.File;
const Atomic = File.Atomic;
const Threaded = Io.Threaded;

const assert = std.debug.assert;

const types = @import("types.zig");

const FileStat = types.FileStat;
const FileStatError = types.FileStatError;

comptime {
    assert(builtin.os.tag == .linux); // Prevent access of std.c symbols on wrong OS.
}

// consts from Linux <linux/fs.h>
pub const FICLONE = 0x40049409;

pub const FS_IOC_FIEMAP = 0xC020660B;

const FIEMAP_FLAG_SYNC = 0x00000001;
pub const FIEMAP_EXTENT_SHARED = 0x00002000;

const FiemapExtent = extern struct {
    fe_logical: u64 = 0,
    fe_physical: u64 = 0,
    fe_length: u64 = 0,
    fe_reserved64: [2]u64 = .{ 0, 0 },
    fe_flags: u32 = 0,
    fe_reserved: [3]u32 = .{ 0, 0, 0 },
};

pub const FiemapRequest = extern struct {
    fm_start: u64 = 0,
    fm_length: u64 = std.math.maxInt(u64),
    fm_flags: u32 = FIEMAP_FLAG_SYNC,
    fm_mapped_extents: u32 = 0,
    fm_extent_count: u32 = 1,
    fm_reserved: u32 = 0,
    fm_extents: [1]FiemapExtent = .{.{}},
};

comptime {
    assert(@sizeOf(FiemapExtent) == 56);
    assert(@sizeOf(FiemapRequest) == 32 + 56);
}

pub const CloneError = error{
SourceFileUnavaliable,
UnsupportedFileType,
} || Dir.CreateDirError || Dir.OpenError || Dir.StatFileError || CloneFileError || Dir.ReadLinkError || Dir.SymLinkError || Dir.SetPermissionsError;

pub fn clone(
       source_parent: Dir,
       source_path: []const u8,
       dest_parent: Dir,
       dest_path: []const u8,
       io: Io,
   ) CloneError!void {
    var source = source_parent.openDir(io, source_path, .{
        .iterate = true,
    }) catch return CloneError.SourceFileUnavaliable;
    defer source.close(io);

    const source_stat = try source.stat(io);

    try dest_parent.createDir(
    io,
    dest_path,
    .fromMode(0o700),
    );
    errdefer dest_parent.deleteTree(io, dest_path) catch {};

    var dest = try dest_parent.openDir(io, dest_path, .{
        .iterate = true,
    });
    defer dest.close(io);

    var iterator = source.iterate();
    while (try iterator.next(io)) |entry| {
        const stat = try source.statFile(io, entry.name, .{
            .follow_symlinks = false,
        });

        switch (stat.kind) {
            .directory => {
                try clone(
                source,
                entry.name,
                dest,
                entry.name,
                io
            );
            },
            .file => {
                try cloneFile(
                source,
                entry.name,
                dest,
                entry.name,
                io,
            );
            },
            .sym_link => {
                var buffer: [posix.PATH_MAX]u8 = undefined;
                const len = try source.readLink(
                io,
                entry.name,
                &buffer,
            );

                try dest.symLink(
                io,
                buffer[0..len],
                entry.name,
                .{},
            );
            },

            else => return CloneError.UnsupportedFileType,
        }
    }

    try dest.setPermissions(io, source_stat.permissions);
}

pub const CloneFileError = error{
SourceFileUnavaliable,
PermissionNotSet,
ReflinkUnsupported,
} || Io.UnexpectedError || Dir.CreateFileAtomicError || Dir.PathNameError || Atomic.ReplaceError || Atomic.LinkError;

pub fn cloneFile(
source_dir: Dir,
source_path: []const u8,
dest_dir: Dir,
dest_path: []const u8,
io: Io,
) CloneFileError!void {
    const file = source_dir.openFile(io, source_path, .{ .mode = .read_only }) catch return CloneFileError.SourceFileUnavaliable;
    defer file.close(io);

    const stat = file.stat(io) catch return CloneFileError.PermissionNotSet;

    var atomic_file = try dest_dir.createFileAtomic(io, dest_path, .{
        .permissions = stat.permissions,
        .make_path = false,
        .replace = false,
    });
    defer atomic_file.deinit(io);

    const src_fd: usize = @intCast(file.handle);
    switch (posix.errno(posix.system.ioctl(atomic_file.file.handle, FICLONE, src_fd))) {
        .SUCCESS => {
            try atomic_file.link(io);

            return;
        },
        .OPNOTSUPP, .NOTTY, .XDEV => return error.ReflinkUnsupported,
        else => |err| return std.posix.unexpectedErrno(err),
    }
}

fn fileStat(
dir: Dir,
path: []const u8,
io: Io,
) FileStatError!FileStat {
    const file = dir.openFile(io, path, .{ .mode = .read_only, }) catch return FileStatError.SourceFileUnavaliable;
    defer file.close(io);

    var request: FiemapRequest = .{};
    switch (posix.errno(posix.system.ioctl(file.handle, FS_IOC_FIEMAP, @intFromPtr(&request)))) {
        .SUCCESS => {
            if (request.fm_mapped_extents == 0) {
                return error.InvalidFiemap;
            }

            const extent = request.fm_extents[0];

            return .{
                .size = extent.fe_length,
                .physical = extent.fe_physical,
                .shared = (extent.fe_flags & FIEMAP_EXTENT_SHARED) != 0,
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
    const src_path = "src";
    const dest_path = "cow";

    const file_name = "src.bin";

    {
        const src_dir = try dir.createDirPathOpen(io, src_path, .{
            .permissions = .fromMode(0o700),
        });
        defer src_dir.close(io);

        const f = try src_dir.createFile(io, file_name, .{ .truncate = true });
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

    const src_info = try fileStat(dir, src_path ++ "/" ++ file_name, io);
    const cow_info = try fileStat(dir, dest_path ++ "/" ++ file_name, io);

    try testing.expectEqual(@as(u64, 64 * 1024), cow_info.size);
    try testing.expect(src_info.physical != 0);

    try testing.expectEqual(cow_info.shared, true);
}
