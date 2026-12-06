//
// UEFI variable store backed by efivarfs (or a plain directory for testing)
//
// efivarfs rules (see Documentation/filesystems/efivarfs.rst):
//   - each file is "<Name>-<guid>", holding u32 attributes ++ data
//   - a write must be ONE write() of attributes ++ data; it replaces the
//     variable, so the file must not be truncated first
//   - most existing variables are immutable (chattr +i); the flag has to be
//     cleared before the file can be written or removed
//   - unlink() deletes the variable
//
// A directory that is not efivarfs (e.g. `--efivars /tmp/copy`) is handled
// the same way, except that files are truncated before writing.
//

const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const efi_info = @import("info.zig");
const inode = @import("inode.zig");

pub const default_path = "/sys/firmware/efi/efivars";

/// efivarfs variables are small, but dbx can be tens of KiB.
pub const max_var_size = 1024 * 1024;

/// NON_VOLATILE | BOOTSERVICE_ACCESS | RUNTIME_ACCESS
pub const default_attributes: u32 = 0x7;

const EFIVARFS_MAGIC: u64 = 0xde5e81e4;

/// A variable read from the store. `raw` owns the memory.
pub const Variable = struct {
    raw: []u8,
    attr: u32,
    data: []const u8,

    pub fn deinit(v: Variable, gpa: std.mem.Allocator) void {
        gpa.free(v.raw);
    }
};

pub const Store = struct {
    io: Io,
    dir: Io.Dir,
    path: []const u8,
    /// Real efivarfs (writes replace without truncating)
    is_efivarfs: bool,

    pub fn open(io: Io, path: []const u8) !Store {
        const dir = Io.Dir.openDirAbsolute(io, path, .{ .iterate = true }) catch |err| {
            std.debug.print("cannot open {s}: {t}\n(is this a UEFI system with efivarfs mounted?)\n", .{ path, err });
            return err;
        };
        return .{ .io = io, .dir = dir, .path = path, .is_efivarfs = isEfivarfs(dir) };
    }

    pub fn close(s: *Store) void {
        s.dir.close(s.io);
    }

    /// Read a variable, or null if it does not exist.
    pub fn get(s: *Store, gpa: std.mem.Allocator, name: []const u8, guid: efi_info.EfiGuid) !?Variable {
        var buf: [512]u8 = undefined;
        const file_name = try fileName(&buf, name, guid);
        const raw = s.dir.readFileAlloc(s.io, file_name, gpa, .limited(max_var_size)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        if (raw.len < 4) {
            gpa.free(raw);
            return error.InvalidVariable;
        }
        return .{ .raw = raw, .attr = std.mem.readInt(u32, raw[0..4], .little), .data = raw[4..] };
    }

    pub fn exists(s: *Store, name: []const u8, guid: efi_info.EfiGuid) bool {
        var buf: [512]u8 = undefined;
        const file_name = fileName(&buf, name, guid) catch return false;
        var file = s.dir.openFile(s.io, file_name, .{}) catch return false;
        file.close(s.io);
        return true;
    }

    /// Create or replace a variable.
    pub fn set(
        s: *Store,
        gpa: std.mem.Allocator,
        name: []const u8,
        guid: efi_info.EfiGuid,
        attr: u32,
        data: []const u8,
    ) !void {
        if (data.len == 0) return error.EmptyVariable; // zero-length writes are deletes on some firmware

        var name_buf: [512]u8 = undefined;
        const file_name = try fileName(&name_buf, name, guid);

        const buf = try gpa.alloc(u8, 4 + data.len);
        defer gpa.free(buf);
        std.mem.writeInt(u32, buf[0..4], attr, .little);
        @memcpy(buf[4..], data);

        // An existing variable is usually immutable: clear it for the write
        const restore = if (s.exists(name, guid)) try s.clearImmutable(file_name) else false;
        defer if (restore) {
            _ = inode.setImmutable(s.io, s.dir, file_name, true) catch false;
        };

        var file = s.dir.createFile(s.io, file_name, .{ .truncate = !s.is_efivarfs }) catch |err| {
            printHint(err);
            return err;
        };
        defer file.close(s.io);

        // Exactly one write() of the whole buffer
        const rc = linux.write(file.handle, buf.ptr, buf.len);
        const err: anyerror = switch (linux.errno(rc)) {
            .SUCCESS => if (rc == buf.len) return else error.ShortWrite,
            .PERM, .ACCES => error.AccessDenied,
            .INVAL => error.InvalidVariable,
            .NOSPC => error.NoSpaceLeft,
            .IO => error.InputOutput,
            else => error.Unexpected,
        };
        printHint(err);
        return err;
    }

    /// Delete a variable. Returns false if it did not exist.
    pub fn remove(s: *Store, name: []const u8, guid: efi_info.EfiGuid) !bool {
        var name_buf: [512]u8 = undefined;
        const file_name = try fileName(&name_buf, name, guid);
        if (!s.exists(name, guid)) return false;

        const was_immutable = try s.clearImmutable(file_name);
        s.dir.deleteFile(s.io, file_name) catch |err| {
            if (was_immutable) _ = inode.setImmutable(s.io, s.dir, file_name, true) catch false;
            printHint(switch (err) {
                error.FileSystem => error.InvalidVariable,
                else => err,
            });
            return err;
        };
        return true;
    }

    fn clearImmutable(s: *Store, file_name: []const u8) !bool {
        return inode.setImmutable(s.io, s.dir, file_name, false) catch |err| switch (err) {
            // Filesystems without inode flags (e.g. tmpfs copies) have nothing to clear
            error.GetFlagsFailed => false,
            else => {
                printHint(err);
                return err;
            },
        };
    }
};

/// "<Name>-<guid>" as used for efivarfs file names.
pub fn fileName(buf: []u8, name: []const u8, guid: efi_info.EfiGuid) ![]const u8 {
    if (name.len == 0 or std.mem.indexOfScalar(u8, name, '/') != null) return error.InvalidName;
    return std.fmt.bufPrint(buf, "{s}-{f}", .{ name, guid });
}

fn isEfivarfs(dir: Io.Dir) bool {
    // struct statfs: f_type is the first field on x86_64 and aarch64
    var buf: [32]u64 = @splat(0);
    const rc = linux.syscall2(.fstatfs, @as(usize, @bitCast(@as(isize, dir.handle))), @intFromPtr(&buf));
    if (linux.errno(rc) != .SUCCESS) return false;
    return (buf[0] & 0xffff_ffff) == EFIVARFS_MAGIC;
}

pub fn printHint(err: anyerror) void {
    const hint: []const u8 = switch (err) {
        error.AccessDenied, error.PermissionDenied => "permission denied: run as root",
        error.InvalidVariable => "firmware rejected the variable (bad attributes, or an authenticated " ++
            "variable such as PK/KEK/db needs a signed payload)",
        error.NoSpaceLeft => "firmware variable storage is full",
        error.InputOutput => "firmware reported an I/O error",
        else => @errorName(err),
    };
    std.debug.print("error: {s}\n", .{hint});
}
