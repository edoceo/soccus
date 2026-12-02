//
// Delete a UEFI variable via efivarfs
//
// Removing the efivarfs file deletes the variable from firmware NVRAM.
// Most variables are immutable (chattr +i), so the flag is cleared first;
// if the delete then fails, it is set again.
//

const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const efi_attr = @import("attr.zig");
const efi_info = @import("info.zig");
const decode = @import("decode.zig");
const inode = @import("inode.zig");
const transfer = @import("transfer.zig");

pub const DeleteOptions = struct {
    name: []const u8,
    guid: efi_info.EfiGuid,
    /// Show what would be deleted, but don't delete
    dry_run: bool = false,
    /// Don't ask for confirmation
    assume_yes: bool = false,
};

pub fn deleteVar(io: Io, gpa: std.mem.Allocator, opts: DeleteOptions) !void {
    var name_buf: [512]u8 = undefined;
    const file_name = try transfer.varFileName(&name_buf, opts.name, opts.guid);

    var dir = try Io.Dir.openDirAbsolute(io, transfer.EFI_VARS, .{});
    defer dir.close(io);

    // Show what is about to be deleted
    const raw = dir.readFileAlloc(io, file_name, gpa, .limited(transfer.max_var_size)) catch |err| {
        if (err == error.FileNotFound) {
            std.debug.print("delete: variable {s} not found\n", .{file_name});
        } else {
            std.debug.print("delete: cannot read {s}: {t}\n", .{ file_name, err });
        }
        return err;
    };
    defer gpa.free(raw);

    {
        var out_buf: [4096]u8 = undefined;
        var stderr = Io.File.stderr().writer(io, &out_buf);
        const w = &stderr.interface;
        try w.print("{s} {s}\n", .{ if (opts.dry_run) "would delete" else "deleting", file_name });
        if (raw.len >= 4) {
            try w.writeAll("  attr   ");
            try efi_attr.writeShort(w, std.mem.readInt(u32, raw[0..4], .little));
            try w.writeAll("\n");
            try w.print("  size   {d} bytes\n", .{raw.len - 4});
            try decode.writeValue(w, opts.name, raw[4..], .{});
        }
        try w.flush();
    }
    if (opts.dry_run) return;

    if (!opts.assume_yes and !confirm(file_name)) {
        std.debug.print("not deleted\n", .{});
        return error.Aborted;
    }

    // Clear immutable; put it back if the delete fails
    const was_immutable = inode.setImmutable(io, dir, file_name, false) catch |err| {
        std.debug.print("delete: cannot clear immutable flag on {s}: {t}\n", .{ file_name, err });
        if (err == error.AccessDenied) std.debug.print("delete: permission denied: run as root\n", .{});
        return err;
    };

    dir.deleteFile(io, file_name) catch |err| {
        if (was_immutable) _ = inode.setImmutable(io, dir, file_name, true) catch false;
        const hint: []const u8 = switch (err) {
            error.AccessDenied, error.PermissionDenied => "permission denied: run as root",
            error.FileSystem => "firmware refused to delete the variable",
            else => @errorName(err),
        };
        std.debug.print("delete: {s}\n", .{hint});
        return err;
    };

    std.debug.print("deleted {s}\n", .{file_name});
}

/// Ask "delete X? [y/N]" on the terminal. Anything but y/yes (or EOF) is no.
fn confirm(file_name: []const u8) bool {
    std.debug.print("delete {s}? [y/N] ", .{file_name});
    var buf: [16]u8 = undefined;
    const rc = linux.read(0, &buf, buf.len);
    if (linux.errno(rc) != .SUCCESS or rc == 0) {
        std.debug.print("\n", .{});
        return false;
    }
    const answer = std.mem.trim(u8, buf[0..rc], " \t\r\n");
    return std.ascii.eqlIgnoreCase(answer, "y") or std.ascii.eqlIgnoreCase(answer, "yes");
}
