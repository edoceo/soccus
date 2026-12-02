//
// Export / Import a single UEFI variable via efivarfs
//
// The files exchanged are the raw variable *data*, without the 4-byte
// attribute header that efivarfs puts in front of it, so an exported file
// can be imported again unchanged.
//
// efivarfs rules (see Documentation/filesystems/efivarfs.rst):
//   - a write must be ONE write() of: u32 attributes ++ data
//   - most existing variables are created immutable (chattr +i); the flag
//     has to be cleared before the file can be opened for writing
//

const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const efi_attr = @import("attr.zig");
const efi_info = @import("info.zig");
const decode = @import("decode.zig");

pub const EFI_VARS = "/sys/firmware/efi/efivars";

/// efivarfs variables are small, but dbx can be tens of KiB.
pub const max_var_size = 1024 * 1024;

/// NON_VOLATILE | BOOTSERVICE_ACCESS | RUNTIME_ACCESS
pub const default_attributes: u32 = 0x7;

pub const ExportOptions = struct {
    name: []const u8,
    guid: efi_info.EfiGuid,
    /// File to write, or "-" for stdout
    output: []const u8,
};

pub const ImportOptions = struct {
    name: []const u8,
    guid: efi_info.EfiGuid,
    /// File to read, or "-" for stdin
    source: []const u8,
    /// null: keep the existing variable's attributes, or use `default_attributes`
    attributes: ?u32 = null,
    /// Show what would be written, but don't write
    dry_run: bool = false,
};

/// "<Name>-<guid>" as used for efivarfs file names.
fn varFileName(buf: []u8, name: []const u8, guid: efi_info.EfiGuid) ![]const u8 {
    return std.fmt.bufPrint(buf, "{s}-{f}", .{ name, guid });
}

// ---------------------------------------------------------------------------
// Export
// ---------------------------------------------------------------------------

pub fn exportVar(io: Io, gpa: std.mem.Allocator, opts: ExportOptions) !void {
    var name_buf: [512]u8 = undefined;
    const file_name = try varFileName(&name_buf, opts.name, opts.guid);

    var dir = try Io.Dir.openDirAbsolute(io, EFI_VARS, .{});
    defer dir.close(io);

    const raw = dir.readFileAlloc(io, file_name, gpa, .limited(max_var_size)) catch |err| {
        if (err == error.FileNotFound) {
            std.debug.print("export: variable {s} not found\n", .{file_name});
        }
        return err;
    };
    defer gpa.free(raw);

    if (raw.len < 4) return error.InvalidVariable;
    const attr = std.mem.readInt(u32, raw[0..4], .little);
    const data = raw[4..];

    if (std.mem.eql(u8, opts.output, "-")) {
        try Io.File.stdout().writeStreamingAll(io, data);
    } else {
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = opts.output, .data = data });
    }

    // Report on stderr so `--output -` stays clean
    var buf: [128]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    efi_attr.writeShort(&w, attr) catch {};
    std.debug.print("exported {s}: {d} bytes, attributes {s} -> {s}\n", .{
        file_name, data.len, w.buffered(), opts.output,
    });
    std.debug.print("(re-import with: --attr 0x{x})\n", .{attr});
}

// ---------------------------------------------------------------------------
// Import
// ---------------------------------------------------------------------------

pub fn importVar(io: Io, gpa: std.mem.Allocator, opts: ImportOptions) !void {
    var name_buf: [512]u8 = undefined;
    const file_name = try varFileName(&name_buf, opts.name, opts.guid);

    // Read the new value
    const data = if (std.mem.eql(u8, opts.source, "-")) blk: {
        var reader = Io.File.stdin().reader(io, &.{});
        break :blk try reader.interface.allocRemaining(gpa, .limited(max_var_size));
    } else try Io.Dir.cwd().readFileAlloc(io, opts.source, gpa, .limited(max_var_size));
    defer gpa.free(data);

    if (data.len == 0) {
        std.debug.print("import: {s} is empty; refusing to write an empty variable\n", .{opts.source});
        return error.EmptySource;
    }

    var dir = try Io.Dir.openDirAbsolute(io, EFI_VARS, .{});
    defer dir.close(io);

    // Existing variable? Its attributes are the default, and it may be immutable.
    const existing_attr = readExistingAttributes(io, dir, file_name);
    const attr = opts.attributes orelse existing_attr orelse default_attributes;

    // Build attr ++ data for the single write
    const buf = try gpa.alloc(u8, 4 + data.len);
    defer gpa.free(buf);
    std.mem.writeInt(u32, buf[0..4], attr, .little);
    @memcpy(buf[4..], data);

    // Show what is about to happen
    {
        var out_buf: [4096]u8 = undefined;
        var stderr = Io.File.stderr().writer(io, &out_buf);
        const w = &stderr.interface;
        try w.print("{s} {s}  ({s})\n", .{
            if (opts.dry_run) "would write" else "writing",
            file_name,
            if (existing_attr != null) "replacing existing variable" else "new variable",
        });
        try w.writeAll("  attr   ");
        try efi_attr.writeShort(w, attr);
        try w.writeAll("\n");
        try w.print("  size   {d} bytes\n", .{data.len});
        try decode.writeValue(w, opts.name, data, .{});
        try w.flush();
    }
    if (opts.dry_run) return;

    // Clear the immutable flag on an existing variable
    var restore_immutable = false;
    if (existing_attr != null) {
        restore_immutable = setImmutable(io, dir, file_name, false) catch |err| {
            std.debug.print("import: cannot clear immutable flag on {s}: {t}\n", .{ file_name, err });
            return err;
        };
    }
    defer if (restore_immutable) {
        _ = setImmutable(io, dir, file_name, true) catch false;
    };

    var file = dir.createFile(io, file_name, .{ .truncate = false }) catch |err| {
        printWriteHint(err);
        return err;
    };
    defer file.close(io);

    // Exactly one write() of the whole buffer
    const rc = linux.write(file.handle, buf.ptr, buf.len);
    switch (linux.errno(rc)) {
        .SUCCESS => {},
        .PERM, .ACCES => {
            printWriteHint(error.AccessDenied);
            return error.AccessDenied;
        },
        .INVAL => {
            printWriteHint(error.InvalidVariable);
            return error.InvalidVariable;
        },
        .NOSPC => {
            printWriteHint(error.NoSpaceLeft);
            return error.NoSpaceLeft;
        },
        .IO => {
            printWriteHint(error.InputOutput);
            return error.InputOutput;
        },
        else => |e| {
            std.debug.print("import: write failed: {t}\n", .{e});
            return error.Unexpected;
        },
    }
    if (rc != buf.len) {
        std.debug.print("import: short write ({d} of {d} bytes)\n", .{ rc, buf.len });
        return error.ShortWrite;
    }

    std.debug.print("ok\n", .{});
}

/// Attributes of an existing variable, or null if it does not exist / can't be read.
fn readExistingAttributes(io: Io, dir: Io.Dir, file_name: []const u8) ?u32 {
    var file = dir.openFile(io, file_name, .{}) catch return null;
    defer file.close(io);
    var head: [4]u8 = undefined;
    var reader = file.reader(io, &.{});
    reader.interface.readSliceAll(&head) catch return null;
    return std.mem.readInt(u32, &head, .little);
}

// From linux/fs.h (same encoding on x86_64 and aarch64)
const FS_IOC_GETFLAGS: u32 = 0x80086601;
const FS_IOC_SETFLAGS: u32 = 0x40086602;
const FS_IMMUTABLE_FL: c_int = 0x10;

/// Set or clear the immutable flag. Returns true if the flag was changed.
fn setImmutable(io: Io, dir: Io.Dir, file_name: []const u8, immutable: bool) !bool {
    var file = try dir.openFile(io, file_name, .{});
    defer file.close(io);

    var flags: c_int = 0;
    if (linux.errno(linux.ioctl(file.handle, FS_IOC_GETFLAGS, @intFromPtr(&flags))) != .SUCCESS)
        return error.GetFlagsFailed;

    const is_set = flags & FS_IMMUTABLE_FL != 0;
    if (is_set == immutable) return false;

    flags = if (immutable) flags | FS_IMMUTABLE_FL else flags & ~FS_IMMUTABLE_FL;
    switch (linux.errno(linux.ioctl(file.handle, FS_IOC_SETFLAGS, @intFromPtr(&flags)))) {
        .SUCCESS => return true,
        .PERM, .ACCES => return error.AccessDenied,
        else => return error.SetFlagsFailed,
    }
}

fn printWriteHint(err: anyerror) void {
    const hint = switch (err) {
        error.AccessDenied, error.PermissionDenied => "permission denied: run as root",
        error.InvalidVariable => "firmware rejected the variable (bad attributes, or an authenticated " ++
            "variable such as PK/KEK/db needs a signed payload)",
        error.NoSpaceLeft => "firmware variable storage is full",
        error.InputOutput => "firmware reported an I/O error",
        else => return std.debug.print("import: {t}\n", .{err}),
    };
    std.debug.print("import: {s}\n", .{hint});
}
