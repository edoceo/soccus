//
// Boot a Linux kernel through its EFI stub (CONFIG_EFI_STUB, standard on
// x86_64 distro kernels).
//
// The kernel is a PE/COFF image, so it is started like any other EFI
// application:
//   1. read the kernel file into memory,
//   2. BootServices.loadImage(buffer),
//   3. put the command line (UTF-16) in the new image's LoadedImage.load_options,
//   4. BootServices.startImage.
//
// The initrd is provided with the LoadFile2 protocol on a handle whose device
// path is the vendor media node LINUX_EFI_INITRD_MEDIA_GUID. The kernel's
// stub looks that device path up and calls LoadFile2 to fetch the initrd
// (Linux 5.8+). This is how systemd-boot, GRUB and others pass the initrd.
//
// Older kernels (< 5.8) instead parse `initrd=\path` from the command line and
// read it themselves from LoadedImage.device_handle; we set that handle to the
// boot volume so `initrd=` in the command line also works.
//
// If startImage returns (the kernel failed or exited), everything is cleaned
// up and the error is returned so the menu can carry on.
//

const std = @import("std");
const uefi = std.os.uefi;
const console = @import("console.zig");
const files = @import("files.zig");
const config = @import("config.zig");
const chainload = @import("chainload.zig");
const print = console.print;

const Status = uefi.Status;

/// Kernel, initrds and command line (syslinux KERNEL / INITRD / APPEND).
pub const Entry = config.Linux;

// ---------------------------------------------------------------------------
// LoadFile2 initrd provider
// ---------------------------------------------------------------------------

/// LINUX_EFI_INITRD_MEDIA_GUID 5568e427-68fc-4f3d-ac74-ca555231cc68
const linux_initrd_media_guid: uefi.Guid = .{
    .time_low = 0x5568e427,
    .time_mid = 0x68fc,
    .time_high_and_version = 0x4f3d,
    .clock_seq_high_and_reserved = 0xac,
    .clock_seq_low = 0x74,
    .node = .{ 0xca, 0x55, 0x52, 0x31, 0xcc, 0x68 },
};

/// EFI_LOAD_FILE2_PROTOCOL (not in std).
const LoadFile2 = extern struct {
    load_file: *const fn (
        this: *LoadFile2,
        file_path: ?*const uefi.protocol.DevicePath,
        boot_policy: bool,
        buffer_size: *usize,
        buffer: ?[*]u8,
    ) callconv(uefi.cc) Status,

    /// 4006c0c1-fcb3-403e-996d-4a6c8724e06d
    pub const guid align(8) = uefi.Guid{
        .time_low = 0x4006c0c1,
        .time_mid = 0xfcb3,
        .time_high_and_version = 0x403e,
        .clock_seq_high_and_reserved = 0x99,
        .clock_seq_low = 0x6d,
        .node = .{ 0x4a, 0x6c, 0x87, 0x24, 0xe0, 0x6d },
    };
};

/// Device path: VenMedia(LINUX_EFI_INITRD_MEDIA_GUID) / End.
/// Byte fields only, so there's no padding (the node is 20 bytes, unaligned).
const InitrdDevicePath = extern struct {
    vendor_type: u8 = 0x04, // MEDIA_DEVICE_PATH
    vendor_subtype: u8 = 0x03, // MEDIA_VENDOR_DP
    vendor_length: [2]u8 = .{ 20, 0 },
    vendor_guid: [16]u8 = std.mem.toBytes(linux_initrd_media_guid),
    end_type: u8 = 0x7f, // END_DEVICE_PATH_TYPE
    end_subtype: u8 = 0xff, // END_ENTIRE_DEVICE_PATH_SUBTYPE
    end_length: [2]u8 = .{ 4, 0 },

    /// Installed as EFI_DEVICE_PATH_PROTOCOL.
    pub const guid = uefi.protocol.DevicePath.guid;
};

comptime {
    std.debug.assert(@sizeOf(InitrdDevicePath) == 24);
}

var initrd_device_path: InitrdDevicePath = .{};
var initrd_load_file2: LoadFile2 = .{ .load_file = initrdLoadFile };
var initrd_data: []const u8 = &.{};

fn initrdLoadFile(
    this: *LoadFile2,
    file_path: ?*const uefi.protocol.DevicePath,
    boot_policy: bool,
    buffer_size: *usize,
    buffer: ?[*]u8,
) callconv(uefi.cc) Status {
    _ = this;
    _ = file_path;
    // The spec says LoadFile2 must not be used for boot-policy loads.
    if (boot_policy) return .unsupported;
    if (initrd_data.len == 0) return .not_found;

    if (buffer == null or buffer_size.* < initrd_data.len) {
        buffer_size.* = initrd_data.len;
        return .buffer_too_small;
    }
    @memcpy(buffer.?[0..initrd_data.len], initrd_data);
    buffer_size.* = initrd_data.len;
    return .success;
}

/// Install the initrd provider on a new handle. Returns that handle.
fn installInitrd(bs: *uefi.tables.BootServices, data: []const u8) !uefi.Handle {
    initrd_data = data;
    return bs.installProtocolInterfaces(null, .{ &initrd_device_path, &initrd_load_file2 });
}

fn uninstallInitrd(bs: *uefi.tables.BootServices, handle: uefi.Handle) void {
    bs.uninstallProtocolInterfaces(handle, .{ &initrd_device_path, &initrd_load_file2 }) catch {};
    initrd_data = &.{};
}

// ---------------------------------------------------------------------------
// Boot
// ---------------------------------------------------------------------------

/// Read the initrds and concatenate them, each padded to 4 bytes (cpio
/// archives can be concatenated; the kernel unpacks them in order).
/// Null if there are none.
fn loadInitrds(gpa: std.mem.Allocator, root: *uefi.protocol.File, paths: []const []const u8) !?[]u8 {
    if (paths.len == 0) return null;
    var all: std.ArrayList(u8) = .empty;
    errdefer all.deinit(gpa);
    for (paths) |path| {
        print("Loading initrd {s} ... ", .{path});
        const data = files.readFile(gpa, root, path) catch |err| {
            print("failed: {t}\n", .{err});
            return err;
        };
        defer gpa.free(data);
        print("{d} bytes\n", .{data.len});
        try all.appendNTimes(gpa, 0, std.mem.alignForward(usize, all.items.len, 4) - all.items.len);
        try all.appendSlice(gpa, data);
    }
    return try all.toOwnedSlice(gpa);
}

/// Load and start the kernel. Only returns if something failed or the
/// kernel's stub exited back to us.
pub fn boot(entry: Entry) !void {
    const bs = uefi.system_table.boot_services orelse return error.NoBootServices;
    const gpa = uefi.pool_allocator;

    const root = try files.openBootVolume();
    defer root.close() catch {};

    // Kernel
    print("Loading kernel {s} ... ", .{entry.kernel});
    const kernel = files.readFile(gpa, root, entry.kernel) catch |err| {
        print("failed: {t}\n", .{err});
        return err;
    };
    defer gpa.free(kernel);
    print("{d} bytes\n", .{kernel.len});
    if (kernel.len < 2 or !std.mem.eql(u8, kernel[0..2], "MZ")) {
        print("{s} is not an EFI (PE) image; the kernel needs CONFIG_EFI_STUB\n", .{entry.kernel});
        return error.NotEfiImage;
    }

    // Initrd(s)
    const initrd = try loadInitrds(gpa, root, entry.initrd);
    defer if (initrd) |d| gpa.free(d);
    var initrd_handle: ?uefi.Handle = null;
    defer if (initrd_handle) |h| uninstallInitrd(bs, h);
    if (initrd) |data| initrd_handle = try installInitrd(bs, data);

    // Load the image (firmware copies and relocates it; Secure Boot checks happen here)
    const image = bs.loadImage(false, uefi.handle, .{ .buffer = kernel }) catch |err| {
        print("loadImage failed: {t}\n", .{err});
        if (err == error.SecurityViolation) print("Secure Boot rejected the kernel (unsigned?)\n", .{});
        return err;
    };
    var started = false;
    defer if (!started) {
        _ = bs.unloadImage(image) catch {};
    };

    // Command line
    const cmdline = try chainload.encodeOptions(gpa, entry.cmdline);
    defer gpa.free(cmdline);

    const loaded = (try bs.handleProtocol(uefi.protocol.LoadedImage, image)) orelse return error.NoLoadedImage;
    loaded.load_options = @ptrCast(cmdline.ptr);
    loaded.load_options_size = @intCast((cmdline.len + 1) * @sizeOf(u16));

    // Let pre-5.8 kernels resolve `initrd=` paths on our volume.
    if (loaded.device_handle == null) {
        if (try bs.handleProtocol(uefi.protocol.LoadedImage, uefi.handle)) |self| {
            loaded.device_handle = self.device_handle;
        }
    }

    print("Command line: {s}\n", .{entry.cmdline});
    print("Starting kernel...\n", .{});

    started = true;
    const result = bs.startImage(image) catch |err| {
        print("startImage failed: {t}\n", .{err});
        return err;
    };
    // Only reached if the kernel (stub) returned.
    print("Kernel returned: {t}\n", .{result.code});
    if (result.description) |d| {
        console.puts16(d.ptr);
        print("\n", .{});
    }
    return error.KernelReturned;
}
