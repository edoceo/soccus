//
// Linux inode flags (chattr / lsattr) for efivarfs files
//
// These are the FS_*_FL flags read and written with the FS_IOC_GETFLAGS /
// FS_IOC_SETFLAGS ioctls. On efivarfs only `immutable` is actually used: the
// kernel marks most variables immutable to protect against accidental `rm`.
// The full table is here so anything a filesystem reports can be displayed.
//

const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;

// From linux/fs.h (same encoding on x86_64 and aarch64)
const FS_IOC_GETFLAGS: u32 = 0x80086601;
const FS_IOC_SETFLAGS: u32 = 0x40086602;

pub const immutable: u32 = 0x00000010;

pub const Flag = struct {
    bit: u32,
    /// lsattr letter, or '-' when lsattr has none
    letter: u8,
    name: []const u8,
    description: []const u8,
};

/// Every FS_*_FL flag from linux/fs.h, in bit order.
pub const flags = [_]Flag{
    .{ .bit = 0x00000001, .letter = 's', .name = "SECRM", .description = "secure deletion" },
    .{ .bit = 0x00000002, .letter = 'u', .name = "UNRM", .description = "undelete" },
    .{ .bit = 0x00000004, .letter = 'c', .name = "COMPR", .description = "compress file" },
    .{ .bit = 0x00000008, .letter = 'S', .name = "SYNC", .description = "synchronous updates" },
    .{ .bit = 0x00000010, .letter = 'i', .name = "IMMUTABLE", .description = "immutable file" },
    .{ .bit = 0x00000020, .letter = 'a', .name = "APPEND", .description = "writes may only append" },
    .{ .bit = 0x00000040, .letter = 'd', .name = "NODUMP", .description = "do not dump file" },
    .{ .bit = 0x00000080, .letter = 'A', .name = "NOATIME", .description = "do not update atime" },
    .{ .bit = 0x00000100, .letter = '-', .name = "DIRTY", .description = "compressed data dirty" },
    .{ .bit = 0x00000200, .letter = '-', .name = "COMPRBLK", .description = "compressed clusters" },
    .{ .bit = 0x00000400, .letter = 'm', .name = "NOCOMP", .description = "do not compress" },
    .{ .bit = 0x00000800, .letter = 'E', .name = "ENCRYPT", .description = "encrypted file" },
    .{ .bit = 0x00001000, .letter = 'I', .name = "INDEX", .description = "hash-indexed directory" },
    .{ .bit = 0x00002000, .letter = '-', .name = "IMAGIC", .description = "AFS directory" },
    .{ .bit = 0x00004000, .letter = 'j', .name = "JOURNAL_DATA", .description = "journal file data" },
    .{ .bit = 0x00008000, .letter = 't', .name = "NOTAIL", .description = "no tail merging" },
    .{ .bit = 0x00010000, .letter = 'D', .name = "DIRSYNC", .description = "synchronous directory updates" },
    .{ .bit = 0x00020000, .letter = 'T', .name = "TOPDIR", .description = "top of directory hierarchy" },
    .{ .bit = 0x00040000, .letter = '-', .name = "HUGE_FILE", .description = "huge file" },
    .{ .bit = 0x00080000, .letter = 'e', .name = "EXTENT", .description = "uses extents" },
    .{ .bit = 0x00100000, .letter = 'V', .name = "VERITY", .description = "fs-verity protected" },
    .{ .bit = 0x00200000, .letter = '-', .name = "EA_INODE", .description = "inode holds a large xattr" },
    .{ .bit = 0x00400000, .letter = '-', .name = "EOFBLOCKS", .description = "blocks allocated past EOF" },
    .{ .bit = 0x00800000, .letter = 'C', .name = "NOCOW", .description = "no copy-on-write" },
    .{ .bit = 0x02000000, .letter = 'x', .name = "DAX", .description = "direct access (DAX)" },
    .{ .bit = 0x10000000, .letter = 'N', .name = "INLINE_DATA", .description = "data stored inline" },
    .{ .bit = 0x20000000, .letter = 'P', .name = "PROJINHERIT", .description = "inherit project id" },
    .{ .bit = 0x40000000, .letter = 'F', .name = "CASEFOLD", .description = "case-insensitive directory" },
};

pub const Info = struct {
    /// FS_*_FL bits, or null if the filesystem does not support the ioctl
    flags: ?u32,
    /// Permission bits, e.g. 0o644
    mode: u32,
};

/// Read the inode flags and permission bits of `file_name` in `dir`.
pub fn read(io: Io, dir: Io.Dir, file_name: []const u8) !Info {
    var file = try dir.openFile(io, file_name, .{});
    defer file.close(io);

    const stat = try file.stat(io);
    return .{
        .flags = getFlags(file) catch null,
        .mode = @intCast(stat.permissions.toMode() & 0o7777),
    };
}

fn getFlags(file: Io.File) !u32 {
    var value: c_int = 0;
    if (linux.errno(linux.ioctl(file.handle, FS_IOC_GETFLAGS, @intFromPtr(&value))) != .SUCCESS)
        return error.GetFlagsFailed;
    return @bitCast(value);
}

/// Set or clear the immutable flag. Returns true if the flag was changed.
pub fn setImmutable(io: Io, dir: Io.Dir, file_name: []const u8, on: bool) !bool {
    var file = try dir.openFile(io, file_name, .{});
    defer file.close(io);

    const current = try getFlags(file);
    if ((current & immutable != 0) == on) return false;

    var value: c_int = @bitCast(if (on) current | immutable else current & ~immutable);
    switch (linux.errno(linux.ioctl(file.handle, FS_IOC_SETFLAGS, @intFromPtr(&value)))) {
        .SUCCESS => return true,
        .PERM, .ACCES => return error.AccessDenied,
        else => return error.SetFlagsFailed,
    }
}

/// One line: "-rw-r--r--  ----i-----  immutable"
pub fn writeShort(w: *Io.Writer, info: Info) Io.Writer.Error!void {
    try writeMode(w, info.mode);
    try w.writeAll("  ");
    const f = info.flags orelse return w.writeAll("(no inode flags)");

    // lsattr-style letters for the flags that have one
    for (flags) |flag| {
        if (flag.letter == '-') continue;
        try w.writeByte(if (f & flag.bit != 0) flag.letter else '-');
    }

    for (flags) |flag| {
        if (f & flag.bit != 0) try w.print(" {s}", .{flag.name});
    }
    const unknown = f & ~knownMask();
    if (unknown != 0) try w.print(" UNKNOWN(0x{x})", .{unknown});
}

/// Every flag Linux defines, marked set or not.
pub fn writeLong(w: *Io.Writer, info: Info, indent: []const u8) Io.Writer.Error!void {
    const f = info.flags orelse return;
    for (flags) |flag| {
        try w.print("{s}[{c}] {c} 0x{x:0>8} {s:<13} {s}\n", .{
            indent,
            @as(u8, if (f & flag.bit != 0) 'x' else ' '),
            flag.letter,
            flag.bit,
            flag.name,
            flag.description,
        });
    }
}

/// "-rw-r--r--" style, including setuid/setgid/sticky.
fn writeMode(w: *Io.Writer, mode: u32) Io.Writer.Error!void {
    const rwx = "rwxrwxrwx";
    var out: [10]u8 = "----------".*;
    for (0..9) |i| {
        if (mode & (@as(u32, 0o400) >> @intCast(i)) != 0) out[i + 1] = rwx[i];
    }
    if (mode & 0o4000 != 0) out[3] = if (out[3] == 'x') 's' else 'S';
    if (mode & 0o2000 != 0) out[6] = if (out[6] == 'x') 's' else 'S';
    if (mode & 0o1000 != 0) out[9] = if (out[9] == 'x') 't' else 'T';
    try w.writeAll(&out);
}

fn knownMask() u32 {
    var m: u32 = 0;
    for (flags) |flag| m |= flag.bit;
    return m;
}

test writeShort {
    var buf: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try writeShort(&w, .{ .flags = immutable, .mode = 0o644 });
    try std.testing.expectEqualStrings("-rw-r--r--  ----i----------------- IMMUTABLE", w.buffered());
}
