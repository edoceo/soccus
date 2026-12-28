//
// Start any EFI application from the boot volume: Windows Boot Manager,
// UEFI Shell, memtest86+, a Unified Kernel Image, another boot loader.
//
// The image is loaded by *device path* (boot volume path + file path node),
// not from a memory buffer. That gives it a proper LoadedImage.device_handle
// and file_path, which bootmgfw.efi and others use to find their own files
// (the BCD store, shell scripts, ...).
//

const std = @import("std");
const uefi = std.os.uefi;
const console = @import("console.zig");
const files = @import("files.zig");
const config = @import("config.zig");
const print = console.print;

const DevicePath = uefi.protocol.DevicePath;

/// Encode `text` as NUL-terminated UTF-16 for LoadedImage.load_options.
pub fn encodeOptions(gpa: std.mem.Allocator, text: []const u8) ![:0]u16 {
    const len = try std.unicode.calcUtf16LeLen(text);
    const buf = try gpa.allocSentinel(u16, len, 0);
    _ = try std.unicode.utf8ToUtf16Le(buf, text);
    return buf;
}

/// Device path of `path` on the volume we were loaded from. Free with `freePath`.
fn bootVolumePath(bs: *uefi.tables.BootServices, gpa: std.mem.Allocator, path: []const u8) !*const DevicePath {
    const self = (try bs.handleProtocol(uefi.protocol.LoadedImage, uefi.handle)) orelse return error.NoLoadedImage;
    const device = self.device_handle orelse return error.NoDeviceHandle;
    const volume = (try bs.handleProtocol(DevicePath, device)) orelse return error.NoDevicePath;
    var name_buf: [512]u16 = undefined;
    const name = try files.toEfiPath(&name_buf, path);
    return volume.createFileDevicePath(gpa, name);
}

fn freePath(gpa: std.mem.Allocator, dp: *const DevicePath) void {
    const bytes: [*]const u8 = @ptrCast(dp);
    gpa.free(bytes[0..dp.size()]);
}

/// Load and start the image. Returns when the image exits (normal for
/// tools like the shell) or with an error if it couldn't be started.
pub fn boot(e: config.Efi) !void {
    const bs = uefi.system_table.boot_services orelse return error.NoBootServices;
    const gpa = uefi.pool_allocator;

    const dp = try bootVolumePath(bs, gpa, e.path);
    defer freePath(gpa, dp);

    print("Loading {s} ...\n", .{e.path});
    const image = bs.loadImage(false, uefi.handle, .{ .device_path = dp }) catch |err| {
        print("loadImage failed: {t}\n", .{err});
        switch (err) {
            error.NotFound => print("No such file on the boot volume\n", .{}),
            error.SecurityViolation => print("Secure Boot rejected the image (unsigned?)\n", .{}),
            error.LoadError, error.Unsupported => print("Not an EFI image for this machine\n", .{}),
            else => {},
        }
        return err;
    };
    var started = false;
    defer if (!started) {
        _ = bs.unloadImage(image) catch {};
    };

    // Must outlive the image: it may read load_options at any time.
    const options = try encodeOptions(gpa, e.options);
    defer gpa.free(options);
    if (e.options.len > 0) {
        const loaded = (try bs.handleProtocol(uefi.protocol.LoadedImage, image)) orelse return error.NoLoadedImage;
        loaded.load_options = @ptrCast(options.ptr);
        loaded.load_options_size = @intCast((options.len + 1) * @sizeOf(u16));
        print("Options: {s}\n", .{e.options});
    }

    started = true; // startImage unloads the image when it exits
    const result = bs.startImage(image) catch |err| {
        print("startImage failed: {t}\n", .{err});
        return err;
    };
    console.resync();
    print("{s} exited: {t}\n", .{ e.path, result.code });
    if (result.description) |d| {
        console.puts16(d.ptr);
        print("\n", .{});
    }
}
