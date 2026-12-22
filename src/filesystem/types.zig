const std = @import("std");

const Io = std.Io;

pub const FileStat = struct {
    size: u64,
    physical: u64,
    shared: bool,
};

pub const FileStatError = error{
SourceFileUnavaliable,
InvalidFiemap,
Unimplemented
} || Io.UnexpectedError;

